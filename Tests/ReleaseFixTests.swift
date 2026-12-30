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
