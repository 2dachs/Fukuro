import XCTest
@testable import Fukuro

private func makeTempHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("sukima-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

private func write(_ bytes: Int, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 1, count: bytes).write(to: url)
}

private func makeRule(
    id: String = "test.rule",
    paths: [String],
    tier: SafetyTier = .safe,
    granularity: RuleGranularity = .directory,
    methods: [RuleMethodDefinition] = [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)]
) -> CleanupRule {
    CleanupRule(
        id: id, tool: "Tool", title: nil, detail: nil, category: .devRuntime,
        paths: paths, tier: tier, granularity: granularity, methods: methods,
        process: nil, disabled: nil, verified: nil
    )
}

final class RulePackTests: XCTestCase {
    func testBuiltinPackDecodesAndEveryRulePassesTheGuard() throws {
        // Read from the test bundle: touching ~/Desktop from the test host triggers a permission prompt.
        let file = try XCTUnwrap(Bundle(for: RulePackTests.self).url(forResource: "builtin", withExtension: "json"))
        let pack = try RulePackLoader.decode(Data(contentsOf: file))
        let home = URL(fileURLWithPath: "/Users/tester")
        let result = RulePackLoader.validated(pack.rules, guardian: AICacheSafetyGuard(home: home))

        XCTAssertTrue(result.rejectedIDs.isEmpty, "rejected: \(result.rejectedIDs)")
        XCTAssertEqual(Set(pack.rules.map(\.id)).count, pack.rules.count, "rule ids must be unique")
    }

    func testBraceExpansion() {
        XCTAssertEqual(
            Set(RulePackLoader.expandBraces("~/a/{x,y}/{p,q}")),
            ["~/a/x/p", "~/a/x/q", "~/a/y/p", "~/a/y/q"]
        )
        XCTAssertEqual(RulePackLoader.expandBraces("~/plain"), ["~/plain"])
    }

    func testUserRuleOverridesAndDisables() {
        let builtin = [makeRule(id: "a", paths: ["~/.cache/a"]), makeRule(id: "b", paths: ["~/.cache/b"])]
        let user = [
            makeRule(id: "a", paths: ["~/.cache/a2"]),
            CleanupRule(
                id: "b", tool: "Tool", title: nil, detail: nil, category: .devRuntime, paths: ["~/.cache/b"],
                tier: .safe, granularity: .directory, methods: [], process: nil, disabled: true, verified: nil
            ),
        ]
        let merged = RulePackLoader.merge(builtin: builtin, user: user)
        XCTAssertEqual(merged.map(\.id), ["a"])
        XCTAssertEqual(merged[0].paths, ["~/.cache/a2"])
    }

    func testRulesTouchingProtectedRootsAreRejected() {
        let home = URL(fileURLWithPath: "/Users/tester")
        let guardian = AICacheSafetyGuard(home: home)
        let rules = [
            makeRule(id: "ok", paths: ["~/.cache/uv"]),
            makeRule(id: "home", paths: ["~"]),
            makeRule(id: "library", paths: ["~/Library"]),
            makeRule(id: "outside", paths: ["/etc"]),
            makeRule(id: "claude-root", paths: ["~/.claude"]),
        ]
        let result = RulePackLoader.validated(rules, guardian: guardian)
        XCTAssertEqual(result.valid.map(\.id), ["ok"])
        XCTAssertEqual(Set(result.rejectedIDs), ["home", "library", "outside", "claude-root"])
    }

    func testCommandMethodIsDroppedForChildrenGranularity() {
        let rule = makeRule(
            paths: ["~/.cache/x"],
            granularity: .children,
            methods: [RuleMethodDefinition(command: ["x"], binaryCandidates: nil, trash: nil), RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)]
        )
        XCTAssertEqual(rule.cleanupMethods(), [.trash])
    }
}

final class SafetyGuardTests: XCTestCase {
    func testCanDeleteRequiresDeclaredRootAndRejectsSymlinkEscape() throws {
        let home = try makeTempHome()
        let outside = try makeTempHome()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: outside)
        }

        let cache = home.appendingPathComponent(".cache/uv")
        try write(10, to: cache.appendingPathComponent("a.bin"))
        let link = home.appendingPathComponent(".cache/escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let guardian = AICacheSafetyGuard(home: home, allowedRoots: [cache, link])
        XCTAssertTrue(guardian.canDelete(cache))
        XCTAssertTrue(guardian.canDelete(cache.appendingPathComponent("a.bin")))
        XCTAssertFalse(guardian.canDelete(home.appendingPathComponent(".cache")), "not under a declared root")
        XCTAssertFalse(guardian.canDelete(link), "symlink leading outside home")
        XCTAssertFalse(guardian.canDelete(home), "home itself")
    }
}

final class ScannerTests: XCTestCase {
    func testScansDirectoriesChildrenAndDropsNestedAndEmpty() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        try write(1000, to: home.appendingPathComponent(".cache/uv/x.bin"))
        try write(2000, to: home.appendingPathComponent(".cache/huggingface/hub/models--org--repo/blob"))
        try write(3000, to: home.appendingPathComponent(".cache/huggingface/hub/models--other--thing/blob"))
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".cache/empty"), withIntermediateDirectories: true
        )
        // Nested rule path must not be counted twice.
        try write(500, to: home.appendingPathComponent(".cache/uv/nested/y.bin"))

        let rules = [
            makeRule(id: "uv", paths: ["~/.cache/uv"]),
            makeRule(id: "uv.nested", paths: ["~/.cache/uv/nested"]),
            makeRule(id: "empty", paths: ["~/.cache/empty"]),
            makeRule(id: "hf", paths: ["~/.cache/huggingface/hub"], tier: .redownloadable, granularity: .children),
            makeRule(id: "missing", paths: ["~/.cache/not-there"]),
        ]
        let targets = AICacheScanner(home: home, rules: rules).resolveTargets()
        XCTAssertEqual(
            Set(targets.map(\.rule.id)), ["uv", "empty", "hf"],
            "nested and missing rules are dropped"
        )
        XCTAssertEqual(targets.filter { $0.rule.id == "hf" }.count, 2)

        let candidates = targets.compactMap { AICacheScanner.makeCandidate($0, home: home) }
        XCTAssertFalse(candidates.contains { $0.ruleID == "empty" }, "0 byte items are dropped")
        let hf = candidates.filter { $0.ruleID == "hf" }.map(\.title).sorted()
        XCTAssertEqual(hf, ["org/repo", "other/thing"])
        XCTAssertGreaterThanOrEqual(candidates.first { $0.ruleID == "uv" }?.reclaimableBytes ?? 0, 1500)
    }

    func testHuggingFaceNaming() {
        XCTAssertEqual(HuggingFaceNaming.displayName(for: "models--mlx-community--Qwen2.5"), "mlx-community/Qwen2.5")
        XCTAssertEqual(HuggingFaceNaming.displayName(for: "plain"), "plain")
    }
}

private struct StubRunner: ToolCommandRunning {
    var binaries: Set<String> = []
    var outcome = CommandOutcome(exitCode: 0, output: "", timedOut: false)
    var onRun: (@Sendable () -> Void)?

    func resolveBinary(for spec: CommandSpec) -> URL? {
        spec.command.first.flatMap { binaries.contains($0) ? URL(fileURLWithPath: "/bin/\($0)") : nil }
    }

    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        onRun?()
        return outcome
    }
}

private func candidate(
    id: String = "c",
    tier: SafetyTier,
    methods: [CleanupMethod],
    urls: [URL] = [URL(fileURLWithPath: "/tmp/x")],
    bytes: Int64 = 100,
    host: ToolProcessMatcher? = nil
) -> CleanupCandidate {
    CleanupCandidate(
        id: id, ruleID: "r", toolName: "Tool", title: "T", detail: "", category: .devRuntime, tier: tier,
        urls: urls, reclaimableBytes: bytes, lastUsed: nil, methods: methods, hostProcess: host
    )
}

final class CleanupPlannerTests: XCTestCase {
    private let spec = CommandSpec(command: ["uv", "cache", "clean"], binaryCandidates: [])

    func testSafeTierPrefersCommandAndFallsBackToTrash() {
        let planner = CleanupPlanner(runner: StubRunner(binaries: ["uv"]))
        let items = planner.plan([candidate(tier: .safe, methods: [.command(spec), .trash])], running: .empty)
        XCTAssertEqual(items[0].method, .command(spec))
        XCTAssertEqual(items[0].fallback, .trash)
        XCTAssertTrue(items[0].isSelectedByDefault)
    }

    func testMissingBinaryFallsBackToTrashOrBecomesUnavailable() {
        let planner = CleanupPlanner(runner: StubRunner())
        let withTrash = planner.plan([candidate(tier: .safe, methods: [.command(spec), .trash])], running: .empty)
        XCTAssertEqual(withTrash[0].method, .trash)

        let commandOnly = planner.plan([candidate(tier: .safe, methods: [.command(spec)])], running: .empty)
        XCTAssertNil(commandOnly[0].method)
        XCTAssertNotNil(commandOnly[0].unavailableReason)
        XCTAssertFalse(commandOnly[0].isSelectedByDefault)
    }

    func testNonSafeTiersPreferTrashAndAreNotSelectedByDefault() {
        let planner = CleanupPlanner(runner: StubRunner(binaries: ["uv"]))
        let items = planner.plan([candidate(tier: .redownloadable, methods: [.command(spec), .trash])], running: .empty)
        XCTAssertEqual(items[0].method, .trash)
        XCTAssertFalse(items[0].isSelectedByDefault)
    }

    func testRunningHostIsDeselectedByDefault() {
        let planner = CleanupPlanner(runner: StubRunner())
        let running = RunningSnapshot(bundleIDs: [], processNames: ["Claude"])
        let items = planner.plan(
            [candidate(tier: .safe, methods: [.trash], host: ToolProcessMatcher(names: ["claude"]))],
            running: running
        )
        XCTAssertTrue(items[0].isHostRunning)
        XCTAssertFalse(items[0].isSelectedByDefault)
        XCTAssertNotNil(items[0].warning)
    }
}

final class TrashLedgerTests: XCTestCase {
    func testPurgeOnlyRemovesLedgerEntriesInsideTrash() throws {
        let root = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appendingPathComponent(".Trash")
        let ledger = TrashLedger(fileURL: root.appendingPathComponent("ledger.json"), trashDirectory: trash)

        let mine = trash.appendingPathComponent("mine")
        let usersOwn = trash.appendingPathComponent("users-own")
        let outside = root.appendingPathComponent("outside.txt")
        try write(10, to: mine)
        try write(10, to: usersOwn)
        try write(10, to: outside)

        ledger.record([
            TrashLedgerEntry(originalPath: "/a", trashPath: mine.path, bytes: 10, date: Date()),
            // A tampered / stale entry pointing outside the Trash must never be deleted.
            TrashLedgerEntry(originalPath: "/b", trashPath: outside.path, bytes: 10, date: Date()),
        ])

        XCTAssertEqual(ledger.totalBytes, 10)
        let result = ledger.purge(ledger.pruneAndLoad())

        XCTAssertEqual(result.freedBytes, 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mine.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: usersOwn.path), "user's own trash items are untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path), "paths outside the trash are untouched")
        XCTAssertEqual(ledger.totalBytes, 0)
    }

    func testPruneDropsEntriesNoLongerInTrash() throws {
        let root = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appendingPathComponent(".Trash")
        let ledger = TrashLedger(fileURL: root.appendingPathComponent("ledger.json"), trashDirectory: trash)
        ledger.record([TrashLedgerEntry(originalPath: "/a", trashPath: trash.appendingPathComponent("gone").path, bytes: 5, date: Date())])
        XCTAssertEqual(ledger.totalBytes, 0)
    }
}

final class CleanupExecutorTests: XCTestCase {
    private func makeExecutor(
        home: URL,
        rootURL: URL,
        runner: StubRunner,
        ledger: TrashLedger,
        trash: TrashService
    ) -> CleanupExecutor {
        CleanupExecutor(
            trash: trash, runner: runner, ledger: ledger,
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [rootURL])
        )
    }

    func testCommandFreedBytesAreMeasuredFromDisk() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".cache/uv")
        try write(4096, to: dir.appendingPathComponent("a.bin"))
        let before = DirectoryMeasurer.measure(dir).bytes

        let runner = StubRunner(binaries: ["uv"], onRun: { try? FileManager.default.removeItem(at: dir) })
        let ledger = TrashLedger(fileURL: home.appendingPathComponent("l.json"), trashDirectory: home.appendingPathComponent(".Trash"))
        let executor = makeExecutor(home: home, rootURL: dir, runner: runner, ledger: ledger, trash: TrashService(recycler: { _ in }))

        let spec = CommandSpec(command: ["uv"], binaryCandidates: [])
        let item = CleanupPlanItem(
            candidate: candidate(tier: .safe, methods: [.command(spec)], urls: [dir], bytes: before),
            method: .command(spec), fallback: nil, isHostRunning: false, unavailableReason: nil
        )
        let report = await executor.execute([item])
        XCTAssertEqual(report.results[0].outcome, .freed(before))
    }

    func testFailedCommandFallsBackToTrashAndRecordsLedger() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".cache/uv")
        try write(100, to: dir.appendingPathComponent("a.bin"))
        let expectedBytes = DirectoryMeasurer.measure(dir).bytes
        let trashDir = home.appendingPathComponent(".Trash")
        let trashed = trashDir.appendingPathComponent("uv")

        let runner = StubRunner(binaries: ["uv"], outcome: CommandOutcome(exitCode: 1, output: "boom", timedOut: false))
        let ledger = TrashLedger(fileURL: home.appendingPathComponent("l.json"), trashDirectory: trashDir)
        let trash = TrashService(destinationRecycler: { urls in
            try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: urls[0], to: trashed)
            return [urls[0]: trashed]
        })
        let executor = makeExecutor(home: home, rootURL: dir, runner: runner, ledger: ledger, trash: trash)

        let spec = CommandSpec(command: ["uv"], binaryCandidates: [])
        let item = CleanupPlanItem(
            candidate: candidate(tier: .safe, methods: [.command(spec), .trash], urls: [dir], bytes: expectedBytes),
            method: .command(spec), fallback: .trash, isHostRunning: false, unavailableReason: nil
        )
        let report = await executor.execute([item])
        XCTAssertEqual(report.results[0].outcome, .trashed(expectedBytes))
        XCTAssertEqual(ledger.totalBytes, expectedBytes)
    }

    func testRefusesPathsOutsideDeclaredRoots() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let allowed = home.appendingPathComponent(".cache/uv")
        let other = home.appendingPathComponent("Documents-ish/thing")
        try write(10, to: other.appendingPathComponent("f"))

        let ledger = TrashLedger(fileURL: home.appendingPathComponent("l.json"), trashDirectory: home.appendingPathComponent(".Trash"))
        let executor = makeExecutor(
            home: home, rootURL: allowed, runner: StubRunner(), ledger: ledger,
            trash: TrashService(recycler: { _ in XCTFail("must not recycle") })
        )
        let item = CleanupPlanItem(
            candidate: candidate(tier: .safe, methods: [.trash], urls: [other], bytes: 10),
            method: .trash, fallback: nil, isHostRunning: false, unavailableReason: nil
        )
        let report = await executor.execute([item])
        guard case .failed = report.results[0].outcome else { return XCTFail("expected failure") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }
}

final class ToolCommandRunnerTests: XCTestCase {
    func testRunsScriptAndReportsExitCodeAndTimeout() async throws {
        let dir = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-tool")
        try "#!/bin/sh\necho hello\nif [ \"$1\" = fail ]; then echo oops >&2; exit 3; fi\nif [ \"$1\" = hang ]; then sleep 10; fi\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let runner = ToolCommandRunner(home: dir, timeout: 1)
        let ok = CommandSpec(command: ["fake-tool"], binaryCandidates: [script.path])
        XCTAssertEqual(runner.resolveBinary(for: ok)?.path, script.path)
        XCTAssertNil(runner.resolveBinary(for: CommandSpec(command: ["definitely-not-installed-xyz"], binaryCandidates: [])))

        let success = await runner.run(ok, binary: script)
        XCTAssertTrue(success.succeeded)

        let failure = await runner.run(CommandSpec(command: ["fake-tool", "fail"], binaryCandidates: []), binary: script)
        XCTAssertEqual(failure.exitCode, 3)
        XCTAssertEqual(failure.shortMessage, "oops")

        let timeout = await runner.run(CommandSpec(command: ["fake-tool", "hang"], binaryCandidates: []), binary: script)
        XCTAssertTrue(timeout.timedOut)
        XCTAssertFalse(timeout.succeeded)
    }
}

@MainActor
final class PopoverViewModelCleanupTests: XCTestCase {
    private struct StubExecutor: CleanupExecuting {
        func execute(_ items: [CleanupPlanItem]) async -> CleanupReport {
            CleanupReport(results: items.map {
                CleanupItemResult(candidateID: $0.id, title: $0.candidate.title, urls: $0.candidate.urls, outcome: .freed(50))
            })
        }
    }

    private func makeViewModel(
        defaults: UserDefaults,
        root: URL,
        candidates: [CleanupCandidate]
    ) -> PopoverViewModel {
        PopoverViewModel(
            preferences: FukuroPreferences(defaults: defaults),
            ledger: TrashLedger(fileURL: root.appendingPathComponent("l.json"), trashDirectory: root.appendingPathComponent(".Trash")),
            runner: StubRunner(),
            executor: StubExecutor(),
            aiScanProvider: { _ in
                AsyncStream { continuation in
                    candidates.forEach { continuation.yield($0) }
                    continuation.finish()
                }
            },
            runningSnapshotProvider: { .empty },
            historyStore: SizeHistoryStore(fileURL: root.appendingPathComponent("history.json")),
            autoCleanupLogStore: AutoCleanupLogStore(fileURL: root.appendingPathComponent("auto-log.json")),
            unknownCacheProvider: { _ in [] },
            duplicateModelProvider: { [] }
        )
    }

    func testPurgeIsOffByDefaultAndOnlyOfferedWhenAllowed() async throws {
        let root = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "sukima-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let ledgerFile = root.appendingPathComponent("l.json")
        let trashDir = root.appendingPathComponent(".Trash")
        let trashed = trashDir.appendingPathComponent("x")
        try write(10, to: trashed)
        TrashLedger(fileURL: ledgerFile, trashDirectory: trashDir)
            .record([TrashLedgerEntry(originalPath: "/x", trashPath: trashed.path, bytes: 10, date: Date())])

        let vm = makeViewModel(defaults: defaults, root: root, candidates: [])
        vm.refreshLedger()
        XCTAssertEqual(vm.ledgerBytes, 10)
        XCTAssertFalse(vm.preferences.allowPurgingFukuroTrash)
        XCTAssertFalse(vm.canPurgeLedger)

        var purgeRequested = false
        vm.onPurgeLedgerRequested = { _ in purgeRequested = true }
        vm.requestPurgeLedger()
        XCTAssertFalse(purgeRequested)

        vm.preferences.allowPurgingFukuroTrash = true
        XCTAssertTrue(vm.canPurgeLedger)
        vm.requestPurgeLedger()
        XCTAssertTrue(purgeRequested)

        // Recorded while the confirmation is open: not part of what the user agreed to.
        let later = trashDir.appendingPathComponent("later")
        try write(10, to: later)
        TrashLedger(fileURL: ledgerFile, trashDirectory: trashDir)
            .record([TrashLedgerEntry(originalPath: "/later", trashPath: later.path, bytes: 10, date: Date())])
        await vm.confirmPurgeLedger()
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: later.path))
        XCTAssertEqual(vm.ledgerBytes, 10)
    }

    func testCleanupPlansSelectionAndRescans() async throws {
        let root = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "sukima-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let c = candidate(id: "a", tier: .safe, methods: [.trash], urls: [root.appendingPathComponent("gone")], bytes: 50)
        let vm = makeViewModel(defaults: defaults, root: root, candidates: [c])
        vm.startAIScan()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(vm.candidates.count, 1)
        XCTAssertEqual(vm.safeReclaimableBytes, 50)

        var planned: [CleanupPlanItem] = []
        vm.onCleanupRequested = { planned = $0 }
        vm.requestCleanup(vm.candidates)
        XCTAssertEqual(planned.count, 1)
        XCTAssertTrue(vm.isAIInteractionLocked, "locked while the confirmation sheet is open")

        await vm.confirmCleanup(planned)
        XCTAssertFalse(vm.isCleaning)
        XCTAssertEqual(vm.deleteFeedback?.isFailure, false)
        XCTAssertTrue(vm.deleteFeedback?.message.contains("解放") ?? false)
    }
}
