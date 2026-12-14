import XCTest
@testable import Sukima

private func makeTempDir(_ label: String = #function) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("sukima-p3-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func writeBytes(_ url: URL, count: Int, fill: UInt8 = 0x41) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: fill, count: count).write(to: url)
}

// MARK: - SizeHistoryStore

final class SizeHistoryStoreTests: XCTestCase {
    func testWeeklyAndDailyGrowthAndRetention() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SizeHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        let now = Date()
        let cal = Calendar.current

        let oldDate = cal.date(byAdding: .day, value: -100, to: now)!
        let fiveDaysAgo = cal.date(byAdding: .day, value: -5, to: now)!
        let yesterday = cal.date(byAdding: .day, value: -1, to: now)!

        store.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: oldDate),
            recordedAt: oldDate,
            totalAIBytes: 1_000,
            availableDiskBytes: 50_000_000_000,
            bytesByRule: ["ollama.models": 1_000],
            toolByRule: ["ollama.models": "Ollama"]
        ), now: oldDate)

        store.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: fiveDaysAgo),
            recordedAt: fiveDaysAgo,
            totalAIBytes: 2_000_000_000,
            availableDiskBytes: 50_000_000_000,
            bytesByRule: ["ollama.models": 2_000_000_000],
            toolByRule: ["ollama.models": "Ollama"]
        ), now: fiveDaysAgo)

        store.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: yesterday),
            recordedAt: yesterday,
            totalAIBytes: 4_000_000_000,
            availableDiskBytes: 48_000_000_000,
            bytesByRule: ["ollama.models": 4_000_000_000],
            toolByRule: ["ollama.models": "Ollama"]
        ), now: yesterday)

        store.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: now),
            recordedAt: now,
            totalAIBytes: 10_000_000_000,
            availableDiskBytes: 42_000_000_000,
            bytesByRule: ["ollama.models": 8_000_000_000, "npm.cache": 2_000_000_000],
            toolByRule: ["ollama.models": "Ollama", "npm.cache": "npm"]
        ), now: now)

        // Old snapshot (>90 days) pruned on latest record
        XCTAssertEqual(store.allSnapshots.count, 3)
        XCTAssertEqual(store.dailyGrowthBytes(), 6_000_000_000)

        let weekly = try XCTUnwrap(store.weeklyGrowth(now: now))
        XCTAssertEqual(weekly.deltaBytes, 8_000_000_000)
        XCTAssertEqual(weekly.topTools.first?.tool, "Ollama")
        XCTAssertTrue(weekly.text.contains("Ollama"))
    }
}

// MARK: - AlertEvaluator & Cooldown

final class AlertEvaluatorTests: XCTestCase {
    func testEvaluatesLowDiskAndRapidGrowth() {
        let evaluator = AlertEvaluator(lowDiskThresholdGB: 15, dailyGrowthThresholdGB: 5)

        let both = evaluator.evaluate(availableDiskBytes: 10_000_000_000, dailyAIGrowthBytes: 6_000_000_000)
        XCTAssertEqual(both.map(\.kind), [.lowDiskSpace, .rapidAIGrowth])

        let none = evaluator.evaluate(availableDiskBytes: 40_000_000_000, dailyAIGrowthBytes: 1_000_000_000)
        XCTAssertTrue(none.isEmpty)
    }

    func testCooldownSuppressesDuplicateAlertsWithinWindow() {
        let tracker = AlertCooldownTracker(cooldownSeconds: 3600)
        let alert = MonitorAlert(kind: .lowDiskSpace, title: "Low", message: "Low")
        let t0 = Date()

        XCTAssertEqual(tracker.filterNotifiable([alert], now: t0).count, 1)
        XCTAssertEqual(tracker.filterNotifiable([alert], now: t0.addingTimeInterval(600)).count, 0)
        XCTAssertEqual(tracker.filterNotifiable([alert], now: t0.addingTimeInterval(3601)).count, 1)
    }
}

// MARK: - UnknownCacheDiscoverer & User Rule Promotion

final class UnknownCacheDiscovererTests: XCTestCase {
    func testDiscoversUncoveredCachesAndPromotesToUserRules() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let covered = home.appendingPathComponent(".cache/uv", isDirectory: true)
        let unknown = home.appendingPathComponent("Library/Caches/SomeBigTool", isDirectory: true)
        let ignored = home.appendingPathComponent(".cache/IgnoredTool", isDirectory: true)
        let small = home.appendingPathComponent(".cache/TinyTool", isDirectory: true)

        try writeBytes(covered.appendingPathComponent("a.bin"), count: 16_384)
        try writeBytes(unknown.appendingPathComponent("b.bin"), count: 16_384)
        try writeBytes(ignored.appendingPathComponent("c.bin"), count: 16_384)
        try writeBytes(small.appendingPathComponent("d.bin"), count: 128)

        let uvRule = CleanupRule(
            id: "uv.cache",
            tool: "uv",
            title: nil,
            detail: nil,
            category: .devRuntime,
            paths: ["~/.cache/uv"],
            tier: .safe,
            granularity: .directory,
            methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
            process: nil,
            disabled: nil,
            verified: nil,
            analyzer: nil
        )

        let discoverer = UnknownCacheDiscoverer(
            home: home,
            rules: [uvRule],
            ignoredPaths: [ignored.standardizedFileURL.path],
            minimumBytes: 8_192
        )

        let found = discoverer.discover()
        XCTAssertEqual(found.map(\.name), ["SomeBigTool"])

        let userRulesURL = home.appendingPathComponent("Library/Application Support/Sukima/rules.json")
        let added = try RulePackLoader.appendUserRule(for: unknown, name: "SomeBigTool", home: home, userRulesURL: userRulesURL)
        XCTAssertNotNil(added)
        XCTAssertEqual(added?.tier, .caution)

        // Calling again should not duplicate the rule.
        _ = try RulePackLoader.appendUserRule(for: unknown, name: "SomeBigTool", home: home, userRulesURL: userRulesURL)
        let loadedData = try Data(contentsOf: userRulesURL)
        let pack = try RulePackLoader.decode(loadedData)
        XCTAssertEqual(pack.rules.count, 1)
    }

    func testParallelDiscoveryMatchesSequentialAndRespectsTimeBudget() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        for idx in 1...6 {
            let root = home.appendingPathComponent("Library/Caches/Tool\(idx)", isDirectory: true)
            for sub in 1...3 {
                let file = root.appendingPathComponent("sub\(sub)/data.bin")
                try writeBytes(file, count: idx * 4_096)
            }
        }

        // Symlink inside a cache should not be followed.
        let outside = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: outside) }
        try writeBytes(outside.appendingPathComponent("huge.bin"), count: 65_536)
        let linkURL = home.appendingPathComponent("Library/Caches/Tool1/external-link")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: outside)

        let sequential = UnknownCacheDiscoverer(
            home: home, rules: [], minimumBytes: 8_192, maxConcurrency: 1, timeBudget: nil
        ).discover()
        let parallel = UnknownCacheDiscoverer(
            home: home, rules: [], minimumBytes: 8_192, maxConcurrency: 4, timeBudget: 30
        ).discover()

        XCTAssertEqual(parallel.count, sequential.count)
        XCTAssertEqual(parallel.map(\.name), sequential.map(\.name))
        XCTAssertEqual(parallel.map(\.bytes), sequential.map(\.bytes))

        // Tool1 must not include the 64 KB symlink target.
        let tool1 = try XCTUnwrap(parallel.first { $0.name == "Tool1" })
        XCTAssertLessThan(tool1.bytes, 65_536)

        // Zero time budget stops immediately without returning partial entries.
        let timedOut = UnknownCacheDiscoverer(
            home: home, rules: [], minimumBytes: 1, maxConcurrency: 4, timeBudget: 0
        ).discover()
        XCTAssertTrue(timedOut.isEmpty)
    }
}

// MARK: - AutoCleanupEngine

private struct StubAutoExecutor: CleanupExecuting {
    let handler: @Sendable ([CleanupPlanItem]) -> CleanupReport
    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport {
        handler(items)
    }
}

private struct StubAutoRunner: ToolCommandRunning {
    func resolveBinary(for spec: CommandSpec) -> URL? { nil }
    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        CommandOutcome(exitCode: 0, output: "", timedOut: false)
    }
}

final class AutoCleanupEngineTests: XCTestCase {
    func testAutoCleanOnlyRunsOptedInSafeNonRunningCandidates() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let safeIdle = CleanupCandidate(
            id: "safe.idle|/tmp/1",
            ruleID: "safe.idle",
            toolName: "uv",
            title: "cache",
            detail: "",
            category: .devRuntime,
            tier: .safe,
            urls: [dir.appendingPathComponent("1")],
            reclaimableBytes: 5_000,
            lastUsed: nil,
            methods: [.trash],
            hostProcess: ToolProcessMatcher(names: ["uv"])
        )
        let safeRunning = CleanupCandidate(
            id: "safe.running|/tmp/2",
            ruleID: "safe.running",
            toolName: "Cursor",
            title: "cache",
            detail: "",
            category: .aiApp,
            tier: .safe,
            urls: [dir.appendingPathComponent("2")],
            reclaimableBytes: 5_000,
            lastUsed: nil,
            methods: [.trash],
            hostProcess: ToolProcessMatcher(bundleIDs: ["com.todesktop.cursor"])
        )
        let cautionCandidate = CleanupCandidate(
            id: "caution.rule|/tmp/3",
            ruleID: "caution.rule",
            toolName: "Codex",
            title: "sessions",
            detail: "",
            category: .aiApp,
            tier: .caution,
            urls: [dir.appendingPathComponent("3")],
            reclaimableBytes: 5_000,
            lastUsed: nil,
            methods: [.trash],
            hostProcess: nil
        )

        let logStore = AutoCleanupLogStore(fileURL: dir.appendingPathComponent("auto-log.json"))
        let executor = StubAutoExecutor { items in
            CleanupReport(results: items.map {
                CleanupItemResult(
                    candidateID: $0.candidate.id,
                    title: $0.candidate.title,
                    urls: $0.candidate.urls,
                    outcome: .trashed($0.candidate.reclaimableBytes)
                )
            })
        }

        let engine = AutoCleanupEngine(
            planner: CleanupPlanner(runner: StubAutoRunner()),
            executor: executor,
            logStore: logStore
        )

        // Even if caution.rule is erroneously in enabledRuleIDs, it must NEVER run.
        let report = await engine.run(
            candidates: [safeIdle, safeRunning, cautionCandidate],
            enabledRuleIDs: ["safe.idle", "safe.running", "caution.rule"],
            running: RunningSnapshot(bundleIDs: ["com.todesktop.cursor"], processNames: [])
        )

        XCTAssertEqual(report.results.map(\.candidateID), [safeIdle.id])
        XCTAssertEqual(logStore.allEntries.count, 1)
        XCTAssertEqual(logStore.allEntries[0].ruleID, "safe.idle")
        XCTAssertEqual(logStore.allEntries[0].trashedBytes, 5_000)
    }
}

// MARK: - DuplicateModelAnalyzer

final class DuplicateModelAnalyzerTests: XCTestCase {
    func testDetectsIdenticalFilesAndIgnoresSymlinksAndDifferentContent() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rootA = dir.appendingPathComponent("ollama", isDirectory: true)
        let rootB = dir.appendingPathComponent("lmstudio", isDirectory: true)

        let fileA = rootA.appendingPathComponent("sha256-aaa")
        let fileB = rootB.appendingPathComponent("qwen.gguf")
        let fileDifferent = rootB.appendingPathComponent("other.gguf")
        let symlinkCopy = rootB.appendingPathComponent("link.gguf")

        try writeBytes(fileA, count: 8_192, fill: 0x11)
        try writeBytes(fileB, count: 8_192, fill: 0x11)
        try writeBytes(fileDifferent, count: 8_192, fill: 0x22)
        try FileManager.default.createSymbolicLink(at: symlinkCopy, withDestinationURL: fileA)

        let analyzer = DuplicateModelAnalyzer(
            roots: [
                .init(toolName: "Ollama", url: rootA),
                .init(toolName: "LM Studio", url: rootB),
            ],
            minimumFileBytes: 4_096
        )

        let groups = analyzer.findDuplicates()
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].files.count, 2)
        XCTAssertEqual(groups[0].wastedBytes, 8_192)
    }
}

// MARK: - CodexSessionsAnalyzer

final class CodexSessionsAnalyzerTests: XCTestCase {
    func testGroupsOrphanSessionsByMissingProjectAndKeepsActiveCaution() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let existingProject = home.appendingPathComponent("Projects/AliveApp", isDirectory: true)
        try FileManager.default.createDirectory(at: existingProject, withIntermediateDirectories: true)
        let deletedProjectPath = home.appendingPathComponent("Projects/DeletedApp").path

        let sessionsRoot = home.appendingPathComponent(".codex/sessions", isDirectory: true)
        let orphan1 = sessionsRoot.appendingPathComponent("2026/12/01/s1.jsonl")
        let orphan2 = sessionsRoot.appendingPathComponent("2026/12/02/s2.jsonl")
        let active1 = sessionsRoot.appendingPathComponent("2026/12/03/s3.jsonl")

        for (url, cwd) in [(orphan1, deletedProjectPath), (orphan2, deletedProjectPath), (active1, existingProject.path)] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let line = "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(cwd)\"}}\n"
            try line.data(using: .utf8)!.write(to: url)
        }

        let rule = CleanupRule(
            id: "codex.sessions",
            tool: "Codex",
            title: nil,
            detail: "会話の記録",
            category: .aiApp,
            paths: ["~/.codex/sessions"],
            tier: .caution,
            granularity: .analyzer,
            methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
            process: nil,
            disabled: nil,
            verified: nil,
            analyzer: "codex-sessions"
        )

        let candidates = CodexSessionsAnalyzer().analyze(rule: rule, root: sessionsRoot, context: AnalyzerContext(home: home))
        let orphan = candidates.first { $0.reason == .orphanData }
        let active = candidates.first { $0.reason == .cache }

        XCTAssertNotNil(orphan)
        XCTAssertEqual(orphan?.tier, .safe)
        XCTAssertEqual(orphan?.urls.count, 2)
        XCTAssertTrue(orphan?.title.contains("DeletedApp") == true)

        XCTAssertNotNil(active)
        XCTAssertEqual(active?.tier, .caution)
        XCTAssertEqual(active?.urls.count, 1)
    }
}
