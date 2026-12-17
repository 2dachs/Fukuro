import XCTest
@testable import Fukuro

private func makeP2TempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("sukima-p2-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

private func writeP2File(_ data: Data, to url: URL, modified: Date? = nil) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    if let modified {
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
}

private struct FakeTrashService: TrashRecycling {
    let trashDir: URL

    func recycle(_ urls: [URL]) async throws -> [URL] {
        Array(try await recycleReturningDestinations(urls).keys)
    }

    func recycleReturningDestinations(_ urls: [URL]) async throws -> [URL: URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
        var moved: [URL: URL] = [:]
        for url in urls {
            let standardized = url.standardizedFileURL
            guard fm.fileExists(atPath: standardized.path) else { continue }
            var dest = trashDir.appendingPathComponent(standardized.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                dest = trashDir.appendingPathComponent("\(UUID().uuidString)-\(standardized.lastPathComponent)")
            }
            try fm.moveItem(at: standardized, to: dest)
            moved[standardized] = dest.standardizedFileURL
        }
        return moved
    }
}

private struct EmptyRunner: ToolCommandRunning {
    var binaries: Set<String> = []
    func resolveBinary(for spec: CommandSpec) -> URL? {
        spec.command.first.flatMap { binaries.contains($0) ? URL(fileURLWithPath: "/usr/local/bin/\($0)") : nil }
    }
    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        CommandOutcome(exitCode: 0, output: "", timedOut: false)
    }
}

final class Phase2PartialCleanupTests: XCTestCase {
    func testCodexSessionsAgeFilterKeepsRecentAndTrashesOldViaBatchStaging() async throws {
        let home = try makeP2TempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let now = Date()
        let oldDate = now.addingTimeInterval(-120 * 86_400)
        let recentDate = now.addingTimeInterval(-10 * 86_400)

        let aliveProject = home.appendingPathComponent("Projects/Alive", isDirectory: true)
        try FileManager.default.createDirectory(at: aliveProject, withIntermediateDirectories: true)

        let sessionsRoot = home.appendingPathComponent(".codex/sessions", isDirectory: true)
        let old1 = sessionsRoot.appendingPathComponent("2026/01/01/old1.jsonl")
        let old2 = sessionsRoot.appendingPathComponent("2026/01/02/old2.jsonl")
        let recent = sessionsRoot.appendingPathComponent("2026/12/06/recent.jsonl")

        let line = Data("{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(aliveProject.path)\"}}\n".utf8)
        try writeP2File(line, to: old1, modified: oldDate)
        try writeP2File(line, to: old2, modified: oldDate)
        try writeP2File(line, to: recent, modified: recentDate)

        let rule = CleanupRule(
            id: "codex.sessions", tool: "Codex", title: nil, detail: "会話の記録", category: .aiApp,
            paths: ["~/.codex/sessions"], tier: .caution, granularity: .analyzer,
            methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
            process: nil, disabled: nil, verified: nil, analyzer: "codex-sessions"
        )

        let candidates = CodexSessionsAnalyzer().analyze(rule: rule, root: sessionsRoot, context: AnalyzerContext(home: home, now: now))
        let active = try XCTUnwrap(candidates.first { $0.reason == .cache })
        XCTAssertTrue(active.supportsAgeFilter)
        XCTAssertTrue(active.usesBatchTrash)
        XCTAssertEqual(active.filteredUnits(for: .days90, now: now).count, 2)

        let trashDir = home.appendingPathComponent(".Trash", isDirectory: true)
        let stagingDir = home.appendingPathComponent("Library/Application Support/Sukima/staging", isDirectory: true)
        let ledger = TrashLedger(fileURL: home.appendingPathComponent("ledger.json"), trashDirectory: trashDir)
        let guardian = AICacheSafetyGuard(home: home, allowedRoots: [sessionsRoot])
        let executor = CleanupExecutor(
            trash: FakeTrashService(trashDir: trashDir),
            runner: EmptyRunner(),
            ledger: ledger,
            guardian: guardian,
            staging: BatchTrashStaging(home: home, stagingRoot: stagingDir)
        )

        let planItem = CleanupPlanItem(
            candidate: active, method: .trash, fallback: nil, isHostRunning: false, unavailableReason: nil, ageFilter: .days90
        )
        let report = await executor.execute([planItem])

        XCTAssertGreaterThan(report.trashedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path), "recent session must remain untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionsRoot.path), "sessions root itself must remain")

        // Batch grouped in ledger with real bytes and itemCount == 2.
        let groups = ledger.groupedEntries()
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].itemCount, 2)
        XCTAssertEqual(groups[0].totalBytes, report.trashedBytes)
    }

    func testClaudeProjectsPairsJsonlWithSubagentsAndExcludesMemory() throws {
        let home = try makeP2TempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let now = Date()
        let oldDate = now.addingTimeInterval(-120 * 86_400)
        let recentDate = now.addingTimeInterval(-5 * 86_400)

        let aliveProject = home.appendingPathComponent("Projects/App", isDirectory: true)
        try FileManager.default.createDirectory(at: aliveProject, withIntermediateDirectories: true)

        let root = home.appendingPathComponent(".claude/projects", isDirectory: true)
        let projDir = root.appendingPathComponent(ClaudeProjectsAnalyzer.encode(aliveProject.path), isDirectory: true)

        let payload = Data("{\"type\":\"user\",\"cwd\":\"\(aliveProject.path)\"}\n".utf8)
        // Session 1: jsonl is old, but its subagents folder was recently updated -> unit stays recent (not split).
        try writeP2File(payload, to: projDir.appendingPathComponent("sess-1.jsonl"), modified: oldDate)
        try writeP2File(payload, to: projDir.appendingPathComponent("sess-1/subagents/sub.jsonl"), modified: recentDate)

        // Session 2: both jsonl and subagents are old -> eligible under 90-day filter.
        try writeP2File(payload, to: projDir.appendingPathComponent("sess-2.jsonl"), modified: oldDate)
        try writeP2File(payload, to: projDir.appendingPathComponent("sess-2/subagents/sub.jsonl"), modified: oldDate)

        // Memory directory is old, but must NEVER be included.
        try writeP2File(Data(repeating: 1, count: 65_536), to: projDir.appendingPathComponent("memory/MEMORY.md"), modified: oldDate)

        let rule = CleanupRule(
            id: "claude-code.projects", tool: "Claude Code", title: nil, detail: "会話ログ", category: .aiApp,
            paths: ["~/.claude/projects"], tier: .caution, granularity: .analyzer,
            methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
            process: nil, disabled: nil, verified: nil, analyzer: "claude-projects"
        )

        let candidates = ClaudeProjectsAnalyzer().analyze(rule: rule, root: root, context: AnalyzerContext(home: home, now: now))
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertTrue(candidate.supportsAgeFilter)

        let oldURLs = candidate.filteredURLs(for: .days90, now: now)
        let names = Set(oldURLs.map(\.lastPathComponent))
        XCTAssertEqual(names, ["sess-2.jsonl", "sess-2"])
        XCTAssertFalse(oldURLs.contains { $0.path.contains("/memory") })
    }

    func testModifiedFileAfterScanIsSkippedAndReported() async throws {
        let home = try makeP2TempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let now = Date()
        let oldDate = now.addingTimeInterval(-120 * 86_400)
        let aliveProject = home.appendingPathComponent("Projects/Alive", isDirectory: true)
        try FileManager.default.createDirectory(at: aliveProject, withIntermediateDirectories: true)

        let sessionsRoot = home.appendingPathComponent(".codex/sessions", isDirectory: true)
        let sessionFile = sessionsRoot.appendingPathComponent("2026/01/01/s.jsonl")
        let line = Data("{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(aliveProject.path)\"}}\n".utf8)
        try writeP2File(line, to: sessionFile, modified: oldDate)

        let rule = CleanupRule(
            id: "codex.sessions", tool: "Codex", title: nil, detail: nil, category: .aiApp,
            paths: ["~/.codex/sessions"], tier: .caution, granularity: .analyzer,
            methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
            process: nil, disabled: nil, verified: nil, analyzer: "codex-sessions"
        )

        let candidates = CodexSessionsAnalyzer().analyze(rule: rule, root: sessionsRoot, context: AnalyzerContext(home: home, now: now))
        let active = try XCTUnwrap(candidates.first { $0.reason == .cache })

        // Simulate file being updated right after the scan finished.
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: sessionFile.path)

        let trashDir = home.appendingPathComponent(".Trash", isDirectory: true)
        let ledger = TrashLedger(fileURL: home.appendingPathComponent("ledger.json"), trashDirectory: trashDir)
        let executor = CleanupExecutor(
            trash: FakeTrashService(trashDir: trashDir),
            runner: EmptyRunner(),
            ledger: ledger,
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [sessionsRoot])
        )

        let planItem = CleanupPlanItem(
            candidate: active, method: .trash, fallback: nil, isHostRunning: false, unavailableReason: nil, ageFilter: .days90
        )
        let report = await executor.execute([planItem])

        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionFile.path), "modified file must not be trashed")
        XCTAssertEqual(report.skippedModifiedCount, 1)
        XCTAssertTrue(report.summaryMessage.contains("スキャン後に更新された 1 件を除外"))
    }

    func testLedgerRecordsActualBytesPerURLInsteadOfEqualSplit() async throws {
        let home = try makeP2TempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let root = home.appendingPathComponent(".cache/custom", isDirectory: true)
        let small = root.appendingPathComponent("small.bin")
        let large = root.appendingPathComponent("large.bin")
        try writeP2File(Data(repeating: 1, count: 100), to: small)
        try writeP2File(Data(repeating: 2, count: 65_536), to: large)

        let smallActual = DirectoryMeasurer.measure(small).bytes
        let largeActual = DirectoryMeasurer.measure(large).bytes
        XCTAssertNotEqual(smallActual, largeActual)

        let candidate = CleanupCandidate(
            id: "c|1", ruleID: "c", toolName: "T", title: "x", detail: "", category: .devRuntime,
            tier: .safe, urls: [small, large], reclaimableBytes: smallActual + largeActual,
            lastUsed: nil, methods: [.trash], hostProcess: nil, usesBatchTrash: false
        )

        let trashDir = home.appendingPathComponent(".Trash", isDirectory: true)
        let ledger = TrashLedger(fileURL: home.appendingPathComponent("ledger.json"), trashDirectory: trashDir)
        let executor = CleanupExecutor(
            trash: FakeTrashService(trashDir: trashDir),
            runner: EmptyRunner(),
            ledger: ledger,
            guardian: AICacheSafetyGuard(home: home, allowedRoots: [root])
        )

        let item = CleanupPlanItem(candidate: candidate, method: .trash, fallback: nil, isHostRunning: false, unavailableReason: nil)
        _ = await executor.execute([item])

        let entries = ledger.pruneAndLoad()
        let byName = Dictionary(uniqueKeysWithValues: entries.map { (URL(fileURLWithPath: $0.originalPath).lastPathComponent, $0.bytes) })
        XCTAssertEqual(byName["small.bin"], smallActual)
        XCTAssertEqual(byName["large.bin"], largeActual)
    }

    func testOllamaModelHasNoTrashFallbackAndUnusedBlobsRequireOllamaNotRunning() throws {
        let home = try makeP2TempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let root = home.appendingPathComponent(".ollama/models", isDirectory: true)
        let manifestURL = root.appendingPathComponent("manifests/registry.ollama.ai/library/llama/latest")
        let manifest = Data("{\"config\":{\"digest\":\"sha256:aa\"},\"layers\":[{\"digest\":\"sha256:bb\",\"size\":1}]}".utf8)
        try writeP2File(manifest, to: manifestURL)
        try writeP2File(Data(repeating: 1, count: 100), to: root.appendingPathComponent("blobs/sha256-aa"))
        try writeP2File(Data(repeating: 2, count: 500), to: root.appendingPathComponent("blobs/sha256-bb"))
        try writeP2File(Data(repeating: 3, count: 900), to: root.appendingPathComponent("blobs/sha256-orphan"))

        let rule = CleanupRule(
            id: "ollama.models", tool: "Ollama", title: nil, detail: nil, category: .localModel,
            paths: ["~/.ollama/models"], tier: .redownloadable, granularity: .analyzer,
            methods: [], process: RuleProcessDefinition(names: ["ollama"], bundleIDs: nil), disabled: nil, verified: nil, analyzer: "ollama"
        )

        // When Ollama is NOT running: unused blobs appear; model has NO .trash method or fallback.
        let idleCandidates = OllamaAnalyzer().analyze(rule: rule, root: root, context: AnalyzerContext(home: home, running: .empty))
        let model = try XCTUnwrap(idleCandidates.first { $0.reason == .model })
        XCTAssertFalse(model.methods.contains(.trash), "Ollama models must never have a trash fallback")
        XCTAssertTrue(idleCandidates.contains { $0.reason == .unusedBlob })

        let plannerWithoutBinary = CleanupPlanner(runner: EmptyRunner(binaries: []))
        let plannedMissing = plannerWithoutBinary.plan([model], running: .empty)
        XCTAssertNil(plannedMissing[0].method)
        XCTAssertNil(plannedMissing[0].fallback)
        XCTAssertNotNil(plannedMissing[0].unavailableReason)

        let plannerWithBinary = CleanupPlanner(runner: EmptyRunner(binaries: ["ollama"]))
        let plannedAvailable = plannerWithBinary.plan([model], running: .empty)
        XCTAssertNotNil(plannedAvailable[0].method)
        XCTAssertNil(plannedAvailable[0].fallback, "non-safe command must not fall back to trash")

        // When Ollama IS running: unused blobs must NOT be suggested.
        let running = RunningSnapshot(bundleIDs: [], processNames: ["ollama"])
        let runningCandidates = OllamaAnalyzer().analyze(rule: rule, root: root, context: AnalyzerContext(home: home, running: running))
        XCTAssertFalse(runningCandidates.contains { $0.reason == .unusedBlob })
    }

    func testStagingCrashRecoveryRestoresOriginalFiles() throws {
        let home = try makeP2TempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let fileA = home.appendingPathComponent(".codex/sessions/2026/a.jsonl")
        try writeP2File(Data("hello".utf8), to: fileA)

        let staging = BatchTrashStaging(
            home: home,
            stagingRoot: home.appendingPathComponent("Library/Application Support/Sukima/staging", isDirectory: true)
        )
        _ = try staging.stage(items: [(fileA, 5)], title: "Codex sessions")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path))

        let pending = staging.pendingBatches()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending[0].itemCount, 1)

        let result = staging.restoreBatch(pending[0])
        XCTAssertEqual(result.restored, 1)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(staging.pendingBatches().isEmpty)
    }
}
