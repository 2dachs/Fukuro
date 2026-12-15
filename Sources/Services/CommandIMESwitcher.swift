import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import os

/// Action produced when a standalone left/right Command key tap is detected.
enum CommandIMEAction: Equatable, Sendable {
    case switchToEnglish
    case switchToJapanese
}

enum CommandKeySide: Equatable, Sendable {
    case left
    case right
}

struct InputSourceDescriptor: Equatable, Sendable {
    let id: String
    let isASCIICapable: Bool
    let languages: [String]
}

enum InputSourceResolver {
    static func preferredEnglishSourceID(
        from sources: [InputSourceDescriptor],
        systemASCIILayoutID: String?
    ) -> String? {
        if let systemASCIILayoutID,
           sources.contains(where: { $0.id == systemASCIILayoutID }) {
            return systemASCIILayoutID
        }
        if let keyLayout = sources.first(where: { $0.isASCIICapable && $0.id.contains(".keylayout.") }) {
            return keyLayout.id
        }
        return sources.first(where: { $0.isASCIICapable })?.id
    }

    static func preferredJapaneseSourceID(from sources: [InputSourceDescriptor]) -> String? {
        let excludedSubstrings = ["Katakana", "HalfWidth", "FullWidth", "Roman"]
        let candidates = sources.filter { source in
            !source.isASCIICapable && (
                source.languages.contains("ja")
                || source.id.localizedCaseInsensitiveContains("Japanese")
                || source.id.localizedCaseInsensitiveContains("Kotoeri")
                || source.id.localizedCaseInsensitiveContains("ATOK")
            )
        }
        if let primary = candidates.first(where: { candidate in
            !excludedSubstrings.contains(where: { candidate.id.contains($0) })
        }) {
            return primary.id
        }
        return candidates.first?.id
    }
}

/// Pure state machine that distinguishes standalone Left/Right Command taps
/// from shortcut combinations, modifier chords, mouse chords, and long holds.
struct CommandTapStateMachine: Sendable {
    static let leftCommandKeyCode: UInt16 = 55   // kVK_Command (0x37)
    static let rightCommandKeyCode: UInt16 = 54  // kVK_RightCommand (0x36)

    enum State: Equatable, Sendable {
        case idle
        case pressed(side: CommandKeySide, timestamp: TimeInterval)
        case cancelled
    }

    private(set) var state: State = .idle
    let maxTapDuration: TimeInterval

    init(maxTapDuration: TimeInterval = 0.6) {
        self.maxTapDuration = maxTapDuration
    }

    mutating func handleFlagsChanged(
        keyCode: UInt16,
        leftCommandDown: Bool,
        rightCommandDown: Bool,
        hasOtherModifiers: Bool,
        timestamp: TimeInterval
    ) -> CommandIMEAction? {
        // Both Command keys released
        if !leftCommandDown && !rightCommandDown {
            defer { state = .idle }
            guard case let .pressed(side, pressedAt) = state else {
                return nil
            }
            guard !hasOtherModifiers else {
                return nil
            }
            let elapsed = timestamp - pressedAt
            guard elapsed >= 0, elapsed <= maxTapDuration else {
                return nil
            }
            return side == .left ? .switchToEnglish : .switchToJapanese
        }

        // Any other modifier or both Command keys pressed simultaneously cancels the tap
        if hasOtherModifiers || (leftCommandDown && rightCommandDown) {
            state = .cancelled
            return nil
        }

        // Exactly one Command key is down and no other modifier is down
        let activeSide: CommandKeySide?
        if leftCommandDown && keyCode == Self.leftCommandKeyCode {
            activeSide = .left
        } else if rightCommandDown && keyCode == Self.rightCommandKeyCode {
            activeSide = .right
        } else {
            activeSide = nil
        }

        switch state {
        case .idle:
            if let side = activeSide {
                state = .pressed(side: side, timestamp: timestamp)
            } else {
                state = .cancelled
            }
        case .pressed(let currentSide, _):
            if let side = activeSide, side != currentSide {
                state = .cancelled
            } else if activeSide == nil {
                state = .cancelled
            }
        case .cancelled:
            break
        }

        return nil
    }

    mutating func handleOtherInput() {
        if case .pressed = state {
            state = .cancelled
        }
    }

    mutating func reset() {
        state = .idle
    }
}

/// Owns the CGEventTap on a dedicated thread so tap detection never waits on a busy main
/// thread, and measures tap duration with the events' own timestamps.
final class CommandTapMonitor: @unchecked Sendable {
    private static let leftDeviceCommandMask: UInt64 = 0x0000_0008
    private static let rightDeviceCommandMask: UInt64 = 0x0000_0010

    private let onAction: @Sendable (CommandIMEAction) -> Void
    private let logger = Logger(subsystem: "Sukima", category: "CommandIME")
    private var stateMachine = CommandTapStateMachine()
    private var eventTap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var thread: Thread?

    init(onAction: @escaping @Sendable (CommandIMEAction) -> Void) {
        self.onAction = onAction
    }

    /// Creates the tap and starts its run loop thread. Returns false if the tap can't be created.
    func start() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                if let userInfo {
                    Unmanaged<CommandTapMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                        .handle(type: type, event: event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            return false
        }
        eventTap = tap

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            runLoop = CFRunLoopGetCurrent()
            ready.signal()
            CFRunLoopRun()
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        thread.name = "Sukima.CommandTap"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        ready.wait()
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoop {
            CFRunLoopStop(runLoop)
        }
        eventTap = nil
        runLoop = nil
        thread = nil
    }

    // Runs on the tap thread only.
    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            logger.notice("Event tap was disabled (\(type.rawValue)); re-enabling")
            stateMachine.reset()
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        switch type {
        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let rawFlags = flags.rawValue

            var leftDown = (rawFlags & Self.leftDeviceCommandMask) != 0
            var rightDown = (rawFlags & Self.rightDeviceCommandMask) != 0

            // Fallback for virtual or third-party keyboards that only set maskCommand
            if !leftDown && !rightDown && flags.contains(.maskCommand) {
                if keyCode == CommandTapStateMachine.leftCommandKeyCode {
                    leftDown = true
                } else if keyCode == CommandTapStateMachine.rightCommandKeyCode {
                    rightDown = true
                }
            }

            let otherModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
            let hasOtherModifiers = !flags.intersection(otherModifiers).isEmpty

            // Event timestamp (ns since boot) is when the key actually changed, independent of
            // how late this callback runs.
            let timestamp = TimeInterval(event.timestamp) / 1_000_000_000
            let before = stateMachine.state
            let action = stateMachine.handleFlagsChanged(
                keyCode: keyCode,
                leftCommandDown: leftDown,
                rightCommandDown: rightDown,
                hasOtherModifiers: hasOtherModifiers,
                timestamp: timestamp
            )
            if keyCode == CommandTapStateMachine.leftCommandKeyCode
                || keyCode == CommandTapStateMachine.rightCommandKeyCode
                || action != nil {
                logger.debug("flagsChanged key=\(keyCode) flags=0x\(String(rawFlags, radix: 16), privacy: .public) L=\(leftDown) R=\(rightDown) other=\(hasOtherModifiers) \(String(describing: before), privacy: .public) -> \(String(describing: self.stateMachine.state), privacy: .public)")
            }
            if let action {
                onAction(action)
            } else if case let .pressed(_, pressedAt) = before, !leftDown, !rightDown {
                logger.notice("Command tap ignored (held \(timestamp - pressedAt, format: .fixed(precision: 3))s, other=\(hasOtherModifiers))")
            }

        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            stateMachine.handleOtherInput()

        default:
            break
        }
    }
}

/// Monitors global Command key taps and switches input mode:
/// - Left Command single tap  -> English (ASCII keyboard layout, e.g. ABC)
/// - Right Command single tap -> Japanese (IME base mode)
@MainActor
final class CommandIMESwitcher: ObservableObject {
    @Published private(set) var isAccessibilityGranted: Bool
    @Published private(set) var isRunning = false

    private var isEnabled = false
    private var monitor: CommandTapMonitor?
    private var permissionPollTask: Task<Void, Never>?
    private var switchGeneration = 0
    private let logger = Logger(subsystem: "Sukima", category: "CommandIME")

    init() {
        self.isAccessibilityGranted = AXIsProcessTrusted()
    }

    func setEnabled(_ enabled: Bool, promptIfNeeded: Bool = false) {
        isEnabled = enabled
        if !enabled {
            stopPermissionPolling()
            stopEventTap()
            isAccessibilityGranted = AXIsProcessTrusted()
            return
        }

        let granted = checkAccessibility(prompt: promptIfNeeded)
        isAccessibilityGranted = granted
        logger.notice("setEnabled(true): accessibility granted=\(granted)")

        if granted {
            stopPermissionPolling()
            startEventTapIfNeeded()
        } else {
            stopEventTap()
            startPermissionPolling()
        }
    }

    func refreshAccessibilityStatus() {
        let granted = AXIsProcessTrusted()
        isAccessibilityGranted = granted

        guard isEnabled else {
            stopPermissionPolling()
            stopEventTap()
            return
        }

        if granted {
            stopPermissionPolling()
            startEventTapIfNeeded()
        } else {
            stopEventTap()
            startPermissionPolling()
        }
    }

    func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Private

    private func checkAccessibility(prompt: Bool) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    private func startPermissionPolling() {
        guard permissionPollTask == nil else { return }
        permissionPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { break }
                self.refreshAccessibilityStatus()
                if self.isAccessibilityGranted || !self.isEnabled {
                    break
                }
            }
        }
    }

    private func stopPermissionPolling() {
        permissionPollTask?.cancel()
        permissionPollTask = nil
    }

    private func startEventTapIfNeeded() {
        guard monitor == nil else {
            isRunning = true
            return
        }
        let monitor = CommandTapMonitor { [weak self] action in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.perform(action) }
            }
        }
        guard monitor.start() else {
            logger.error("CGEvent.tapCreate failed (accessibility not effective for this binary?)")
            isRunning = false
            return
        }
        logger.notice("Event tap started")
        self.monitor = monitor
        self.isRunning = true
    }

    private func stopEventTap() {
        monitor?.stop()
        monitor = nil
        isRunning = false
    }

    private func perform(_ action: CommandIMEAction) {
        switchGeneration &+= 1
        let generation = switchGeneration
        guard let targetID = resolveTargetSourceID(for: action) else {
            logger.notice("No target input source for \(String(describing: action), privacy: .public)")
            return
        }
        logger.notice("Tap \(String(describing: action), privacy: .public): \(self.currentSourceID() ?? "nil", privacy: .public) -> \(targetID, privacy: .public)")

        switch action {
        case .switchToEnglish:
            // Selecting an ASCII keyboard layout via TIS takes effect immediately in the focused app.
            enforce(targetID: targetID, generation: generation, attempt: 0)
        case .switchToJapanese:
            // TISSelectInputSource into a CJK input method from a background app often only updates
            // the menu bar while the focused app keeps typing ASCII (long-standing macOS bug).
            // A JIS Kana key press is handled by the focused app's own input context, so it switches
            // for real; TIS selection is only the fallback if the key had no effect.
            postKanaKey()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.enforce(targetID: targetID, generation: generation, attempt: 1)
            }
        }
    }

    private func postKanaKey() {
        let source = CGEventSource(stateID: .privateState)
        let keyCode = CGKeyCode(kVK_JIS_Kana)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return }
        // Explicitly no modifiers, so it can't become Command+Kana if the HID state still has ⌘ down.
        down.flags = []
        up.flags = []
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// Selects `targetID` and re-checks a few times shortly afterwards; if anything (an IME,
    /// a per-document input source restore, a late key event) switched it away, select it again.
    private func enforce(targetID: String, generation: Int, attempt: Int) {
        guard generation == switchGeneration else { return }
        if currentSourceID() != targetID {
            if attempt > 0 {
                logger.notice("Input source reverted to \(self.currentSourceID() ?? "nil", privacy: .public); reselecting \(targetID, privacy: .public)")
            }
            selectSource(id: targetID)
        }
        let delays: [Double] = [0.05, 0.15, 0.3, 0.6]
        guard attempt < delays.count else {
            logger.notice("Final input source: \(self.currentSourceID() ?? "nil", privacy: .public) (target \(targetID, privacy: .public))")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
            self?.enforce(targetID: targetID, generation: generation, attempt: attempt + 1)
        }
    }

    private func resolveTargetSourceID(for action: CommandIMEAction) -> String? {
        let descriptors = selectableKeyboardSources().map(\.descriptor)
        let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        let currentID = current.flatMap { inputSourceID($0) }
        let currentIsASCII = current.map { isInputSourceASCIICapable($0) } ?? false

        switch action {
        case .switchToEnglish:
            let systemASCIIID = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()
                .map { $0.takeRetainedValue() }
                .flatMap { inputSourceID($0) }
            return InputSourceResolver.preferredEnglishSourceID(
                from: descriptors,
                systemASCIILayoutID: systemASCIIID
            )
        case .switchToJapanese:
            // Already in a Japanese (non-ASCII) mode such as Katakana: keep it.
            if !currentIsASCII, let currentID { return currentID }
            return InputSourceResolver.preferredJapaneseSourceID(from: descriptors)
        }
    }

    private func selectableKeyboardSources() -> [(descriptor: InputSourceDescriptor, source: TISInputSource)] {
        let filter = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true,
        ] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
            return []
        }
        return list.compactMap { source in
            guard let id = inputSourceID(source) else { return nil }
            let descriptor = InputSourceDescriptor(
                id: id,
                isASCIICapable: isInputSourceASCIICapable(source),
                languages: inputSourceLanguages(source)
            )
            return (descriptor, source)
        }
    }

    private func selectSource(id: String) {
        guard let source = selectableKeyboardSources().first(where: { $0.descriptor.id == id })?.source else {
            return
        }
        let status = TISSelectInputSource(source)
        if status != noErr {
            logger.error("TISSelectInputSource(\(id, privacy: .public)) failed: \(status)")
        }
    }

    private func currentSourceID() -> String? {
        TISCopyCurrentKeyboardInputSource().flatMap { inputSourceID($0.takeRetainedValue()) }
    }

    private func inputSourceID(_ source: TISInputSource) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private func isInputSourceASCIICapable(_ source: TISInputSource) -> Bool {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue())
    }

    private func inputSourceLanguages(_ source: TISInputSource) -> [String] {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages) else { return [] }
        return Unmanaged<CFArray>.fromOpaque(ptr).takeUnretainedValue() as? [String] ?? []
    }
}
