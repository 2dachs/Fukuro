import XCTest
@testable import Fukuro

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
    func testWeeklyGrowthRetentionAndSixHourOverwrite() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("history.json")
        let store = SizeHistoryStore(fileURL: fileURL)
        let now = Date()

        let oldDate = now.addingTimeInterval(-100 * 86_400)
        let fiveDaysAgo = now.addingTimeInterval(-5 * 86_400)
        let yesterday = now.addingTimeInterval(-1 * 86_400)
        let twoHoursAgo = now.addingTimeInterval(-2 * 3600)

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
            dayKey: SizeHistoryStore.dayKey(for: twoHoursAgo),
            recordedAt: twoHoursAgo,
            totalAIBytes: 6_000_000_000,
            availableDiskBytes: 45_000_000_000,
            bytesByRule: ["ollama.models": 6_000_000_000],
            toolByRule: ["ollama.models": "Ollama"]
        ), now: twoHoursAgo)

        // Recording within 6 hours overwrites the latest snapshot instead of appending.
        store.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: now),
            recordedAt: now,
            totalAIBytes: 10_000_000_000,
            availableDiskBytes: 42_000_000_000,
            totalDiskBytes: 500_000_000_000,
            safeReclaimableBytes: 2_000_000_000,
            bytesByRule: ["ollama.models": 8_000_000_000, "npm.cache": 2_000_000_000],
            toolByRule: ["ollama.models": "Ollama", "npm.cache": "npm"]
        ), now: now)

        // Old snapshot (>90 days) pruned; twoHoursAgo was overwritten by now -> 3 snapshots total.
        XCTAssertEqual(store.allSnapshots.count, 3)
        XCTAssertEqual(store.sevenDayGrowthBytes(now: now), 8_000_000_000)

        let weekly = try XCTUnwrap(store.weeklyGrowth(now: now))
        XCTAssertEqual(weekly.deltaBytes, 8_000_000_000)
        XCTAssertEqual(weekly.topTools.first?.tool, "Ollama")
        XCTAssertTrue(weekly.text.contains("Ollama"))
    }

    func testRecordingGapDoesNotFalseTriggerRapidGrowth() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SizeHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        let now = Date()
        let thirtyDaysAgo = now.addingTimeInterval(-30 * 86_400)

        store.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: thirtyDaysAgo),
            recordedAt: thirtyDaysAgo,
            totalAIBytes: 1_000_000_000,
            availableDiskBytes: 80_000_000_000,
            bytesByRule: [:],
            toolByRule: [:]
        ), now: thirtyDaysAgo)

        store.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: now),
            recordedAt: now,
            totalAIBytes: 20_000_000_000,
            availableDiskBytes: 60_000_000_000,
            bytesByRule: [:],
            toolByRule: [:]
        ), now: now)

        XCTAssertNil(store.sevenDayGrowthBytes(now: now), "30-day gap must not be treated as 7-day rapid growth")
    }

    func testLoadsLegacyArrayHistoryFormatAndPersistsAlertState() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("history.json")
        let legacyJSON = """
        [
          {
            "availableDiskBytes": 50000000000,
            "bytesByRule": {"npm.cache": 1000},
            "dayKey": "2026-12-10",
            "recordedAt": "2026-12-10T00:00:00Z",
            "toolByRule": {"npm.cache": "npm"},
            "totalAIBytes": 1000
          }
        ]
        """
        try legacyJSON.data(using: .utf8)!.write(to: fileURL)

        let store = SizeHistoryStore(fileURL: fileURL)
        XCTAssertEqual(store.allSnapshots.count, 1)
        XCTAssertEqual(store.allSnapshots[0].totalAIBytes, 1_000)

        let now = Date()
        var state = AlertMonitorState()
        state[.lowDiskSpace] = AlertKindState(isActive: true, lastNotifiedAt: now)
        store.updateAlertState(state)
        store.recordBackgroundScanDate(now)

        // Simulate app restart by reloading from disk.
        let reloaded = SizeHistoryStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.allSnapshots.count, 1)
        XCTAssertTrue(reloaded.alertState[.lowDiskSpace].isActive)
        XCTAssertNotNil(reloaded.alertState[.lowDiskSpace].lastNotifiedAt)
        XCTAssertNotNil(reloaded.lastBackgroundScanDate)
    }

    func testCapsRetentionAt200Snapshots() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SizeHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        let start = Date().addingTimeInterval(-80 * 86_400)
        for i in 0..<220 {
            let t = start.addingTimeInterval(Double(i) * 7 * 3600)
            store.record(SizeSnapshot(
                dayKey: SizeHistoryStore.dayKey(for: t),
                recordedAt: t,
                totalAIBytes: Int64(i * 1_000),
                availableDiskBytes: 50_000_000_000,
                bytesByRule: [:],
                toolByRule: [:]
            ), now: t)
        }

        XCTAssertEqual(store.allSnapshots.count, SizeHistoryStore.maxSnapshotCount)
    }

    func testSafeReclaimableBytesExcludesDevArtifactsWorktreesAndMethodlessCandidates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gb = AlertThresholds.gigabyte
        let dummyURL = dir.appendingPathComponent("item")
        let candidates = [
            CleanupCandidate(
                id: "safe-cache",
                ruleID: "npm.cache",
                toolName: "npm",
                title: "npm キャッシュ",
                detail: "",
                category: .devRuntime,
                tier: .safe,
                urls: [dummyURL],
                reclaimableBytes: 4 * gb,
                lastUsed: nil,
                methods: [.trash],
                hostProcess: nil,
                reason: .cache
            ),
            CleanupCandidate(
                id: "safe-methodless",
                ruleID: "readonly.cache",
                toolName: "ReadOnly",
                title: "整理不可キャッシュ",
                detail: "",
                category: .devRuntime,
                tier: .safe,
                urls: [dummyURL],
                reclaimableBytes: 8 * gb,
                lastUsed: nil,
                methods: [],
                hostProcess: nil,
                reason: .cache
            ),
            CleanupCandidate(
                id: "safe-artifact",
                ruleID: "dev-artifacts",
                toolName: "プロジェクト",
                title: "app / node_modules",
                detail: "",
                category: .devRuntime,
                tier: .safe,
                urls: [dummyURL],
                reclaimableBytes: 8 * gb,
                lastUsed: nil,
                methods: [.trash],
                hostProcess: nil,
                reason: .devArtifact
            ),
            CleanupCandidate(
                id: "safe-worktree",
                ruleID: "git.worktrees",
                toolName: "git",
                title: "repo / wt",
                detail: "",
                category: .devRuntime,
                tier: .safe,
                urls: [dummyURL],
                reclaimableBytes: 8 * gb,
                lastUsed: nil,
                methods: [.trash],
                hostProcess: nil,
                reason: .staleWorktree
            ),
        ]

        let store = SizeHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        store.record(candidates: candidates, availableDiskBytes: 200 * gb, totalDiskBytes: 500 * gb)
        XCTAssertEqual(store.allSnapshots.last?.safeReclaimableBytes, 4 * gb)

        let planItems = CleanupPlanner(runner: StubAutoRunner()).plan(candidates, running: .empty)
        let defaultSelectedIDs = planItems.filter(\.isSelectedByDefault).map(\.id)
        XCTAssertEqual(defaultSelectedIDs, ["safe-cache"])
    }

    @MainActor
    func testPopoverViewModelSafeReclaimableAlertUsesUnifiedEligibility() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let gb = AlertThresholds.gigabyte
        let dummyURL = dir.appendingPathComponent("item")
        let candidates = [
            CleanupCandidate(
                id: "safe-cache",
                ruleID: "npm.cache",
                toolName: "npm",
                title: "npm キャッシュ",
                detail: "",
                category: .devRuntime,
                tier: .safe,
                urls: [dummyURL],
                reclaimableBytes: 4 * gb,
                lastUsed: nil,
                methods: [.trash],
                hostProcess: nil,
                reason: .cache
            ),
            CleanupCandidate(
                id: "safe-artifact",
                ruleID: "dev-artifacts",
                toolName: "プロジェクト",
                title: "app / node_modules",
                detail: "",
                category: .devRuntime,
                tier: .safe,
                urls: [dummyURL],
                reclaimableBytes: 12 * gb,
                lastUsed: nil,
                methods: [.trash],
                hostProcess: nil,
                reason: .devArtifact
            ),
            CleanupCandidate(
                id: "safe-methodless",
                ruleID: "readonly.cache",
                toolName: "ReadOnly",
                title: "整理不可キャッシュ",
                detail: "",
                category: .devRuntime,
                tier: .safe,
                urls: [dummyURL],
                reclaimableBytes: 12 * gb,
                lastUsed: nil,
                methods: [],
                hostProcess: nil,
                reason: .cache
            ),
        ]

        let suiteName = "fukuro-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let historyStore = SizeHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        let viewModel = PopoverViewModel(
            preferences: FukuroPreferences(defaults: defaults),
            ledger: TrashLedger(
                fileURL: dir.appendingPathComponent("ledger.json"),
                trashDirectory: dir.appendingPathComponent("trash", isDirectory: true)
            ),
            runner: StubAutoRunner(),
            aiScanProvider: { _ in
                AsyncStream { continuation in
                    for c in candidates { continuation.yield(c) }
                    continuation.finish()
                }
            },
            runningSnapshotProvider: { .empty },
            historyStore: historyStore,
            autoCleanupLogStore: AutoCleanupLogStore(fileURL: dir.appendingPathComponent("auto-log.json")),
            unknownCacheProvider: { _ in [] },
            duplicateModelProvider: { [] }
        )

        viewModel.startAIScan()
        await viewModel.waitForAIScanAndDiscovery()

        XCTAssertEqual(viewModel.safeReclaimableBytes, 4 * gb)
        XCTAssertEqual(historyStore.allSnapshots.last?.safeReclaimableBytes, 4 * gb)
        XCTAssertFalse(
            viewModel.activeAlerts.contains { $0.kind == MonitorAlert.Kind.safeReclaimable },
            "dev artifacts and methodless candidates must not trigger the 10 GB safeReclaimable alert"
        )
    }
}

// MARK: - AlertEvaluator (Hysteresis, Suppression, Re-trigger) & BackgroundMonitor

final class AlertEvaluatorTests: XCTestCase {
    private let gb = AlertThresholds.gigabyte

    func testTriggerHysteresisSuppressionAndRetriggerAfterClear() {
        let evaluator = AlertEvaluator(thresholds: .default)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Trigger all three alerts.
        let triggerInput = AlertEvaluationInput(
            availableDiskBytes: 18 * gb,
            totalDiskBytes: 500 * gb,
            growthDeltaBytes: 6 * gb,
            safeReclaimableBytes: 12 * gb
        )
        let out1 = evaluator.evaluate(input: triggerInput, previousState: AlertMonitorState(), now: t0)
        XCTAssertEqual(Set(out1.activeAlerts.map(\.kind)), [.lowDiskSpace, .rapidAIGrowth, .safeReclaimable])
        XCTAssertEqual(Set(out1.alertsToNotify.map(\.kind)), [.lowDiskSpace, .rapidAIGrowth, .safeReclaimable])

        // 2. Stay in hysteresis zone 1 day later: still active, but suppressed (no re-notification).
        let hysteresisInput = AlertEvaluationInput(
            availableDiskBytes: 22 * gb, // >20GB but <=25GB
            totalDiskBytes: 500 * gb,
            growthDeltaBytes: 3 * gb,    // <5GB but >=2GB
            safeReclaimableBytes: 7 * gb // <10GB but >=5GB
        )
        let t1 = t0.addingTimeInterval(1 * 86_400)
        let out2 = evaluator.evaluate(input: hysteresisInput, previousState: out1.nextState, now: t1)
        XCTAssertEqual(Set(out2.activeAlerts.map(\.kind)), [.lowDiskSpace, .rapidAIGrowth, .safeReclaimable])
        XCTAssertTrue(out2.alertsToNotify.isEmpty, "must suppress duplicate notifications within 7 days")

        // 3. After 7 days still active -> re-notifies.
        let t8 = t0.addingTimeInterval(8 * 86_400)
        let out3 = evaluator.evaluate(input: hysteresisInput, previousState: out2.nextState, now: t8)
        XCTAssertEqual(Set(out3.alertsToNotify.map(\.kind)), [.lowDiskSpace, .rapidAIGrowth, .safeReclaimable])

        // 4. Clear all three alerts.
        let clearInput = AlertEvaluationInput(
            availableDiskBytes: 100 * gb, // >25GB and 20% > 12%
            totalDiskBytes: 500 * gb,
            growthDeltaBytes: 1 * gb,     // <2GB
            safeReclaimableBytes: 4 * gb  // <5GB
        )
        let t8h1 = t8.addingTimeInterval(3600)
        let out4 = evaluator.evaluate(input: clearInput, previousState: out3.nextState, now: t8h1)
        XCTAssertTrue(out4.activeAlerts.isEmpty)
        XCTAssertTrue(out4.alertsToNotify.isEmpty)

        // 5. Re-enter trigger condition 1 hour after clear (within 7 days) -> notifies immediately.
        let t8h2 = t8.addingTimeInterval(7200)
        let out5 = evaluator.evaluate(input: triggerInput, previousState: out4.nextState, now: t8h2)
        XCTAssertEqual(Set(out5.alertsToNotify.map(\.kind)), [.lowDiskSpace, .rapidAIGrowth, .safeReclaimable])
    }

    func testLowDiskRatioTriggerAndClear() {
        let evaluator = AlertEvaluator(thresholds: .default)
        let t0 = Date()

        // 40GB free on a 500GB drive is 8% (< 10%) -> triggers even though > 20GB.
        let out1 = evaluator.evaluate(
            input: AlertEvaluationInput(availableDiskBytes: 40 * gb, totalDiskBytes: 500 * gb, growthDeltaBytes: nil, safeReclaimableBytes: 0),
            previousState: AlertMonitorState(),
            now: t0
        )
        XCTAssertEqual(out1.activeAlerts.map(\.kind), [.lowDiskSpace])

        // 55GB free is 11% (<= 12%) -> stays active.
        let out2 = evaluator.evaluate(
            input: AlertEvaluationInput(availableDiskBytes: 55 * gb, totalDiskBytes: 500 * gb, growthDeltaBytes: nil, safeReclaimableBytes: 0),
            previousState: out1.nextState,
            now: t0.addingTimeInterval(3600)
        )
        XCTAssertEqual(out2.activeAlerts.map(\.kind), [.lowDiskSpace])

        // 65GB free is 13% (> 12% and > 25GB) -> clears.
        let out3 = evaluator.evaluate(
            input: AlertEvaluationInput(availableDiskBytes: 65 * gb, totalDiskBytes: 500 * gb, growthDeltaBytes: nil, safeReclaimableBytes: 0),
            previousState: out2.nextState,
            now: t0.addingTimeInterval(7200)
        )
        XCTAssertTrue(out3.activeAlerts.isEmpty)
    }

    @MainActor
    func testBackgroundMonitorScheduleDueLogic() {
        let now = Date()
        XCTAssertFalse(BackgroundMonitor.isDue(lastRun: nil, schedule: .off, now: now))
        XCTAssertTrue(BackgroundMonitor.isDue(lastRun: nil, schedule: .daily, now: now))
        XCTAssertFalse(BackgroundMonitor.isDue(lastRun: now.addingTimeInterval(-12 * 3600), schedule: .daily, now: now))
        XCTAssertTrue(BackgroundMonitor.isDue(lastRun: now.addingTimeInterval(-25 * 3600), schedule: .daily, now: now))
        XCTAssertFalse(BackgroundMonitor.isDue(lastRun: now.addingTimeInterval(-3 * 86_400), schedule: .weekly, now: now))
        XCTAssertTrue(BackgroundMonitor.isDue(lastRun: now.addingTimeInterval(-8 * 86_400), schedule: .weekly, now: now))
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
            logStore: logStore,
            minimumTotalBytes: 0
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

    func testAutoCleanSkipsBelowMinimumFloorAndAggregatesRepeatedLogs() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let smallCandidate = CleanupCandidate(
            id: "t3.logs|/tmp/1",
            ruleID: "t3.logs",
            toolName: "T3 Code",
            title: "T3 Code logs",
            detail: "",
            category: .aiApp,
            tier: .safe,
            urls: [dir.appendingPathComponent("1")],
            reclaimableBytes: 24_000, // 24 KB (< 100 MB)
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

        // Default 100 MB floor skips tiny caches.
        let engine = AutoCleanupEngine(
            planner: CleanupPlanner(runner: StubAutoRunner()),
            executor: executor,
            logStore: logStore
        )
        let skipped = await engine.run(candidates: [smallCandidate], enabledRuleIDs: ["t3.logs"], running: .empty)
        XCTAssertTrue(skipped.results.isEmpty)
        XCTAssertTrue(logStore.allEntries.isEmpty)

        // Repeated entries within 7 days are aggregated with count and total bytes.
        let now = Date()
        logStore.append([
            AutoCleanupLogEntry(id: "1", date: now.addingTimeInterval(-3 * 86_400), ruleID: "t3.logs", title: "T3 Code logs", freedBytes: 0, trashedBytes: 6_600_000, errorMessage: nil),
            AutoCleanupLogEntry(id: "2", date: now.addingTimeInterval(-2 * 86_400), ruleID: "t3.logs", title: "T3 Code logs", freedBytes: 0, trashedBytes: 6_600_000, errorMessage: nil),
            AutoCleanupLogEntry(id: "3", date: now.addingTimeInterval(-1 * 86_400), ruleID: "t3.logs", title: "T3 Code logs", freedBytes: 0, trashedBytes: 6_600_000, errorMessage: nil),
        ])
        let summaries = logStore.aggregatedSummaries(windowDays: 7, now: now)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[0].count, 3)
        XCTAssertEqual(summaries[0].totalBytes, 19_800_000)
        XCTAssertTrue(summaries[0].headlineText.contains("過去7日で3回"))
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
