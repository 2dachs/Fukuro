import AppKit
import Combine
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let viewModel: PopoverViewModel
    private var outsideClickMonitors: [Any] = []
    private var appUninstallSheet: NSWindow?
    private var pendingDeleteAlert: NSAlert?
    private var sheetCloseObserver: NSObjectProtocol?
    private var settingsCloseObserver: NSObjectProtocol?
    private var isPresentingDeleteConfirmation = false
    private var settingsWindow: NSWindow?
    private var alertCancellable: AnyCancellable?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        popover = NSPopover()
        let viewModel = PopoverViewModel()
        self.viewModel = viewModel
        super.init()

        if let button = statusItem.button {
            button.image = StatusBarIcon.make(hasAlert: false)
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        statusItem.isVisible = true

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 540, height: 480)

        viewModel.onDeleteRequested = { [weak self] item in
            self?.presentDeleteConfirmation(for: item)
        }

        viewModel.onCleanupRequested = { [weak self] items in
            self?.presentCleanupSheet(items: items)
        }

        viewModel.onPurgeLedgerRequested = { [weak self] bytes in
            self?.presentPurgeLedgerConfirmation(bytes: bytes)
        }

        viewModel.onOpenSettingsRequested = { [weak self] in
            self?.showSettingsWindow()
        }

        viewModel.onOpenLoginItemsSettings = { [weak self] in
            self?.closePopover()
            self?.viewModel.performOpenLoginItemsSettings()
        }

        alertCancellable = viewModel.$activeAlerts
            .receive(on: DispatchQueue.main)
            .sink { [weak self] alerts in
                self?.updateStatusItemAppearance(alerts: alerts)
            }

        viewModel.setNotificationClickHandler { [weak self] in
            self?.openAICacheFromNotification()
        }

        if ProcessInfo.processInfo.environment["FUKURO_BENCHMARK"] == "1" {
            runMemoryBenchmark()
        } else {
            viewModel.startBackgroundMonitoring()
            checkPendingStagingBatches()
        }
    }

    private func checkPendingStagingBatches() {
        let staging = BatchTrashStaging()
        let pending = staging.pendingBatches()
        guard !pending.isEmpty else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let totalBytes = pending.reduce(Int64(0)) { $0 + $1.totalBytes }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "中断された整理の途中データが見つかりました（\(pending.count) 件・\(ByteFormat.string(from: totalBytes))）"
            alert.informativeText = "前回の整理が途中で終了したため、ステージング領域にファイルが残っています。処理を選んでください。"
            alert.addButton(withTitle: "ゴミ箱へ送る")
            alert.addButton(withTitle: "元の場所へ戻す")
            alert.addButton(withTitle: "後で")

            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                Task { @MainActor in
                    let trash = TrashService()
                    let ledger = TrashLedger.makeDefault()
                    var failures: [String] = []
                    for batch in pending {
                        do {
                            try await staging.trashBatch(batch, trash: trash, ledger: ledger)
                        } catch {
                            failures.append(batch.directoryURL.path)
                        }
                    }
                    self.viewModel.refreshLedger()
                    self.reportStagingFailures(failures, message: "ゴミ箱へ移動できませんでした")
                }
            } else if response == .alertSecondButtonReturn {
                let failures = pending
                    .filter { staging.restoreBatch($0).failed > 0 }
                    .map(\.directoryURL.path)
                self.reportStagingFailures(failures, message: "元の場所へ戻せないファイルがありました")
            }
        }
    }

    private func reportStagingFailures(_ paths: [String], message: String) {
        guard !paths.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = "次の場所にファイルが残っています。\n" + paths.joined(separator: "\n")
        alert.runModal()
    }

    private func runMemoryBenchmark() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            func checkpoint(_ name: String) async {
                print("BENCHMARK_PHASE:\(name)")
                fflush(stdout)
                // Give the external harness time to run `footprint -p <pid>`.
                try? await Task.sleep(for: .seconds(3))
            }

            try? await Task.sleep(for: .seconds(1))
            await checkpoint("launch")

            let aiStart = ContinuousClock.now
            self.viewModel.startAIScan()
            await self.viewModel.waitForAIScanAndDiscovery()
            let aiElapsed = aiStart.duration(to: .now)
            print("BENCHMARK_INFO:ai_scan_seconds=\(String(format: "%.2f", Double(aiElapsed.components.seconds) + Double(aiElapsed.components.attoseconds) / 1e18))")
            fflush(stdout)
            await checkpoint("ai_scan")

            if ProcessInfo.processInfo.environment["FUKURO_BENCHMARK_SKIP_HOME"] != "1" {
                let homeStart = ContinuousClock.now
                self.viewModel.startScan()
                await self.viewModel.waitForHomeScan()
                let homeElapsed = homeStart.duration(to: .now)
                print("BENCHMARK_INFO:home_scan_seconds=\(String(format: "%.2f", Double(homeElapsed.components.seconds) + Double(homeElapsed.components.attoseconds) / 1e18)) scanned=\(self.viewModel.scannedItemCount) skipped=\(self.viewModel.skippedItemCount) state=\(self.viewModel.scanState)")
                fflush(stdout)
                await checkpoint("home_scan")
            }

            self.showPopover(refreshOnAppear: false)
            try? await Task.sleep(for: .seconds(1))
            await checkpoint("popover")

            self.closePopover()
            try? await Task.sleep(for: .seconds(5))
            await checkpoint("idle")

            NSApp.terminate(nil)
        }
    }

    private func updateStatusItemAppearance(alerts: [MonitorAlert]) {
        guard let button = statusItem.button else { return }
        let iconAlerts = alerts.filter(\.highlightsStatusBarIcon)
        let hasAlert = !iconAlerts.isEmpty
        button.image = StatusBarIcon.make(hasAlert: hasAlert)
        button.contentTintColor = nil
        button.toolTip = iconAlerts.first?.title ?? alerts.first?.title ?? "Fukuro"
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        // Ignore status-item clicks while a delete confirmation is open so we
        // don't tear down the popover/sheet and leave deletingItemID stuck.
        if isPresentingDeleteConfirmation {
            return
        }

        if popover.isShown {
            closePopover()
            return
        }

        showPopover()
    }

    private func openAICacheFromNotification() {
        viewModel.selectedTab = .aiCache
        if !popover.isShown {
            showPopover()
        } else {
            configurePopoverWindow()
        }
    }

    private func showPopover(refreshOnAppear: Bool = true) {
        guard let button = statusItem.button else { return }

        if popover.contentViewController == nil {
            popover.contentViewController = NSHostingController(rootView: PopoverView(viewModel: viewModel))
        }

        if refreshOnAppear {
            viewModel.onPopoverAppear()
        }

        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        startOutsideClickMonitoring()

        DispatchQueue.main.async { [weak self] in
            self?.configurePopoverWindow()
        }
    }

    private func configurePopoverWindow() {
        NSApp.activate(ignoringOtherApps: true)
        guard let window = popover.contentViewController?.view.window else { return }
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
    }

    func closePopover() {
        cancelPendingDeleteConfirmation()
        stopOutsideClickMonitoring()
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func popoverWillShow(_ notification: Notification) {
        configurePopoverWindow()
    }

    func popoverDidClose(_ notification: Notification) {
        stopOutsideClickMonitoring()
        // If the popover closed while a confirmation was up (e.g. Escape),
        // recover interaction lock and popover behavior.
        cancelPendingDeleteConfirmation()
        // Release the SwiftUI view hierarchy while closed so resident memory stays minimal.
        popover.contentViewController = nil
    }

    private func presentDeleteConfirmation(for item: FileItem) {
        stopOutsideClickMonitoring()
        NSApp.activate(ignoringOtherApps: true)
        isPresentingDeleteConfirmation = true

        if item.isAppBundle {
            presentAppUninstallSheet(for: item)
            return
        }

        let alert = makeDeleteAlert(for: item)

        if let window = popover.contentViewController?.view.window, popover.isShown {
            popover.behavior = .applicationDefined
            pendingDeleteAlert = alert
            alert.beginSheetModal(for: window) { [weak self] response in
                Task { @MainActor in
                    self?.finishDeleteConfirmation(for: item, response: response)
                }
            }
            return
        }

        closePopoverWithoutCancelingConfirmation()
        let response = alert.runModal()
        showPopover()
        finishDeleteConfirmation(for: item, response: response)
    }

    private func presentAppUninstallSheet(for item: FileItem) {
        guard let window = popover.contentViewController?.view.window, popover.isShown else {
            clearDeleteConfirmationState(cancelViewModel: true)
            return
        }

        popover.behavior = .applicationDefined

        let sheetController = NSHostingController(
            rootView: AppUninstallSheetView(
                appItem: item,
                onConfirm: { [weak self] urls in
                    self?.dismissAppUninstallSheet(confirming: true)
                    Task {
                        await self?.viewModel.confirmDelete(item, including: urls)
                    }
                },
                onCancel: { [weak self] in
                    self?.dismissAppUninstallSheet(confirming: false)
                }
            )
        )

        let sheet = NSWindow(contentViewController: sheetController)
        sheet.styleMask = [.titled, .closable]
        sheet.title = "アプリをゴミ箱に移動"
        sheet.setContentSize(NSSize(width: 520, height: 420))
        appUninstallSheet = sheet

        if let sheetCloseObserver {
            NotificationCenter.default.removeObserver(sheetCloseObserver)
        }
        sheetCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: sheet,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.appUninstallSheet === sheet else { return }
                self.dismissAppUninstallSheet(confirming: false)
            }
        }
        window.beginSheet(sheet)
    }

    private func presentCleanupSheet(items: [CleanupPlanItem]) {
        guard let window = popover.contentViewController?.view.window, popover.isShown else {
            viewModel.cancelCleanup()
            return
        }

        stopOutsideClickMonitoring()
        NSApp.activate(ignoringOtherApps: true)
        isPresentingDeleteConfirmation = true
        popover.behavior = .applicationDefined

        let sheetController = NSHostingController(
            rootView: CleanupConfirmSheetView(
                items: items,
                onConfirm: { [weak self] selected in
                    self?.dismissAppUninstallSheet(confirming: true)
                    Task { await self?.viewModel.confirmCleanup(selected) }
                },
                onCancel: { [weak self] in
                    self?.dismissAppUninstallSheet(confirming: false)
                }
            )
        )

        let sheet = NSWindow(contentViewController: sheetController)
        sheet.styleMask = [.titled, .closable]
        sheet.title = "キャッシュを整理"
        sheet.setContentSize(NSSize(width: 540, height: 460))
        appUninstallSheet = sheet

        if let sheetCloseObserver {
            NotificationCenter.default.removeObserver(sheetCloseObserver)
        }
        sheetCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: sheet,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.appUninstallSheet === sheet else { return }
                self.dismissAppUninstallSheet(confirming: false)
            }
        }
        window.beginSheet(sheet)
    }

    private func presentPurgeLedgerConfirmation(bytes: Int64) {
        guard let window = popover.contentViewController?.view.window, popover.isShown else {
            viewModel.cancelCleanup()
            return
        }

        stopOutsideClickMonitoring()
        NSApp.activate(ignoringOtherApps: true)
        isPresentingDeleteConfirmation = true
        popover.behavior = .applicationDefined

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Fukuro がゴミ箱に入れた項目を完全に削除しますか？"
        alert.informativeText = "合計 \(ByteFormat.string(from: bytes)) を完全に削除します。この操作は取り消せません。\nあなた自身がゴミ箱に入れたファイルは削除されません。"
        alert.addButton(withTitle: "完全に削除")
        alert.addButton(withTitle: "キャンセル")
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"

        pendingDeleteAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.pendingDeleteAlert = nil
                self.clearDeleteConfirmationState(cancelViewModel: false)
                if self.popover.isShown { self.startOutsideClickMonitoring() }

                if response == .alertFirstButtonReturn {
                    await self.viewModel.confirmPurgeLedger()
                } else {
                    self.viewModel.cancelCleanup()
                }
            }
        }
    }

    private func showSettingsWindow() {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)

        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }

        let controller = NSHostingController(
            rootView: SettingsView(viewModel: viewModel, preferences: viewModel.preferences)
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable]
        window.title = "Fukuro 設定"
        window.isReleasedWhenClosed = false
        window.center()

        if let settingsCloseObserver {
            NotificationCenter.default.removeObserver(settingsCloseObserver)
        }
        settingsCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor in
                guard let self, let window, self.settingsWindow === window else { return }
                self.settingsWindow = nil
                if let observer = self.settingsCloseObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.settingsCloseObserver = nil
                }
            }
        }

        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private func dismissAppUninstallSheet(confirming: Bool) {
        guard let sheet = appUninstallSheet else { return }

        appUninstallSheet = nil
        if let sheetCloseObserver {
            NotificationCenter.default.removeObserver(sheetCloseObserver)
            self.sheetCloseObserver = nil
        }
        if let window = popover.contentViewController?.view.window {
            window.endSheet(sheet)
        }
        sheet.orderOut(nil)

        clearDeleteConfirmationState(cancelViewModel: !confirming)
        if !confirming {
            viewModel.cancelCleanup()
        }

        if popover.isShown {
            startOutsideClickMonitoring()
        }
    }

    private func makeDeleteAlert(for item: FileItem) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.addButton(withTitle: "ゴミ箱に移動")
        alert.addButton(withTitle: "キャンセル")

        if item.isDirectory {
            alert.messageText = "フォルダをゴミ箱に移動しますか？"
            alert.informativeText = """
            \(item.url.path)
            サイズ: \(ByteFormat.string(from: item.byteCount))

            フォルダ内の項目もまとめて移動されます。
            """
        } else {
            alert.messageText = "ゴミ箱に移動しますか？"
            alert.informativeText = """
            \(item.url.path)
            サイズ: \(ByteFormat.string(from: item.byteCount))
            """
        }

        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"

        return alert
    }

    private func finishDeleteConfirmation(
        for item: FileItem,
        response: NSApplication.ModalResponse
    ) {
        pendingDeleteAlert = nil
        clearDeleteConfirmationState(cancelViewModel: false)

        if popover.isShown {
            startOutsideClickMonitoring()
        }

        guard response == .alertFirstButtonReturn else {
            viewModel.cancelDelete()
            return
        }

        Task {
            await viewModel.confirmDelete(item)
        }
    }

    /// Cancels any in-flight confirmation UI and unlocks the view model.
    private func cancelPendingDeleteConfirmation() {
        guard isPresentingDeleteConfirmation else { return }

        if let alert = pendingDeleteAlert,
           let window = popover.contentViewController?.view.window {
            pendingDeleteAlert = nil
            window.endSheet(alert.window, returnCode: .alertSecondButtonReturn)
            // finishDeleteConfirmation will run via the sheet completion handler.
            return
        }

        if appUninstallSheet != nil {
            dismissAppUninstallSheet(confirming: false)
            return
        }

        clearDeleteConfirmationState(cancelViewModel: true)
        viewModel.cancelCleanup()
    }

    private func closePopoverWithoutCancelingConfirmation() {
        stopOutsideClickMonitoring()
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    private func clearDeleteConfirmationState(cancelViewModel: Bool) {
        isPresentingDeleteConfirmation = false
        pendingDeleteAlert = nil
        popover.behavior = .transient
        if cancelViewModel {
            viewModel.cancelDelete()
        }
    }

    private func startOutsideClickMonitoring() {
        stopOutsideClickMonitoring()

        let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.handleMouseDown(at: NSEvent.mouseLocation)
            }
        }
        if let globalMonitor {
            outsideClickMonitors.append(globalMonitor)
        }
    }

    private func stopOutsideClickMonitoring() {
        for monitor in outsideClickMonitors {
            NSEvent.removeMonitor(monitor)
        }
        outsideClickMonitors.removeAll()
    }

    private func handleMouseDown(at screenPoint: NSPoint) {
        guard popover.isShown else { return }
        if isPresentingDeleteConfirmation { return }
        if isClickInsidePopover(screenPoint) { return }
        if isClickOnStatusItem(screenPoint) { return }
        closePopover()
    }

    private func isClickInsidePopover(_ screenPoint: NSPoint) -> Bool {
        guard let window = popover.contentViewController?.view.window else { return false }
        return window.frame.contains(screenPoint)
    }

    private func isClickOnStatusItem(_ screenPoint: NSPoint) -> Bool {
        guard
            let button = statusItem.button,
            let window = button.window
        else {
            return false
        }

        let pointInWindow = window.convertPoint(fromScreen: screenPoint)
        let buttonFrame = button.convert(button.bounds, to: nil)
        return buttonFrame.contains(pointInWindow)
    }
}
