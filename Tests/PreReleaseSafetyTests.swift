import XCTest
@testable import Fukuro

// Regression tests for the pre-release review.

private func makeHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("fukuro-safety-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url.appendingPathComponent(".Trash"), withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath().standardizedFileURL
}

private func write(_ url: URL, _ text: String = String(repeating: "x", count: 4_096)) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func builtinRules() throws -> [CleanupRule] {
    let url = try XCTUnwrap(Bundle.main.url(forResource: "builtin", withExtension: "json"))
    return try RulePackLoader.decode(Data(contentsOf: url)).rules
}

private func candidate(
    _ id: String = "c", ruleID: String = "r", tier: SafetyTier = .safe, urls: [URL] = [URL(fileURLWithPath: "/tmp/x")],
    methods: [CleanupMethod] = [.trash], host: ToolProcessMatcher? = nil, reason: CandidateReason = .cache,
    bytes: Int64 = 200_000_000, units: [CleanupUnit] = [], partial: Bool = false, batch: Bool = false
) -> CleanupCandidate {
    CleanupCandidate(
        id: id, ruleID: ruleID, toolName: "Tool", title: id, detail: "", category: .devRuntime, tier: tier,
        urls: urls, reclaimableBytes: bytes, lastUsed: nil, methods: methods, hostProcess: host, reason: reason,
        units: units, usesBatchTrash: batch, isPartialReclaim: partial
    )
}

private func item(_ c: CleanupCandidate, method: CleanupMethod? = .trash, running: Bool = false) -> CleanupPlanItem {
    CleanupPlanItem(candidate: c, method: method, fallback: nil, isHostRunning: running, unavailableReason: nil)
}

/// Moves into `<home>/.Trash`, like the real service but confined to the test folder.
private func fakeTrash(_ home: URL) -> TrashService {
    TrashService(destinationRecycler: { urls in
        var moved: [URL: URL] = [:]
        for url in urls {
            let destination = home.appendingPathComponent(".Trash/\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: destination)
            moved[url] = destination
        }
        return moved
    })
}

private func ledger(_ home: URL) -> TrashLedger {
    TrashLedger(fileURL: home.appendingPathComponent("ledger.json"), trashDirectory: home.appendingPathComponent(".Trash"))
}

private struct NoBinaryRunner: ToolCommandRunning {
    func resolveBinary(for spec: CommandSpec) -> URL? { nil }
    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        CommandOutcome(exitCode: 1, output: "", timedOut: false)
    }
}

private final class Recorder: CleanupExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [CleanupPlanItem] = []
    var items: [CleanupPlanItem] { lock.withLock { recorded } }
    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport {
        lock.withLock { recorded += items }
        return CleanupReport(results: [])
    }
}

private func autoClean(_ candidates: [CleanupCandidate], enabled: Set<String>, running: RunningSnapshot, home: URL) async -> [CleanupPlanItem] {
    let recorder = Recorder()
    let engine = AutoCleanupEngine(
        executor: recorder,
        logStore: AutoCleanupLogStore(fileURL: home.appendingPathComponent("auto.json")),
        minimumTotalBytes: 0
    )
    _ = await engine.run(candidates: candidates, enabledRuleIDs: enabled, running: running)
    return recorder.items
}

// MARK: - 1. Running tools

final class RunningToolDetectionTests: XCTestCase {
    func testEveryProcessIsInspected() {
        let pids = RunningToolDetector.allPIDs()
        // PID 1 is listed last, so it is missing if only part of the list is read.
        XCTAssertTrue(pids.contains(1))
        XCTAssertTrue(RunningToolDetector.processNames().contains("launchd"))
    }

    func testFindsAProcessByTheNameItWasLaunchedAs() throws {
        for name in ["claude", "claude.exe"] {
            var pid = pid_t()
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup("fukuro-test-\(name)"), strdup("30"), nil]
            defer { argv.forEach { free($0) } }
            XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, nil, &argv, nil), 0)
            defer {
                kill(pid, SIGKILL)
                var status: Int32 = 0
                waitpid(pid, &status, 0)
            }
            XCTAssertTrue(RunningToolDetector.processNames().contains("fukuro-test-\(name)"))
        }
    }

    func testScriptsRunByNodeAreNamedAfterTheScript() {
        XCTAssertTrue(RunningToolDetector.launchNames(arguments: ["node", "--no-warnings", "/opt/bin/gemini"]).contains("gemini"))
        XCTAssertTrue(RunningToolDetector.launchNames(arguments: ["claude"]).contains("claude"))
    }

    func testBuiltinClaudeRulesMatchTheRealProcessName() throws {
        let claude = try builtinRules().filter { $0.id.hasPrefix("claude-code.") }
        XCTAssertEqual(claude.count, 3)
        for rule in claude {
            XCTAssertTrue(RunningSnapshot(bundleIDs: [], processNames: ["claude.exe"]).matches(rule.matcher), rule.id)
        }
    }

    func testRunningToolIsSkippedByAutoCleanAndUncheckedForManualCleanup() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let c = candidate(host: ToolProcessMatcher(names: ["claude.exe"]))
        let running = RunningSnapshot(bundleIDs: [], processNames: ["claude.exe"])

        let executed = await autoClean([c], enabled: ["r"], running: running, home: home)
        XCTAssertTrue(executed.isEmpty)

        let plan = CleanupPlanner(runner: NoBinaryRunner()).plan([c], running: running)
        XCTAssertTrue(CleanupConfirmSheetView.initialSelection(plan).isEmpty)
    }

    func testToolStartedAfterConfirmationIsNotCleaned() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cache = home.appendingPathComponent("cache/a")
        try write(cache)
        let c = candidate(urls: [cache], host: ToolProcessMatcher(names: ["claude"]))
        var executor = CleanupExecutor(
            trash: fakeTrash(home), runner: NoBinaryRunner(), ledger: ledger(home),
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [home.appendingPathComponent("cache")])
        )
        executor.runningProvider = { RunningSnapshot(bundleIDs: [], processNames: ["claude"]) }

        let report = await executor.execute([item(c)])
        XCTAssertNotNil(report.results.first?.skippedReason)
        XCTAssertTrue(exists(cache))
    }
}

// MARK: - 2. Trash ledger identity

final class TrashLedgerIdentityTests: XCTestCase {
    private func record(_ ledger: TrashLedger, _ url: URL) {
        ledger.record([TrashLedgerEntry(originalPath: "/x/node_modules", trashPath: url.path, bytes: 10, date: Date())])
    }

    private func purgeAll(_ ledger: TrashLedger) -> PurgeResult { ledger.purge(ledger.pruneAndLoad()) }

    func testSameNameTrashedByTheUserIsNeverPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/node_modules")
        try write(trashed.appendingPathComponent("fukuro.txt"))
        let ledger = ledger(home)
        record(ledger, trashed)
        let targets = ledger.pruneAndLoad()

        try FileManager.default.removeItem(at: trashed) // the user empties the Trash
        try write(trashed.appendingPathComponent("mine.txt")) // and later trashes their own folder

        XCTAssertEqual(ledger.purge(targets).freedBytes, 0)
        XCTAssertTrue(exists(trashed.appendingPathComponent("mine.txt")))
        XCTAssertEqual(ledger.totalBytes, 0)
    }

    func testPutBackAndTrashedAgainByTheUserIsNotPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/folder")
        let restored = home.appendingPathComponent("folder")
        try write(trashed.appendingPathComponent("a"))
        let ledger = ledger(home)
        record(ledger, trashed)
        let targets = ledger.pruneAndLoad()

        try FileManager.default.moveItem(at: trashed, to: restored)
        Thread.sleep(forTimeInterval: 1.5)
        try FileManager.default.moveItem(at: restored, to: trashed)

        XCTAssertEqual(ledger.purge(targets).freedBytes, 0)
        XCTAssertTrue(exists(trashed))
    }

    func testEntriesWithoutIdentityAreNotPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/old")
        try write(trashed)
        let legacy = "[{\"originalPath\":\"/x/old\",\"trashPath\":\"\(trashed.path)\",\"bytes\":5,\"date\":\"2026-12-01T00:00:00Z\"}]"
        try write(home.appendingPathComponent("ledger.json"), legacy)

        XCTAssertEqual(purgeAll(ledger(home)).freedBytes, 0)
        XCTAssertTrue(exists(trashed))
    }

    private func ledgerWithoutTrashedDate(_ home: URL) -> TrashLedger {
        TrashLedger(
            fileURL: home.appendingPathComponent("ledger.json"),
            trashDirectory: home.appendingPathComponent(".Trash"),
            readIdentity: { path in
                TrashItemIdentity.read(atPath: path).map {
                    TrashItemIdentity(fileNumber: $0.fileNumber, createdAt: $0.createdAt, addedToTrashAt: nil)
                }
            }
        )
    }

    func testItemRecordedWithoutTrashedDateIsNotPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/unknown-date")
        try write(trashed)
        record(ledgerWithoutTrashedDate(home), trashed)

        XCTAssertEqual(purgeAll(ledger(home)).freedBytes, 0)
        XCTAssertTrue(exists(trashed))
    }

    func testItemWhoseTrashedDateCannotBeReadNowIsNotPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/unknown-date")
        try write(trashed)
        record(ledger(home), trashed)

        XCTAssertEqual(ledgerWithoutTrashedDate(home).purge(ledger(home).pruneAndLoad()).freedBytes, 0)
        XCTAssertTrue(exists(trashed))
    }

    func testUnreadableDateKeepsTheEntryForLater() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/mine")
        try write(trashed)
        record(ledger(home), trashed)

        let blind = ledgerWithoutTrashedDate(home)
        XCTAssertEqual(blind.totalBytes, 0)
        XCTAssertEqual(blind.purge(ledger(home).pruneAndLoad()).keptCount, 1)
        XCTAssertEqual(purgeAll(ledger(home)).freedBytes, 10)
    }

    func testTrashedAgainWithinASecondIsNotPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/folder")
        let restored = home.appendingPathComponent("folder")
        try write(trashed.appendingPathComponent("a"))
        let ledger = ledger(home)
        record(ledger, trashed)
        let targets = ledger.pruneAndLoad()

        try FileManager.default.moveItem(at: trashed, to: restored)
        try FileManager.default.moveItem(at: restored, to: trashed)

        XCTAssertEqual(ledger.purge(targets).freedBytes, 0)
        XCTAssertTrue(exists(trashed))
    }

    func testFolderChangedInsideTheTrashIsNotPurged() throws {
        let changes: [(String, (URL) throws -> Void)] = [
            ("added", { try write($0.appendingPathComponent("sub/mine.txt")) }),
            ("edited", { try write($0.appendingPathComponent("sub/a"), "edited") }),
            ("removed", { try FileManager.default.removeItem(at: $0.appendingPathComponent("sub/a")) }),
        ]
        for (name, change) in changes {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(at: home) }
            let trashed = home.appendingPathComponent(".Trash/batch")
            try write(trashed.appendingPathComponent("sub/a"))
            try write(trashed.appendingPathComponent("b"))
            let ledger = ledger(home)
            record(ledger, trashed)
            let targets = ledger.pruneAndLoad()
            try change(trashed)

            let result = ledger.purge(targets)
            XCTAssertEqual(result.freedBytes, 0, name)
            XCTAssertEqual(result.keptCount, 1, name)
            XCTAssertTrue(exists(trashed.appendingPathComponent("b")), name)
        }
    }

    func testOverwriteWithPreservedDateAndSizeIsNotPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/folder")
        let file = trashed.appendingPathComponent("a")
        try write(file, "abcd")
        let ledger = ledger(home)
        record(ledger, trashed)
        let targets = ledger.pruneAndLoad()

        var before = stat()
        XCTAssertEqual(lstat(file.path, &before), 0)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("efgh".utf8))
        try handle.close()
        var times = [before.st_atimespec, before.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, file.path, &times, 0), 0)

        XCTAssertEqual(ledger.purge(targets).keptCount, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "efgh")
    }

    /// Calls `hook` with every path whose identity is read.
    private func hookedLedger(_ home: URL, hook: @escaping @Sendable (String) -> Void) -> TrashLedger {
        TrashLedger(
            fileURL: home.appendingPathComponent("ledger.json"),
            trashDirectory: home.appendingPathComponent(".Trash"),
            readIdentity: { path in
                hook(path)
                return TrashItemIdentity.read(atPath: path)
            }
        )
    }

    func testFileAddedWhileContentsAreCheckedSurvives() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/folder")
        let mine = trashed.appendingPathComponent("mine.txt")
        try write(trashed.appendingPathComponent("a"))
        record(ledger(home), trashed)
        let targets = ledger(home).pruneAndLoad()

        // The first path other than the original means the check of the contents is starting.
        let purging = hookedLedger(home) { path in
            if path != trashed.path { try? write(mine) }
        }
        XCTAssertEqual(purging.purge(targets).freedBytes, 10)
        XCTAssertTrue(exists(mine))
    }

    func testChangedItemGetsItsNameBack() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/folder")
        try write(trashed.appendingPathComponent("a"))
        let ledger = ledger(home)
        record(ledger, trashed)
        let targets = ledger.pruneAndLoad()
        try write(trashed.appendingPathComponent("mine.txt"))

        XCTAssertEqual(ledger.purge(targets).keptCount, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".Trash").path), ["folder"])
    }

    func testSlowRecordDoesNotReplaceANewerOne() throws {
        final class Once: @unchecked Sendable { var done = false }
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/folder")
        try write(trashed.appendingPathComponent("a"))

        let newer = ledger(home)
        let once = Once()
        let stale = TrashItemIdentity.read(atPath: trashed.path)
        let slow = TrashLedger(
            fileURL: home.appendingPathComponent("ledger.json"),
            trashDirectory: home.appendingPathComponent(".Trash"),
            readIdentity: { path in
                guard !once.done else { return TrashItemIdentity.read(atPath: path) }
                once.done = true
                // While the first item is being read, another takes its place and is recorded.
                try? FileManager.default.moveItem(at: trashed, to: home.appendingPathComponent("back"))
                try? write(trashed.appendingPathComponent("b"))
                newer.record([TrashLedgerEntry(originalPath: "/x", trashPath: path, bytes: 7, date: Date())])
                return stale
            }
        )
        record(slow, trashed)
        XCTAssertEqual(newer.totalBytes, 7)
    }

    func testItemSwappedWhileAnEarlierOneIsRecordedIsNotPurged() throws {
        final class Reads: @unchecked Sendable { var first = 0 }
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = home.appendingPathComponent(".Trash/first")
        let second = home.appendingPathComponent(".Trash/second")
        let restored = home.appendingPathComponent("second")
        try write(first.appendingPathComponent("a"))
        try write(second.appendingPathComponent("b"))

        let reads = Reads()
        let recording = hookedLedger(home) { path in
            guard path == first.path else { return }
            reads.first += 1
            guard reads.first == 2 else { return } // the contents of the first item were just read
            try? FileManager.default.moveItem(at: second, to: restored)
            try? FileManager.default.moveItem(at: restored, to: second)
        }
        recording.record([first, second].map {
            TrashLedgerEntry(originalPath: "/x", trashPath: $0.path, bytes: 10, date: Date())
        })

        XCTAssertEqual(purgeAll(ledger(home)).freedBytes, 10)
        XCTAssertFalse(exists(first))
        XCTAssertTrue(exists(second))
    }

    func testUnreadableLedgerIsNotOverwritten() throws {
        let home = try makeHome()
        let file = home.appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/mine")
        let other = home.appendingPathComponent(".Trash/other")
        try write(trashed)
        try write(other)
        let ledger = ledger(home)
        record(ledger, trashed)

        chmod(file.path, 0)
        record(ledger, other)
        XCTAssertEqual(ledger.totalBytes, 0)
        chmod(file.path, 0o600)
        XCTAssertEqual(ledger.pruneAndLoad().map(\.trashPath), [trashed.path])
    }

    func testUnreadableTrashKeepsTheEntryForLater() throws {
        let home = try makeHome()
        let trash = home.appendingPathComponent(".Trash")
        defer {
            chmod(trash.path, 0o700)
            try? FileManager.default.removeItem(at: home)
        }
        let trashed = trash.appendingPathComponent("mine")
        try write(trashed)
        let ledger = ledger(home)
        record(ledger, trashed)

        chmod(trash.path, 0)
        XCTAssertEqual(ledger.totalBytes, 0)
        chmod(trash.path, 0o700)
        XCTAssertEqual(ledger.totalBytes, 10)
    }

    func testAttributeAddedByMacOSAfterTrashingDoesNotBlockPurge() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".Trash/file")
        let folder = home.appendingPathComponent(".Trash/folder")
        try write(file)
        try write(folder.appendingPathComponent("a"))
        let ledger = ledger(home)
        record(ledger, file)
        record(ledger, folder)
        let targets = ledger.pruneAndLoad()

        for url in [file, folder] {
            XCTAssertEqual(setxattr(url.path, "io.github.2dachs.fukuro.test", "x", 1, 0, 0), 0)
        }

        XCTAssertEqual(ledger.purge(targets).freedBytes, 20)
        XCTAssertFalse(exists(file))
        XCTAssertFalse(exists(folder))
    }

    func testLookingInsideWithFinderDoesNotBlockPurge() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/folder")
        try write(trashed.appendingPathComponent("sub/a"))
        let ledger = ledger(home)
        record(ledger, trashed)
        let targets = ledger.pruneAndLoad()
        try write(trashed.appendingPathComponent(".DS_Store"))

        XCTAssertEqual(ledger.purge(targets).freedBytes, 10)
        XCTAssertFalse(exists(trashed))
    }

    func testFukurosOwnItemIsStillPurged() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trashed = home.appendingPathComponent(".Trash/mine")
        try write(trashed)
        let ledger = ledger(home)
        record(ledger, trashed)
        let targets = ledger.pruneAndLoad()

        XCTAssertEqual(ledger.purge(targets).freedBytes, 10)
        XCTAssertFalse(exists(trashed))
    }
}

// MARK: - 3. History is never 安全

final class HistoryTierTests: XCTestCase {
    func testRulesHoldingConversationsAreCaution() throws {
        let rules = Dictionary(uniqueKeysWithValues: try builtinRules().map { ($0.id, $0) })
        for id in ["gemini.tmp", "t3code.logs", "cursor.workspaces", "vscode.workspaces", "windsurf.workspaces"] {
            XCTAssertEqual(rules[id]?.tier, .caution, id)
        }
        XCTAssertFalse(try XCTUnwrap(rules["t3code.cache"]).paths.contains("~/.t3/userdata/logs"))
    }

    func testOrphanedConversationsAreNeitherPreselectedNorAutoCleaned() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let gone = home.appendingPathComponent("renamed-away").path
        let line = "{\"cwd\":\"\(gone)\"}\n"
        try write(home.appendingPathComponent(".claude/projects/\(ClaudeProjectsAnalyzer.encode(gone))/s.jsonl"), line)
        try write(home.appendingPathComponent(".codex/sessions/2026/01/01/s.jsonl"), line)
        try write(home.appendingPathComponent(".gemini/tmp/h/chats/session.json"))

        let rules = try builtinRules()
        var found: [CleanupCandidate] = []
        for await c in AICacheScanner(home: home, rules: rules).scan() { found.append(c) }

        XCTAssertEqual(Set(found.map(\.ruleID)), ["claude-code.projects", "codex.sessions", "gemini.tmp"])
        XCTAssertTrue(found.allSatisfy { $0.tier == .caution && !$0.isEligibleForSafeReclaim })
        let executed = await autoClean(found, enabled: Set(found.map(\.ruleID)), running: .empty, home: home)
        XCTAssertTrue(executed.isEmpty)
    }
}

// MARK: - 4. Batch staging

final class StagingFailureTests: XCTestCase {
    /// `b.jsonl` sits in a read-only folder, so moving it fails after `a.jsonl` already moved.
    private func setUp(_ home: URL) throws -> (a: URL, b: URL, root: URL) {
        let root = home.appendingPathComponent(".codex/sessions")
        let a = root.appendingPathComponent("a.jsonl")
        let b = root.appendingPathComponent("locked/b.jsonl")
        try write(a)
        try write(b)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: b.deletingLastPathComponent().path)
        return (a, b, root)
    }

    private func unlock(_ b: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: b.deletingLastPathComponent().path)
    }

    func testPartialFailureRestoresEverythingAndIsReported() async throws {
        let home = try makeHome()
        let files = try setUp(home)
        defer { unlock(files.b); try? FileManager.default.removeItem(at: home) }
        let staging = BatchTrashStaging(home: home)
        let executor = CleanupExecutor(
            trash: fakeTrash(home), runner: NoBinaryRunner(), ledger: ledger(home),
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [files.root]), staging: staging
        )

        let report = await executor.execute([item(candidate(tier: .caution, urls: [files.a, files.b], batch: true))])

        XCTAssertTrue(exists(files.a))
        XCTAssertTrue(exists(files.b))
        XCTAssertTrue(staging.pendingBatches().isEmpty)
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertTrue(report.summaryMessage.contains("元の場所に戻しました"))
    }

    func testFailingToTrashTheBatchRestoresIt() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".codex/sessions")
        let urls = [root.appendingPathComponent("a.jsonl"), root.appendingPathComponent("b.jsonl")]
        try urls.forEach { try write($0) }
        let staging = BatchTrashStaging(home: home)
        let executor = CleanupExecutor(
            trash: TrashService(destinationRecycler: { _ in throw TrashError.nothingToMove }),
            runner: NoBinaryRunner(), ledger: ledger(home),
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [root]), staging: staging
        )

        let report = await executor.execute([item(candidate(tier: .caution, urls: urls, batch: true))])

        XCTAssertTrue(urls.allSatisfy(exists))
        XCTAssertTrue(staging.pendingBatches().isEmpty)
        XCTAssertEqual(report.failures.count, 1)
    }

    func testPartlyMovedDirectItemsAreReported() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent("cache")
        let urls = [root.appendingPathComponent("a"), root.appendingPathComponent("b")]
        try urls.forEach { try write($0) }
        let onlyFirst = TrashService(destinationRecycler: { moving in [moving[0]: moving[0]] })
        let executor = CleanupExecutor(
            trash: onlyFirst, runner: NoBinaryRunner(), ledger: ledger(home),
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [root])
        )

        let report = await executor.execute([item(candidate(urls: urls))])

        XCTAssertEqual(report.failures.count, 1)
        XCTAssertTrue(report.summaryMessage.contains("1 件はゴミ箱へ移動できませんでした"))
    }
}

// MARK: - 5. Tests never touch real data

final class TestIsolationTests: XCTestCase {
    func testDefaultStorageIsOutsideTheRealHome() {
        let real = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        XCTAssertTrue(AppSupportStorage.isRunningTests)
        XCTAssertNotEqual(AppSupportStorage.defaultHome.standardizedFileURL, real)
        XCTAssertFalse(PathMatching.isSameOrDescendant(AppSupportStorage.primaryDirectory(), of: real))
        XCTAssertFalse(PathMatching.isSameOrDescendant(RulePackLoader.defaultUserRulesURL(), of: real))
        XCTAssertFalse(PathMatching.isSameOrDescendant(BatchTrashStaging().stagingRoot, of: real))
    }
}

// MARK: - 6. Re-check before cleaning

final class RevalidationTests: XCTestCase {
    private func executor(_ home: URL, rules: [CleanupRule], allowed: URL) -> CleanupExecutor {
        var executor = CleanupExecutor(
            trash: fakeTrash(home), runner: NoBinaryRunner(), ledger: ledger(home),
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [allowed])
        )
        let revalidator = CandidateRevalidator(home: home, rules: rules, projectRoots: [], staleDays: 90, running: { .empty })
        executor.rescan = { await revalidator.rescan($0) }
        return executor
    }

    private func scan(_ home: URL, _ rules: [CleanupRule]) async -> [CleanupCandidate] {
        var found: [CleanupCandidate] = []
        for await c in AICacheScanner(home: home, rules: rules).scan() { found.append(c) }
        return found
    }

    func testBlobThatGainedAModelSinceTheScanIsKept() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".ollama/models")
        let used = String(repeating: "a", count: 64), spare = String(repeating: "b", count: 64)
        func manifest(_ name: String, _ digest: String) throws {
            try write(
                root.appendingPathComponent("manifests/registry.ollama.ai/library/\(name)/latest"),
                "{\"layers\":[{\"digest\":\"sha256:\(digest)\"}]}"
            )
        }
        try write(root.appendingPathComponent("blobs/sha256-\(used)"))
        try write(root.appendingPathComponent("blobs/sha256-\(spare)"))
        try manifest("one", used)
        let rules = try builtinRules().filter { $0.id == "ollama.models" }
        let found = await scan(home, rules)
        let orphan = try XCTUnwrap(found.first { $0.reason == .unusedBlob })

        try manifest("two", spare) // a pull finishes after the list was drawn

        let report = await executor(home, rules: rules, allowed: root).execute([item(orphan)])
        XCTAssertNotNil(report.results.first?.skippedReason)
        XCTAssertTrue(exists(root.appendingPathComponent("blobs/sha256-\(spare)")))
    }

    func testOrphanWhoseProjectCameBackIsKept() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let project = home.appendingPathComponent("app")
        let log = home.appendingPathComponent(".claude/projects/\(ClaudeProjectsAnalyzer.encode(project.path))/s.jsonl")
        try write(log, "{\"cwd\":\"\(project.path)\"}\n")
        let rules = try builtinRules().filter { $0.id == "claude-code.projects" }
        let found = await scan(home, rules)
        let orphan = try XCTUnwrap(found.first)
        XCTAssertEqual(orphan.reason, .orphanData)

        try write(project.appendingPathComponent("README"))

        let report = await executor(home, rules: rules, allowed: home.appendingPathComponent(".claude/projects"))
            .execute([item(orphan)])
        XCTAssertNotNil(report.results.first?.skippedReason)
        XCTAssertTrue(exists(log))
    }

    func testUnchangedCandidateStillRunsAndNothingUnseenIsAdded() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".codex/generated_images")
        try write(root.appendingPathComponent("shown.png"))
        let rules = try builtinRules().filter { $0.id == "codex.images" }
        let found = await scan(home, rules)
        let shown = try XCTUnwrap(found.first)
        try write(root.appendingPathComponent("new.png"))

        let report = await executor(home, rules: rules, allowed: root).execute([item(shown)])

        XCTAssertNil(report.results.first?.skippedReason)
        XCTAssertFalse(exists(root.appendingPathComponent("shown.png")))
        XCTAssertTrue(exists(root.appendingPathComponent("new.png")))
    }

    func testVerdictRejectsWorktreeThatBecameDirty() {
        let spec = CommandSpec(command: ["git", "worktree", "remove", "/w"], binaryCandidates: [])
        let shown = candidate(tier: .redownloadable, methods: [.command(spec)], reason: .staleWorktree)
        let dirty = candidate(tier: .caution, methods: [], reason: .staleWorktree)
        guard case .skip = CandidateRevalidator.verdict(for: item(shown, method: .command(spec)), fresh: dirty) else {
            return XCTFail("a worktree with new changes must not be removed")
        }
    }

    @MainActor
    func testViewModelRechecksBeforeCleaning() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let suite = "fukuro-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let viewModel = PopoverViewModel(
            trashService: fakeTrash(home),
            preferences: FukuroPreferences(defaults: defaults),
            ledger: ledger(home),
            aiScanProvider: { _ in AsyncStream { $0.finish() } },
            runningSnapshotProvider: { .empty },
            historyStore: SizeHistoryStore(fileURL: home.appendingPathComponent("h.json")),
            autoCleanupLogStore: AutoCleanupLogStore(fileURL: home.appendingPathComponent("a.json")),
            unknownCacheProvider: { _ in [] },
            duplicateModelProvider: { [] }
        )
        let stale = candidate(ruleID: "no-such-rule", urls: [home.appendingPathComponent("gone")])

        await viewModel.confirmCleanup([item(stale)])

        XCTAssertTrue(viewModel.deleteFeedback?.message.contains("整理しませんでした") ?? false)
    }
}

// MARK: - 7, 8, 10. What the user is told

final class CleanupDisclosureTests: XCTestCase {
    func testOnlySafeItemsStartCheckedEvenForASingleOrGroupedRequest() {
        let planner = CleanupPlanner(runner: NoBinaryRunner())
        let safe = candidate("s", tier: .safe), history = candidate("h", tier: .caution)
        XCTAssertTrue(CleanupConfirmSheetView.initialSelection(planner.plan([history], running: .empty)).isEmpty)
        XCTAssertEqual(CleanupConfirmSheetView.initialSelection(planner.plan([safe, history], running: .empty)), ["s"])
    }

    func testDestructiveCommandsDescribeWhatTheyRemove() throws {
        let rules = Dictionary(uniqueKeysWithValues: try builtinRules().map { ($0.id, $0) })
        XCTAssertTrue(rules["homebrew.cache"]?.consequence?.contains("古いバージョン") ?? false)
        for id in ["pnpm.store", "xcode.simulators", "conda.pkgs"] {
            XCTAssertEqual(rules[id]?.partial, true, id)
        }
        XCTAssertFalse(try XCTUnwrap(rules["conda.pkgs"]).cleanupMethods().contains(.trash))
    }

    func testPartialReclaimIsNotCountedAsReclaimable() {
        let partial = candidate("p", bytes: 20_000_000_000, partial: true)
        XCTAssertFalse(partial.isEligibleForSafeReclaim)
        XCTAssertTrue(SuggestionEngine.make([partial], staleDays: 90, running: .empty).isEmpty)
    }

    func testAutoCleanOnlyEverMovesToTheTrash() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let spec = CommandSpec(command: ["npm", "cache", "clean"], binaryCandidates: [])
        let both = candidate("both", ruleID: "both", methods: [.command(spec), .trash])
        let commandOnly = candidate("cmd", ruleID: "cmd", methods: [.command(spec)])

        let executed = await autoClean([both, commandOnly], enabled: ["both", "cmd"], running: .empty, home: home)

        XCTAssertEqual(executed.map(\.id), ["both"])
        XCTAssertEqual(executed.first?.method, .trash)
        XCTAssertNil(executed.first?.fallback)
    }
}

// MARK: - 9. Claude memory

final class ClaudeMemoryGuardTests: XCTestCase {
    func testNothingThatContainsMemoryCanBeDeleted() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let projects = home.appendingPathComponent(".claude/projects")
        let project = projects.appendingPathComponent("-p")
        try write(project.appendingPathComponent("memory/MEMORY.md"))
        try write(project.appendingPathComponent("s.jsonl"))
        let guardian = AICacheSafetyGuard(home: home, allowedRoots: [projects])

        for url in [projects, project, home.appendingPathComponent(".Claude/Projects/-p"), project.appendingPathComponent("Memory")] {
            XCTAssertFalse(guardian.canDelete(url), url.path)
        }
        XCTAssertTrue(guardian.canDelete(project.appendingPathComponent("s.jsonl")))
    }

    func testUserRulesNamingAParentFolderTargetNothing() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home.appendingPathComponent(".claude/projects/-p/memory/MEMORY.md"))
        func rule(_ path: String, _ granularity: RuleGranularity) -> CleanupRule {
            CleanupRule(
                id: "user.x", tool: "X", title: nil, detail: nil, category: .aiApp, paths: [path], tier: .safe,
                granularity: granularity, methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
                process: nil, disabled: nil, verified: nil, analyzer: nil
            )
        }
        for r in [rule("~/.claude/projects", .children), rule("~/.claude/projects", .directory),
                  rule("~/.claude/projects/-p", .directory), rule("~/.claude", .directory)] {
            XCTAssertTrue(AICacheScanner(home: home, rules: [r]).resolveTargets().isEmpty, r.paths[0])
        }
        XCTAssertNil(try RulePackLoader.appendUserRule(
            for: home.appendingPathComponent(".claude/projects/-p"), name: "p", home: home,
            userRulesURL: home.appendingPathComponent("rules.json")
        ))
    }

    @MainActor
    func testClaudeFolderIsProtectedInTheStorageTab() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Protected whether or not the folder exists, i.e. with or without a trailing slash.
        for isDirectory in [true, false] {
            XCTAssertTrue(ProtectedPaths().contains(home.appendingPathComponent(".claude", isDirectory: isDirectory)))
        }
        XCTAssertTrue(AICacheSafetyGuard.holdsClaudeMemory(
            home.appendingPathComponent(".claude/projects/-p/memory/MEMORY.md"), home: home
        ))
    }
}

// MARK: - 11. Broken rules.json

final class BrokenUserRulesTests: XCTestCase {
    private let broken = "{ \"schemaVersion\": 1, \"rules\": [ {\"id\":\"mine\"}, ] }"

    func testBrokenFileIsReportedAndLeftUntouched() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let rules = home.appendingPathComponent("rules.json")
        try write(rules, broken)
        let cache = home.appendingPathComponent("Library/Caches/foo")
        try write(cache.appendingPathComponent("x"))

        XCTAssertThrowsError(try RulePackLoader.appendUserRule(for: cache, name: "foo", home: home, userRulesURL: rules))
        XCTAssertNotNil(RulePackLoader.userRulesProblem(userRulesURL: rules))
        XCTAssertEqual(try String(contentsOf: rules, encoding: .utf8), broken)
    }

    @MainActor
    func testViewModelShowsTheWarningAndHoldsAutoClean() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let suite = "fukuro-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = FukuroPreferences(defaults: defaults)
        preferences.autoCleanEnabled = true
        preferences.autoCleanRuleIDs = ["r"]
        let recorder = Recorder()
        let cached = candidate()
        let viewModel = PopoverViewModel(
            preferences: preferences,
            ledger: ledger(home),
            executor: recorder,
            aiScanProvider: { _ in AsyncStream { $0.yield(cached); $0.finish() } },
            runningSnapshotProvider: { .empty },
            historyStore: SizeHistoryStore(fileURL: home.appendingPathComponent("h.json")),
            autoCleanupLogStore: AutoCleanupLogStore(fileURL: home.appendingPathComponent("a.json")),
            unknownCacheProvider: { _ in [] },
            duplicateModelProvider: { [] },
            userRulesProblemProvider: { "broken" }
        )

        await viewModel.runBackgroundCheck()

        XCTAssertEqual(viewModel.userRulesWarning, "broken")
        XCTAssertTrue(recorder.items.isEmpty)
    }
}

// MARK: - 12. Same scope for manual and background scans

final class HistoryScopeTests: XCTestCase {
    func testProjectFoldersDoNotCountAsGrowth() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = SizeHistoryStore(fileURL: home.appendingPathComponent("h.json"))
        let now = Date()
        let npm = candidate("npm", ruleID: "npm.cache", bytes: 2_000_000_000)
        let artifacts = candidate("d", ruleID: "dev-artifacts", tier: .redownloadable, reason: .devArtifact, bytes: 12_000_000_000)

        store.record(candidates: [npm], availableDiskBytes: nil, now: now.addingTimeInterval(-7 * 86_400))
        store.record(candidates: [npm, artifacts], availableDiskBytes: nil, now: now)

        XCTAssertEqual(store.sevenDayGrowthBytes(now: now), 0)
    }
}

// MARK: - Unclassified caches once a day

final class UnknownCacheStoreTests: XCTestCase {
    func testDiscoveryRunsOnceADayAndFiltersSavedResults() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cache = home.appendingPathComponent("Library/Caches/Big")
        try write(cache.appendingPathComponent("x"))
        let found = UnknownCacheItem(url: cache, name: "Big", parentLabel: "Caches", bytes: 1, lastModified: nil)
        let store = UnknownCacheStore(fileURL: home.appendingPathComponent("unknown.json"))
        let now = Date()
        var runs = 0
        func items(_ date: Date, ignored: Set<String> = []) -> [UnknownCacheItem] {
            store.items(rules: [], home: home, ignored: ignored, now: date) { runs += 1; return [found] }
        }

        XCTAssertEqual(items(now).count, 1)
        XCTAssertEqual(items(now.addingTimeInterval(23 * 3600)).count, 1)
        XCTAssertEqual(runs, 1)
        XCTAssertTrue(items(now, ignored: [found.id]).isEmpty)
        _ = items(now.addingTimeInterval(25 * 3600))
        XCTAssertEqual(runs, 2)
        try FileManager.default.removeItem(at: cache)
        XCTAssertTrue(items(now.addingTimeInterval(26 * 3600)).isEmpty)
    }
}

// MARK: - The re-check must not block candidates that have not changed

final class RevalidationPassThroughTests: XCTestCase {
    private struct FoundRunner: ToolCommandRunning {
        func resolveBinary(for spec: CommandSpec) -> URL? { URL(fileURLWithPath: "/usr/bin/true") }
        func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
            CommandOutcome(exitCode: 0, output: "", timedOut: false)
        }
    }

    func testEveryKindOfUnchangedCandidatePasses() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let old = Date().addingTimeInterval(-200 * 86_400)
        func age(_ url: URL) throws {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        // Directory, children, per-file units, analyzer and command candidates.
        try write(home.appendingPathComponent(".cache/uv/a"))
        try write(home.appendingPathComponent("Library/Developer/Xcode/DerivedData/App-abc/x"))
        try write(home.appendingPathComponent(".codex/sessions/2026/01/01/s.jsonl"))
        try write(home.appendingPathComponent(".codex/generated_images/i.png"))
        try write(home.appendingPathComponent(".cache/huggingface/hub/models--o--r/blobs/b"))
        let ollama = home.appendingPathComponent(".ollama/models")
        let digest = String(repeating: "c", count: 64)
        try write(ollama.appendingPathComponent("blobs/sha256-\(digest)"))
        try write(
            ollama.appendingPathComponent("manifests/registry.ollama.ai/library/m/latest"),
            "{\"layers\":[{\"digest\":\"sha256:\(digest)\"}]}"
        )
        // An idle project with a rebuildable dependency folder.
        let project = home.appendingPathComponent("work/app")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try write(project.appendingPathComponent("package-lock.json"), "{}")
        try write(project.appendingPathComponent("node_modules/big"), String(repeating: "n", count: 22_000_000))
        for url in [project.appendingPathComponent("package-lock.json"), project.appendingPathComponent(".git"), project] {
            try age(url)
        }

        let rules = try builtinRules()
        let roots = [home.appendingPathComponent("work")]
        var found: [CleanupCandidate] = []
        for await c in AICacheScanner(home: home, rules: rules, projectRoots: roots).scan() { found.append(c) }
        XCTAssertEqual(Set(found.map(\.ruleID)), [
            "uv.cache", "xcode.derived", "codex.sessions", "codex.images",
            "huggingface.hub", "ollama.models", "dev-artifacts",
        ])

        let revalidator = CandidateRevalidator(home: home, rules: rules, projectRoots: roots, staleDays: 90, running: { .empty })
        for plan in CleanupPlanner(runner: FoundRunner()).plan(found, running: .empty) {
            let fresh = await revalidator.rescan(plan.candidate).first { $0.id == plan.candidate.id }
            guard case .proceed = CandidateRevalidator.verdict(for: plan, fresh: fresh) else {
                XCTFail("\(plan.candidate.ruleID) was refused although nothing changed")
                continue
            }
        }
    }
}
