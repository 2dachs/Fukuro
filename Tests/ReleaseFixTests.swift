import XCTest
@testable import Fukuro

// Regression tests for the fixes made for 0.9.2.

private func makeHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("fukuro-092-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath().standardizedFileURL
}

private func write(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 1, count: 8_192).write(to: url)
}

private func builtinRules() throws -> [CleanupRule] {
    let url = try XCTUnwrap(Bundle.main.url(forResource: "builtin", withExtension: "json"))
    return try RulePackLoader.decode(Data(contentsOf: url)).rules
}

private func candidate(
    _ ruleID: String, bytes: Int64, host: ToolProcessMatcher? = nil, tier: SafetyTier = .safe,
    methods: [CleanupMethod] = [.trash], units: [CleanupUnit] = []
) -> CleanupCandidate {
    CleanupCandidate(
        id: ruleID, ruleID: ruleID, toolName: ruleID, title: ruleID, detail: "", category: .devRuntime, tier: tier,
        urls: [URL(fileURLWithPath: "/tmp/\(ruleID)")], reclaimableBytes: bytes, lastUsed: nil, methods: methods,
        hostProcess: host, units: units
    )
}

/// Every command resolves, so a rule that still declared one would be planned with it.
private struct EveryBinaryRunner: ToolCommandRunning {
    func resolveBinary(for spec: CommandSpec) -> URL? { URL(fileURLWithPath: "/usr/bin/true") }
    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        XCTFail("no command may run: \(spec.displayText)")
        return CommandOutcome(exitCode: 1, output: "", timedOut: false)
    }
}

private struct NoBinaryRunner: ToolCommandRunning {
    func resolveBinary(for spec: CommandSpec) -> URL? { nil }
    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        CommandOutcome(exitCode: 1, output: "", timedOut: false)
    }
}

private final class Recorder: CleanupExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var ruleIDs: [String] { lock.withLock { recorded } }
    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport {
        lock.withLock { recorded += items.map(\.candidate.ruleID) }
        return CleanupReport(results: [])
    }
}

private let gb = AlertThresholds.gigabyte

// MARK: - A. Auto-clean and running tools

final class AutoCleanRunningToolTests: XCTestCase {
    private func autoClean(_ candidates: [CleanupCandidate], running: RunningSnapshot = .empty) async throws -> [String] {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let recorder = Recorder()
        let engine = AutoCleanupEngine(
            executor: recorder, logStore: AutoCleanupLogStore(fileURL: home.appendingPathComponent("a.json")), minimumTotalBytes: 0
        )
        _ = await engine.run(candidates: candidates, enabledRuleIDs: Set(candidates.map(\.ruleID)), running: running)
        return recorder.ruleIDs
    }

    func testItemsWhoseToolCannotBeCheckedAreNeverAutoCleaned() async throws {
        let ran = try await autoClean([
            candidate("unknown", bytes: gb),
            candidate("empty", bytes: gb, host: ToolProcessMatcher()),
            candidate("known", bytes: gb, host: ToolProcessMatcher(names: ["tool"])),
        ])
        XCTAssertEqual(ran, ["known"])
    }

    func testEveryBuiltinRuleOfferedForAutoCleanIsSkippedWhileItsToolRuns() async throws {
        let offered = try builtinRules().filter(\.supportsAutoClean)
        XCTAssertTrue(Set(offered.map(\.id)).isSuperset(of: ["t3code.cache", "antigravity.cache", "claude-code.cache", "xcode.derived"]))
        for rule in offered {
            let matcher = try XCTUnwrap(rule.matcher, rule.id)
            let item = candidate(rule.id, bytes: gb, host: matcher)
            for name in matcher.names {
                let ran = try await autoClean([item], running: RunningSnapshot(bundleIDs: [], processNames: [name]))
                XCTAssertTrue(ran.isEmpty, "\(rule.id) \(name)")
            }
            for bundleID in matcher.bundleIDs {
                let ran = try await autoClean([item], running: RunningSnapshot(bundleIDs: [bundleID], processNames: []))
                XCTAssertTrue(ran.isEmpty, "\(rule.id) \(bundleID)")
            }
        }
    }

    func testRulesWithoutProcessInformationAreNotOffered() throws {
        for rule in try builtinRules() where rule.matcher == nil {
            XCTAssertFalse(rule.supportsAutoClean, rule.id)
        }
    }
}

// MARK: - B. The safe total equals what the sheet preselects

@MainActor
final class SafeTotalTests: XCTestCase {
    private final class Running: @unchecked Sendable { var snapshot = RunningSnapshot.empty }

    private func makeViewModel(_ candidates: [CleanupCandidate], home: URL, running: Running) throws -> PopoverViewModel {
        PopoverViewModel(
            preferences: FukuroPreferences(defaults: try makeTestDefaults()),
            ledger: TrashLedger(fileURL: home.appendingPathComponent("l.json"), trashDirectory: home.appendingPathComponent(".Trash")),
            runner: NoBinaryRunner(),
            executor: Recorder(),
            aiScanProvider: { _ in AsyncStream { c in candidates.forEach { c.yield($0) }; c.finish() } },
            activeRuleIDsProvider: { _ in [] },
            runningSnapshotProvider: { running.snapshot },
            historyStore: SizeHistoryStore(fileURL: home.appendingPathComponent("h.json")),
            autoCleanupLogStore: AutoCleanupLogStore(fileURL: home.appendingPathComponent("a.json")),
            unknownCacheProvider: { _ in [] },
            duplicateModelProvider: { [] },
            userRulesProblemProvider: { nil }
        )
    }

    func testTotalMatchesThePreselectionAndFollowsRunningTools() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let recent = CleanupUnit(urls: [URL(fileURLWithPath: "/tmp/new")], bytes: 3 * gb, lastModified: Date())
        let old = CleanupUnit(urls: [URL(fileURLWithPath: "/tmp/old")], bytes: 2 * gb, lastModified: .distantPast)
        let command = CleanupMethod.command(CommandSpec(command: ["missing"], binaryCandidates: []))
        let running = Running()
        running.snapshot = RunningSnapshot(bundleIDs: ["app.busy"], processNames: [])
        let vm = try makeViewModel([
            candidate("idle", bytes: 12 * gb),
            candidate("busy", bytes: 7 * gb, host: ToolProcessMatcher(bundleIDs: ["app.busy"])),
            candidate("aged", bytes: 5 * gb, units: [recent, old]),
            candidate("no-binary", bytes: 4 * gb, methods: [command]),
            candidate("history", bytes: 9 * gb, tier: .caution),
        ], home: home, running: running)
        var sheet: [CleanupPlanItem] = []
        vm.onCleanupRequested = { sheet = $0 }

        func assertSheetMatchesTotal(_ expected: Int64, line: UInt = #line) {
            vm.requestCleanup(vm.candidates)
            let selected = CleanupConfirmSheetView.initialSelection(sheet)
            let bytes = sheet.filter { selected.contains($0.id) }
                .reduce(Int64(0)) { $0 + $1.candidate.filteredBytes(for: CleanupPlanItem.initialAgeFilter) }
            XCTAssertEqual(bytes, expected, line: line)
            XCTAssertEqual(vm.safeReclaimableBytes, expected, line: line)
            XCTAssertEqual(Set(vm.safeCandidates.map(\.id)), selected, line: line)
            vm.cancelCleanup()
        }

        vm.startAIScan()
        await vm.waitForAIScanAndDiscovery()
        XCTAssertEqual(vm.safeReclaimableBytes, 14 * gb)
        XCTAssertEqual(vm.runningSafeCount, 1)
        XCTAssertEqual(vm.runningSafeBytes, 7 * gb)
        XCTAssertTrue(vm.activeAlerts.contains { $0.message.contains(ByteFormat.string(from: 14 * gb)) })
        assertSheetMatchesTotal(14 * gb)

        // The tool quits while the list is on screen.
        running.snapshot = .empty
        assertSheetMatchesTotal(21 * gb)
        XCTAssertEqual(vm.runningSafeCount, 0)
        XCTAssertTrue(vm.activeAlerts.contains { $0.message.contains(ByteFormat.string(from: 21 * gb)) })
    }

    func testStartingAToolDoesNotResetTheReminderInterval() {
        let evaluator = AlertEvaluator()
        let now = Date()
        func input(_ idle: Int64, running: Int64) -> AlertEvaluationInput {
            AlertEvaluationInput(
                availableDiskBytes: nil, totalDiskBytes: nil, growthDeltaBytes: nil,
                safeReclaimableBytes: idle, runningSafeBytes: running
            )
        }
        let first = evaluator.evaluate(input: input(12 * gb, running: 0), previousState: AlertMonitorState(), now: now)
        XCTAssertEqual(first.alertsToNotify.count, 1)

        let hidden = evaluator.evaluate(input: input(gb, running: 11 * gb), previousState: first.nextState, now: now.addingTimeInterval(86_400))
        XCTAssertTrue(hidden.activeAlerts.isEmpty, "nothing worth cleaning right now")

        let back = evaluator.evaluate(input: input(12 * gb, running: 0), previousState: hidden.nextState, now: now.addingTimeInterval(2 * 86_400))
        XCTAssertEqual(back.activeAlerts.count, 1)
        XCTAssertTrue(back.alertsToNotify.isEmpty, "still within 7 days of the first notification")

        let cleaned = evaluator.evaluate(input: input(gb, running: gb), previousState: back.nextState, now: now)
        XCTAssertFalse(cleaned.nextState[.safeReclaimable].isActive)
    }
}

// MARK: - C. Changing the rules is not growth

@MainActor
final class RuleChangeGrowthTests: XCTestCase {
    private let now = Date()

    private func growth(
        before: [CleanupCandidate], scannedBefore: Set<String>?, after: [CleanupCandidate], scannedAfter: Set<String>
    ) throws -> GrowthSummary? {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("h.json")
        SizeHistoryStore(fileURL: file).record(
            candidates: before, scannedRuleIDs: scannedBefore, availableDiskBytes: nil, now: now.addingTimeInterval(-7 * 86_400)
        )
        // Reloaded from disk, like after an update.
        let store = SizeHistoryStore(fileURL: file)
        store.record(candidates: after, scannedRuleIDs: scannedAfter, availableDiskBytes: nil, now: now)
        return store.weeklyGrowth(now: now)
    }

    private func isAlerted(_ growth: GrowthSummary?) -> Bool {
        !AlertEvaluator().evaluate(
            input: AlertEvaluationInput(
                availableDiskBytes: nil, totalDiskBytes: nil, growthDeltaBytes: growth?.deltaBytes, safeReclaimableBytes: 0
            ),
            previousState: AlertMonitorState()
        ).activeAlerts.isEmpty
    }

    func testAddedOrReenabledRuleIsNotGrowth() throws {
        let a = candidate("a", bytes: gb), added = candidate("added", bytes: 20 * gb)
        for scannedBefore in [["a"], nil] as [Set<String>?] { // nil: recorded by an earlier version
            let result = try growth(before: [a], scannedBefore: scannedBefore, after: [a, added], scannedAfter: ["a", "added"])
            XCTAssertEqual(result?.deltaBytes, 0)
            XCTAssertEqual(result?.topTools.count, 0)
            XCTAssertFalse(isAlerted(result))
        }
    }

    func testDisabledRuleIsNotShrinkage() throws {
        let a = candidate("a", bytes: gb), off = candidate("off", bytes: 20 * gb)
        let result = try growth(before: [a, off], scannedBefore: ["a", "off"], after: [a], scannedAfter: ["a"])
        XCTAssertEqual(result?.deltaBytes, 0)
    }

    func testNothingComparableShowsNothing() throws {
        XCTAssertNil(try growth(
            before: [candidate("a", bytes: gb)], scannedBefore: ["a"], after: [candidate("b", bytes: 9 * gb)], scannedAfter: ["b"]
        ))
    }

    func testCacheThatFirstAppearsUnderAnActiveRuleIsStillGrowth() throws {
        let result = try growth(
            before: [], scannedBefore: ["a"], after: [candidate("a", bytes: 6 * gb)], scannedAfter: ["a"]
        )
        XCTAssertEqual(result?.deltaBytes, 6 * gb)
        XCTAssertTrue(isAlerted(result))
    }

    func testViewModelRecordsWhichRulesWereOn() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let preferences = FukuroPreferences(defaults: try makeTestDefaults())
        preferences.disabledRuleIDs = ["off"]
        let store = SizeHistoryStore(fileURL: home.appendingPathComponent("h.json"))
        let vm = PopoverViewModel(
            preferences: preferences,
            ledger: TrashLedger(fileURL: home.appendingPathComponent("l.json"), trashDirectory: home),
            aiScanProvider: { _ in AsyncStream { $0.finish() } },
            activeRuleIDsProvider: { Set(["on", "off"]).subtracting($0) },
            runningSnapshotProvider: { .empty },
            historyStore: store,
            autoCleanupLogStore: AutoCleanupLogStore(fileURL: home.appendingPathComponent("a.json")),
            unknownCacheProvider: { _ in [] },
            duplicateModelProvider: { [] },
            userRulesProblemProvider: { nil }
        )
        vm.startAIScan()
        await vm.waitForAIScanAndDiscovery()
        XCTAssertEqual(store.allSnapshots.last?.scannedRuleIDs, ["on"])

        preferences.disabledRuleIDs = []
        await vm.runBackgroundCheck()
        XCTAssertEqual(store.allSnapshots.last?.scannedRuleIDs, ["off", "on"])
    }
}

// MARK: - D. Homebrew

final class HomebrewRuleTests: XCTestCase {
    func testOnlyRegeneratedFoldersAreMovedToTheTrash() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cache = home.appendingPathComponent("Library/Caches/Homebrew")
        // `Backup` holds files brew moved out of the way while linking; nothing recreates them.
        for path in ["downloads/a.tar.gz", "api/names.txt", "Backup/bin/tool"] { try write(cache.appendingPathComponent(path)) }

        let rules = try builtinRules().filter { $0.id == "homebrew.cache" }
        XCTAssertEqual(rules.first?.cleanupMethods(), [.trash])
        XCTAssertNil(rules.first?.consequence)
        var found: [CleanupCandidate] = []
        for await c in AICacheScanner(home: home, rules: rules).scan() { found.append(c) }
        let plan = CleanupPlanner(runner: EveryBinaryRunner()).plan(found, running: .empty)
        XCTAssertEqual(CleanupConfirmSheetView.initialSelection(plan).count, 2)
        XCTAssertTrue(plan.allSatisfy { $0.method == .trash && $0.fallback == nil })

        let trash = home.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let executor = CleanupExecutor(
            trash: TrashService(destinationRecycler: { urls in
                try Dictionary(uniqueKeysWithValues: urls.map { url in
                    let destination = trash.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: destination)
                    return (url, destination)
                })
            }),
            runner: EveryBinaryRunner(),
            ledger: TrashLedger(fileURL: home.appendingPathComponent("l.json"), trashDirectory: trash),
            guardian: PopoverViewModel.makeGuardian(home: home, rules: rules)
        )
        let report = await executor.execute(plan)

        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertGreaterThan(report.trashedBytes, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), ["Backup"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.appendingPathComponent("Backup/bin/tool").path))
    }

    func testNoBuiltinRuleRunsBrew() throws {
        for rule in try builtinRules() {
            XCTAssertFalse(rule.methods.contains { $0.command?.first?.contains("brew") == true }, rule.id)
        }
    }
}
