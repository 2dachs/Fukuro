import AppKit
import Combine
import Foundation
import ServiceManagement

@MainActor
final class PopoverViewModel: ObservableObject {
    @Published private(set) var volumeInfo: VolumeInfo?
    @Published private(set) var scanState: ScanState = .idle
    @Published private(set) var displayedFolders: [FileItem] = []
    @Published private(set) var displayedFiles: [FileItem] = []
    @Published private(set) var scannedItemCount = 0
    @Published private(set) var skippedItemCount = 0
    @Published private(set) var currentTopLevelName: String?
    @Published private(set) var lastScanDate: Date?
    @Published private(set) var launchAtLoginStatus: SMAppService.Status = .notRegistered
    @Published var launchAtLoginError: String?
    @Published private(set) var deleteFeedback: DeleteFeedback?
    @Published private(set) var deletingItemID: String?

    @Published var selectedTab: PopoverTab = .aiCache
    @Published private(set) var aiScanState: ScanState = .idle
    @Published private(set) var candidates: [CleanupCandidate] = [] {
        didSet { rebuildDerivedAIState() }
    }
    @Published private(set) var runningSnapshot: RunningSnapshot = .empty {
        didSet { rebuildDerivedAIState() }
    }
    @Published private(set) var ledgerBytes: Int64 = 0
    @Published private(set) var aiLastScanDate: Date?
    @Published private(set) var isCleaning = false
    @Published private(set) var isAwaitingCleanupConfirmation = false
    @Published var aiCategoryFilter: RuleCategory? {
        didSet { rebuildDerivedAIState() }
    }
    @Published var aiSortOrder: AISortOrder = .size {
        didSet { rebuildDerivedAIState() }
    }
    @Published private(set) var aiTotalBytes: Int64 = 0
    @Published private(set) var safeCandidates: [CleanupCandidate] = []
    @Published private(set) var safeReclaimableBytes: Int64 = 0
    /// Safe items left out of the two values above because their tool is running.
    @Published private(set) var runningSafeCount = 0
    @Published private(set) var runningSafeBytes: Int64 = 0
    @Published private(set) var filteredCandidates: [CleanupCandidate] = []
    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var suggestionsTotalBytes: Int64 = 0
    @Published private(set) var growthSummary: GrowthSummary?
    @Published private(set) var unknownCaches: [UnknownCacheItem] = []
    @Published private(set) var duplicateModelGroups: [DuplicateModelGroup] = []
    @Published private(set) var activeAlerts: [MonitorAlert] = []
    @Published private(set) var autoCleanupLogs: [AutoCleanupLogEntry] = []
    @Published private(set) var autoCleanupLogSummaries: [AutoCleanupLogSummary] = []
    /// Set while the user's rules.json cannot be read.
    @Published private(set) var userRulesWarning: String?

    let preferences: FukuroPreferences

    var onDeleteRequested: ((FileItem) -> Void)?
    var onCleanupRequested: (([CleanupPlanItem]) -> Void)?
    var onPurgeLedgerRequested: ((Int64) -> Void)?
    private var purgeTargets: [TrashLedgerEntry] = []
    var onOpenSettingsRequested: (() -> Void)?
    var onOpenLoginItemsSettings: (() -> Void)?

    let exclusions = ScanExclusions()
    let protectedPaths = ProtectedPaths()

    func isDeletable(_ url: URL) -> Bool {
        !protectedPaths.contains(url)
            && !exclusions.contains(url)
            && !PackagePaths.isInsidePackage(url)
            && !AICacheSafetyGuard.holdsClaudeMemory(url, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private var allTopFolders: [FileItem] = []
    private var allTopFiles: [FileItem] = []
    private var scanTask: Task<Void, Never>?
    private var deleteFeedbackDismissTask: Task<Void, Never>?
    private var hasStartedInitialScan = false

    private let volumeProvider = VolumeInfoProvider()
    private let scanner = DiskScanner()
    private let trashService: any TrashRecycling
    private let launchAtLogin = LaunchAtLogin()
    private let ledger: TrashLedger
    private let runner: any ToolCommandRunning
    private let planner: CleanupPlanner
    private let injectedExecutor: (any CleanupExecuting)?
    private let aiScanProvider: @Sendable (ScanOptions) -> AsyncStream<CleanupCandidate>
    private let activeRuleIDsProvider: @Sendable (Set<String>) -> Set<String>
    private let runningSnapshotProvider: @MainActor () -> RunningSnapshot
    private let historyStore: SizeHistoryStore
    private let autoCleanupLogStore: AutoCleanupLogStore
    private let notifier: any AlertNotifying
    private let unknownCacheProvider: @Sendable (Set<String>) -> [UnknownCacheItem]
    private let duplicateModelProvider: @Sendable () -> [DuplicateModelGroup]
    private let userRulesProblemProvider: @Sendable () -> String?
    private let backgroundMonitor = BackgroundMonitor()
    private var aiScanTask: Task<Void, Never>?
    private var secondaryDiscoveryTask: Task<Void, Never>?
    private var staleDaysCancellable: AnyCancellable?

    init(
        trashService: any TrashRecycling = TrashService(),
        preferences: FukuroPreferences? = nil,
        ledger: TrashLedger = .makeDefault(),
        runner: any ToolCommandRunning = ToolCommandRunner(),
        executor: (any CleanupExecuting)? = nil,
        aiScanProvider: (@Sendable (ScanOptions) -> AsyncStream<CleanupCandidate>)? = nil,
        activeRuleIDsProvider: (@Sendable (_ disabled: Set<String>) -> Set<String>)? = nil,
        runningSnapshotProvider: @escaping @MainActor () -> RunningSnapshot = { RunningToolDetector.snapshot() },
        historyStore: SizeHistoryStore = .makeDefault(),
        autoCleanupLogStore: AutoCleanupLogStore = .makeDefault(),
        notifier: any AlertNotifying = LocalNotifier(),
        unknownCacheProvider: (@Sendable (Set<String>) -> [UnknownCacheItem])? = nil,
        duplicateModelProvider: (@Sendable () -> [DuplicateModelGroup])? = nil,
        userRulesProblemProvider: @escaping @Sendable () -> String? = { RulePackLoader.userRulesProblem() }
    ) {
        self.trashService = trashService
        self.preferences = preferences ?? FukuroPreferences()
        self.ledger = ledger
        self.runner = runner
        self.planner = CleanupPlanner(runner: runner)
        self.runningSnapshotProvider = runningSnapshotProvider
        self.historyStore = historyStore
        self.autoCleanupLogStore = autoCleanupLogStore
        self.notifier = notifier
        self.growthSummary = historyStore.weeklyGrowth()
        self.autoCleanupLogs = autoCleanupLogStore.allEntries
        self.autoCleanupLogSummaries = autoCleanupLogStore.aggregatedSummaries()

        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        self.injectedExecutor = executor
        self.aiScanProvider = aiScanProvider ?? { options in
            let rules = RulePackLoader.loadDefault(home: home).filter { !options.disabledRuleIDs.contains($0.id) }
            return AICacheScanner(
                home: home, rules: rules, projectRoots: options.projectRoots, staleDays: options.staleDays, running: options.running
            ).scan()
        }
        self.activeRuleIDsProvider = activeRuleIDsProvider ?? { disabled in
            Set(RulePackLoader.loadDefault(home: home).map(\.id)).subtracting(disabled)
        }
        self.userRulesProblemProvider = userRulesProblemProvider
        let unknownStore = UnknownCacheStore.makeDefault()
        self.unknownCacheProvider = unknownCacheProvider ?? { ignored in
            let rules = RulePackLoader.loadDefault(home: home)
            return unknownStore.items(rules: rules, home: home, ignored: ignored) {
                UnknownCacheDiscoverer(home: home, rules: rules).discover()
            }
        }
        self.duplicateModelProvider = duplicateModelProvider ?? {
            DuplicateModelAnalyzer(home: home).findDuplicates()
        }
        self.staleDaysCancellable = self.preferences.$staleDays
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.rebuildDerivedAIState() }
            }
    }

    struct ScanOptions: Sendable {
        var disabledRuleIDs: Set<String>
        var projectRoots: [URL]
        var staleDays: Int
        var running: RunningSnapshot = .empty
    }

    private func makeExecutor() -> any CleanupExecuting {
        if let injectedExecutor { return injectedExecutor }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let projectRoots = preferences.projectRootURLs
        let disabled = preferences.disabledRuleIDs
        let staleDays = preferences.staleDays
        let provider = runningSnapshotProvider
        let running: @Sendable () async -> RunningSnapshot = { await provider() }
        var executor = CleanupExecutor(
            trash: trashService,
            runner: runner,
            ledger: ledger,
            guardianProvider: {
                Self.makeGuardian(home: home, rules: RulePackLoader.loadDefault(home: home), extraRoots: projectRoots)
            }
        )
        executor.runningProvider = running
        executor.rescan = { candidate in
            await CandidateRevalidator(
                home: home,
                rules: RulePackLoader.loadDefault(home: home).filter { !disabled.contains($0.id) },
                projectRoots: projectRoots,
                staleDays: staleDays,
                running: running
            ).rescan(candidate)
        }
        return executor
    }

    nonisolated static func makeGuardian(home: URL, rules: [CleanupRule], extraRoots: [URL] = []) -> AICacheSafetyGuard {
        AICacheSafetyGuard(
            home: home,
            allowedRoots: rules.flatMap { RulePackLoader.expandedURLs(for: $0, home: home) } + extraRoots
        )
    }

    // MARK: - AI cache state

    var isScanningAI: Bool {
        if case .scanning = aiScanState { return true }
        return false
    }

    var isAIInteractionLocked: Bool {
        isScanningAI || isCleaning || isAwaitingCleanupConfirmation || isDeleting
    }

    var canPurgeLedger: Bool {
        preferences.allowPurgingFukuroTrash && ledgerBytes > 0
    }

    private func rebuildDerivedAIState() {
        aiTotalBytes = candidates.reduce(0) { $0 + $1.reclaimableBytes }
        let safe = safeSummary(of: candidates, running: runningSnapshot)
        safeCandidates = safe.selectable
        safeReclaimableBytes = safe.bytes
        runningSafeCount = safe.runningCount
        runningSafeBytes = safe.runningBytes

        let filtered = candidates.filter { aiCategoryFilter == nil || $0.category == aiCategoryFilter }
        switch aiSortOrder {
        case .size:
            filteredCandidates = filtered.sorted { $0.reclaimableBytes > $1.reclaimableBytes }
        case .oldest:
            filteredCandidates = filtered.sorted {
                ($0.lastUsed ?? .distantFuture) < ($1.lastUsed ?? .distantFuture)
            }
        }

        let builtSuggestions = SuggestionEngine.make(
            candidates,
            staleDays: preferences.staleDays,
            running: runningSnapshot
        )
        suggestions = builtSuggestions
        suggestionsTotalBytes = builtSuggestions.reduce(0) { $0 + $1.totalBytes }
    }

    private struct SafeSummary {
        var selectable: [CleanupCandidate] = []
        var bytes: Int64 = 0
        var runningCount = 0
        var runningBytes: Int64 = 0
    }

    /// Built from the same plan as the confirmation sheet, so "安全に整理できる" always equals what
    /// the sheet preselects.
    private func safeSummary(of candidates: [CleanupCandidate], running: RunningSnapshot) -> SafeSummary {
        var summary = SafeSummary()
        for item in planner.plan(candidates.filter(\.isEligibleForSafeReclaim), running: running) {
            if item.isHostRunning {
                summary.runningCount += 1
                summary.runningBytes += item.candidate.reclaimableBytes
            } else if item.initiallySelectedBytes > 0 {
                summary.selectable.append(item.candidate)
                summary.bytes += item.initiallySelectedBytes
            }
        }
        return summary
    }

    /// Tools start and quit while the list is on screen; keep the safe total and its alert current.
    private func refreshRunningTools() {
        runningSnapshot = runningSnapshotProvider()
        if aiLastScanDate != nil { refreshAlerts() }
    }

    func isHostRunning(_ candidate: CleanupCandidate) -> Bool {
        runningSnapshot.matches(candidate.hostProcess)
    }

    var isScanning: Bool {
        if case .scanning = scanState {
            return true
        }
        return false
    }

    var isDeleting: Bool {
        deletingItemID != nil
    }

    var isInteractionLocked: Bool {
        isScanning || isDeleting || isCleaning || isAwaitingCleanupConfirmation
    }

    var lastScanDateText: String {
        guard let lastScanDate else {
            return "未スキャン"
        }
        return lastScanDate.formatted(date: .abbreviated, time: .shortened)
    }

    func onPopoverAppear() {
        refreshVolumeInfo()
        refreshLaunchAtLoginStatus()

        refreshLedger()

        guard !hasStartedInitialScan else {
            if !isAIInteractionLocked { refreshRunningTools() }
            return
        }
        hasStartedInitialScan = true
        // Home directory scan is intentionally manual-only to avoid heavy startup I/O.
        startAIScan()
    }

    func refreshVolumeInfo() {
        do {
            volumeInfo = try volumeProvider.fetchVolumeInfo()
        } catch {
            volumeInfo = nil
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLoginStatus = launchAtLogin.status
    }

    func startScan() {
        guard !isDeleting else { return }

        scanTask?.cancel()

        scanState = .scanning
        scannedItemCount = 0
        skippedItemCount = 0
        currentTopLevelName = nil

        let home = FileManager.default.homeDirectoryForCurrentUser
        let exclusions = self.exclusions

        scanTask = Task {
            do {
                let stream = scanner.scan(root: home, exclusions: exclusions)
                for try await update in stream {
                    guard !Task.isCancelled else { return }
                    apply(update)
                }

                guard !Task.isCancelled else { return }
                scanState = .finished
                lastScanDate = Date()
            } catch {
                guard !Task.isCancelled else { return }
                scanState = .failed(error.localizedDescription)
            }
        }
    }

    func rescan() {
        startScan()
    }

    func rescanActiveTab() {
        if selectedTab == .aiCache {
            startAIScan()
        } else {
            startScan()
        }
    }

    // MARK: - AI cache scan

    func startAIScan() {
        guard !isCleaning else { return }
        aiScanTask?.cancel()
        aiScanState = .scanning
        userRulesWarning = userRulesProblemProvider()
        // Keep previous candidates visible while rescanning and replace them once on completion.
        runningSnapshot = runningSnapshotProvider()

        let scannedRuleIDs = activeRuleIDsProvider(preferences.disabledRuleIDs)
        let stream = aiScanProvider(ScanOptions(
            disabledRuleIDs: preferences.disabledRuleIDs,
            projectRoots: preferences.projectRootURLs,
            staleDays: preferences.staleDays,
            running: runningSnapshot
        ))
        aiScanTask = Task {
            var found: [CleanupCandidate] = []
            for await candidate in stream {
                guard !Task.isCancelled else { return }
                found.append(candidate)
            }
            guard !Task.isCancelled else { return }
            candidates = found
            aiScanState = .finished
            aiLastScanDate = Date()
            recordHistoryAndEvaluateAlerts(for: found, scannedRuleIDs: scannedRuleIDs, running: runningSnapshot, notify: false)
            startSecondaryDiscovery()
        }
    }

    // MARK: - Phase 3: History, Alerts, Unknown Caches, Duplicates, Auto-clean

    var hasWarningAlert: Bool {
        !activeAlerts.isEmpty
    }

    var hasStatusBarAlert: Bool {
        activeAlerts.contains(where: \.highlightsStatusBarIcon)
    }

    func setNotificationClickHandler(_ handler: @escaping @MainActor @Sendable () -> Void) {
        if let local = notifier as? LocalNotifier {
            local.setOnNotificationClicked(handler)
        }
    }

    func startBackgroundMonitoring() {
        backgroundMonitor.start(
            scheduleProvider: { [weak self] in
                self?.preferences.backgroundScanSchedule ?? .off
            },
            lastRunProvider: { [weak self] in
                self?.historyStore.lastBackgroundScanDate
            },
            action: { [weak self] in
                await self?.runBackgroundCheck()
            }
        )
    }

    func runBackgroundCheck() async {
        guard !isCleaning, !isScanningAI else { return }
        refreshVolumeInfo()

        // Background pass intentionally skips projectRoots so it never triggers TCC prompts.
        let running = runningSnapshotProvider()
        let options = ScanOptions(
            disabledRuleIDs: preferences.disabledRuleIDs,
            projectRoots: [],
            staleDays: preferences.staleDays,
            running: running
        )
        let scannedRuleIDs = activeRuleIDsProvider(preferences.disabledRuleIDs)
        var found: [CleanupCandidate] = []
        for await candidate in aiScanProvider(options) {
            found.append(candidate)
        }

        historyStore.recordBackgroundScanDate()
        recordHistoryAndEvaluateAlerts(
            for: found, scannedRuleIDs: scannedRuleIDs, running: running, notify: preferences.notificationsEnabled
        )

        userRulesWarning = userRulesProblemProvider()
        // With an unreadable rules.json, rules the user disabled would run again, so hold off.
        if preferences.autoCleanEnabled, !preferences.autoCleanRuleIDs.isEmpty, userRulesWarning == nil {
            let running = runningSnapshotProvider()
            let engine = AutoCleanupEngine(
                executor: makeExecutor(),
                logStore: autoCleanupLogStore
            )
            let report = await engine.run(
                candidates: found,
                enabledRuleIDs: preferences.autoCleanRuleIDs,
                running: running
            )
            if !report.results.isEmpty {
                autoCleanupLogs = autoCleanupLogStore.allEntries
                autoCleanupLogSummaries = autoCleanupLogStore.aggregatedSummaries()
                refreshVolumeInfo()
                refreshLedger()
            }
        }
    }

    func runAutoCleanupNow() async {
        guard !isAIInteractionLocked, preferences.autoCleanEnabled, !preferences.autoCleanRuleIDs.isEmpty else { return }
        userRulesWarning = userRulesProblemProvider()
        if let userRulesWarning {
            setDeleteFeedback(.failure("自動クリーンを停止しています: \(userRulesWarning)"))
            return
        }
        isCleaning = true
        runningSnapshot = runningSnapshotProvider()
        let engine = AutoCleanupEngine(
            executor: makeExecutor(),
            logStore: autoCleanupLogStore
        )
        let report = await engine.run(
            candidates: candidates,
            enabledRuleIDs: preferences.autoCleanRuleIDs,
            running: runningSnapshot
        )
        isCleaning = false
        autoCleanupLogs = autoCleanupLogStore.allEntries
        autoCleanupLogSummaries = autoCleanupLogStore.aggregatedSummaries()
        refreshVolumeInfo()
        refreshLedger()
        if !report.results.isEmpty {
            setDeleteFeedback(report.failures.isEmpty ? .success("自動クリーン完了: \(report.summaryMessage)") : .failure(report.summaryMessage))
            startAIScan()
        } else {
            setDeleteFeedback(.success("自動クリーンの対象（合計 100 MB 以上）となる項目はありませんでした"))
        }
    }

    func approveUnknownCache(_ item: UnknownCacheItem) {
        do {
            let added = try RulePackLoader.appendUserRule(for: item.url, name: item.name)
            guard added != nil else {
                setDeleteFeedback(.failure("安全確認によりルールに追加できませんでした"))
                return
            }
            unknownCaches.removeAll { $0.id == item.id }
            setDeleteFeedback(.success("ルールに追加しました: \(item.name)"))
            startAIScan()
        } catch {
            setDeleteFeedback(.failure("ルールの保存に失敗しました: \(error.localizedDescription)"))
        }
    }

    func ignoreUnknownCache(_ item: UnknownCacheItem) {
        preferences.ignoredUnknownCachePaths.insert(item.id)
        unknownCaches.removeAll { $0.id == item.id }
    }

    private func refreshAlerts(
        for found: [CleanupCandidate]? = nil,
        running: RunningSnapshot? = nil,
        notify: Bool = false
    ) {
        let evaluator = AlertEvaluator(thresholds: .fromDefaults())
        let safe = safeSummary(of: found ?? candidates, running: running ?? runningSnapshot)
        let input = AlertEvaluationInput(
            availableDiskBytes: volumeInfo?.availableCapacity,
            totalDiskBytes: volumeInfo?.totalCapacity,
            growthDeltaBytes: historyStore.sevenDayGrowthBytes(),
            safeReclaimableBytes: safe.bytes,
            runningSafeBytes: safe.runningBytes
        )
        let output = evaluator.evaluate(
            input: input,
            previousState: historyStore.alertState,
            recordNotifications: notify
        )
        historyStore.updateAlertState(output.nextState)
        activeAlerts = output.activeAlerts

        if notify, !output.alertsToNotify.isEmpty {
            let alerts = output.alertsToNotify
            let notifier = self.notifier
            Task { await notifier.notify(alerts) }
        }
    }

    private func recordHistoryAndEvaluateAlerts(
        for found: [CleanupCandidate],
        scannedRuleIDs: Set<String>,
        running: RunningSnapshot,
        notify: Bool
    ) {
        historyStore.record(
            candidates: found,
            scannedRuleIDs: scannedRuleIDs,
            availableDiskBytes: volumeInfo?.availableCapacity,
            totalDiskBytes: volumeInfo?.totalCapacity
        )
        growthSummary = historyStore.weeklyGrowth()
        refreshAlerts(for: found, running: running, notify: notify)
    }

    private func startSecondaryDiscovery() {
        secondaryDiscoveryTask?.cancel()
        let ignored = preferences.ignoredUnknownCachePaths
        let unknownProvider = self.unknownCacheProvider
        let duplicateProvider = self.duplicateModelProvider

        secondaryDiscoveryTask = Task {
            async let discoveredUnknown = Task.detached(priority: .utility) {
                unknownProvider(ignored)
            }.value
            async let discoveredDuplicates = Task.detached(priority: .utility) {
                duplicateProvider()
            }.value

            let (unknown, duplicates) = await (discoveredUnknown, discoveredDuplicates)
            guard !Task.isCancelled else { return }
            unknownCaches = unknown
            duplicateModelGroups = duplicates
        }
    }

    var aiLastScanDateText: String {
        guard let aiLastScanDate else { return "未スキャン" }
        return aiLastScanDate.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: - Cleanup

    func requestCleanup(_ selection: [CleanupCandidate]) {
        let actionable = selection.filter { !$0.isGuidanceOnly }
        guard !isAIInteractionLocked, !actionable.isEmpty else { return }
        clearDeleteFeedback()
        refreshRunningTools()
        let items = planner.plan(actionable, running: runningSnapshot)
        isAwaitingCleanupConfirmation = true
        onCleanupRequested?(items)
    }

    func cancelCleanup() {
        isAwaitingCleanupConfirmation = false
        purgeTargets = []
    }

    func confirmCleanup(_ items: [CleanupPlanItem]) async {
        isAwaitingCleanupConfirmation = false
        guard !items.isEmpty else { return }

        isCleaning = true
        NSApp.activate(ignoringOtherApps: true)
        let report = await makeExecutor().execute(items)

        let gone = report.results.flatMap(\.urls).filter { !FileManager.default.fileExists(atPath: $0.path) }
        ScanListUpdater.removeURLs(gone, fromFolders: &allTopFolders, files: &allTopFiles)
        displayedFolders = Array(allTopFolders.prefix(5))
        displayedFiles = Array(allTopFiles.prefix(5))

        isCleaning = false
        refreshVolumeInfo()
        refreshLedger()
        setDeleteFeedback(report.failures.isEmpty ? .success(report.summaryMessage) : .failure(report.summaryMessage))
        startAIScan()
    }

    // MARK: - Trash ledger

    func refreshLedger() {
        ledgerBytes = ledger.totalBytes
    }

    func requestPurgeLedger() {
        guard preferences.allowPurgingFukuroTrash, !isAIInteractionLocked else { return }
        // Fixed here so that only what the confirmation shows is deleted.
        purgeTargets = ledger.pruneAndLoad()
        ledgerBytes = purgeTargets.reduce(0) { $0 + $1.bytes }
        guard ledgerBytes > 0 else { return }
        isAwaitingCleanupConfirmation = true
        onPurgeLedgerRequested?(ledgerBytes)
    }

    func confirmPurgeLedger() async {
        isAwaitingCleanupConfirmation = false
        let targets = purgeTargets
        purgeTargets = []
        guard preferences.allowPurgingFukuroTrash else { return }

        isCleaning = true
        let ledger = self.ledger
        let result = await Task.detached { ledger.purge(targets) }.value
        isCleaning = false

        refreshVolumeInfo()
        refreshLedger()
        var notes: [String] = []
        if result.failedCount > 0 { notes.append("\(result.failedCount) 件は削除できませんでした") }
        if result.keptCount > 0 { notes.append("\(result.keptCount) 件は内容が変わったか確認できないため、ゴミ箱に残しました") }
        if !notes.isEmpty {
            setDeleteFeedback(.failure("\(ByteFormat.string(from: result.freedBytes)) を完全に削除しました（\(notes.joined(separator: "、"))）"))
        } else {
            setDeleteFeedback(.success("\(ByteFormat.string(from: result.freedBytes)) を完全に削除しました"))
        }
    }

    func openTrash() {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        NSWorkspace.shared.open(trash)
    }

    func openSettings() {
        onOpenSettingsRequested?()
    }

    func requestDelete(_ item: FileItem) {
        guard !isInteractionLocked else { return }
        guard isDeletable(item.url) else { return }
        clearDeleteFeedback()
        deletingItemID = item.id
        onDeleteRequested?(item)
    }

    func cancelDelete() {
        deletingItemID = nil
    }

    func confirmDelete(_ item: FileItem, including additionalURLs: [URL] = []) async {
        guard !isScanning else {
            deletingItemID = nil
            return
        }

        deletingItemID = item.id
        NSApp.activate(ignoringOtherApps: true)

        var urlsToRecycle = additionalURLs
        if !urlsToRecycle.contains(where: { $0.standardizedFileURL == item.url.standardizedFileURL }) {
            urlsToRecycle.insert(item.url, at: 0)
        }

        do {
            let movedURLs = try await trashService.recycle(urlsToRecycle)
            ScanListUpdater.removeItem(item, fromFolders: &allTopFolders, files: &allTopFiles)
            ScanListUpdater.removeURLs(movedURLs, fromFolders: &allTopFolders, files: &allTopFiles)
            displayedFolders = Array(allTopFolders.prefix(5))
            displayedFiles = Array(allTopFiles.prefix(5))
            refreshVolumeInfo()

            var message = movedURLs.count > 1
                ? "ゴミ箱に移動しました: \(item.name)（関連 \(movedURLs.count) 件）"
                : "ゴミ箱に移動しました: \(item.name)"
            message += "。空き容量を実際に増やすにはゴミ箱を空にしてください。"
            if item.isDirectory {
                message += " 一覧が古い可能性があります。再スキャンしてください。"
            }
            setDeleteFeedback(.success(message))
        } catch is TrashError {
            setDeleteFeedback(.failure("対象が見つかりませんでした（一覧が古い可能性があります）"))
        } catch {
            setDeleteFeedback(.failure("ゴミ箱への移動に失敗しました: \(error.localizedDescription)"))
        }

        deletingItemID = nil
    }

    func revealInFinder(_ item: FileItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func setLaunchAtLogin(enabled: Bool) {
        launchAtLoginError = nil

        do {
            try launchAtLogin.setEnabled(enabled)
            refreshLaunchAtLoginStatus()
        } catch {
            launchAtLoginError = error.localizedDescription
            refreshLaunchAtLoginStatus()
        }
    }

    func openLoginItemsSettings() {
        onOpenLoginItemsSettings?()
    }

    func performOpenLoginItemsSettings() {
        launchAtLogin.openSystemSettings()
    }

    func dismissDeleteFeedback() {
        clearDeleteFeedback()
    }

    func quit() {
        NSApp.terminate(nil)
    }

    func waitForAIScanAndDiscovery() async {
        await aiScanTask?.value
        await secondaryDiscoveryTask?.value
    }

    func waitForHomeScan() async {
        await scanTask?.value
    }

    private func apply(_ update: ScanUpdate) {
        allTopFolders = update.topFolders
        allTopFiles = update.topFiles
        displayedFolders = Array(update.topFolders.prefix(5))
        displayedFiles = Array(update.topFiles.prefix(5))
        scannedItemCount = update.scannedItemCount
        skippedItemCount = update.skippedItemCount
        currentTopLevelName = update.currentTopLevelName

        if update.isFinal {
            scanState = .finished
            lastScanDate = Date()
        } else if case .failed = scanState {
            // Keep failed state until user rescans.
        } else {
            scanState = .scanning
        }
    }

    private func setDeleteFeedback(_ feedback: DeleteFeedback) {
        deleteFeedbackDismissTask?.cancel()
        deleteFeedbackDismissTask = nil
        deleteFeedback = feedback

        // Keep failure messages visible until the user explicitly dismisses them.
        guard !feedback.isFailure else { return }

        deleteFeedbackDismissTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if deleteFeedback == feedback {
                deleteFeedback = nil
            }
        }
    }

    private func clearDeleteFeedback() {
        deleteFeedbackDismissTask?.cancel()
        deleteFeedbackDismissTask = nil
        deleteFeedback = nil
    }
}
