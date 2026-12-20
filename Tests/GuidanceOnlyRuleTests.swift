import XCTest
@testable import Fukuro

private struct StubGuidanceRunner: ToolCommandRunning {
    func resolveBinary(for spec: CommandSpec) -> URL? {
        URL(fileURLWithPath: "/usr/bin/true")
    }

    func run(_ spec: CommandSpec, binary: URL) async -> CommandOutcome {
        CommandOutcome(exitCode: 0, output: "", timedOut: false)
    }
}

private struct StubGuidanceExecutor: CleanupExecuting {
    let onExecute: @Sendable ([CleanupPlanItem]) -> Void
    func execute(_ items: [CleanupPlanItem]) async -> CleanupReport {
        onExecute(items)
        return CleanupReport(results: [])
    }
}

final class GuidanceOnlyRuleTests: XCTestCase {
    func testBuiltinDockerRuleIsGuidanceOnlyWithSafeCheckInstructions() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("fukuro-guidance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let rules = RulePackLoader.loadDefault(home: home, bundle: Bundle(for: Self.self))
        let docker = try XCTUnwrap(rules.first { $0.id == "docker.data" })

        XCTAssertEqual(docker.guidanceOnly, true)
        XCTAssertTrue(docker.cleanupMethods().isEmpty, "guidance-only rule must expose no cleanup methods")

        let detail = try XCTUnwrap(docker.detail)
        XCTAssertTrue(detail.contains("環境全体"))
        XCTAssertTrue(detail.contains("docker system df"))
        XCTAssertTrue(detail.contains("docker volume ls"))
        XCTAssertEqual(docker.guidanceCommands, ["docker system df", "docker volume ls"])
    }

    func testGuidanceOnlyRuleStillMeasuresSizeButIsExcludedFromCleanupAutoCleanAndDefaultSelection() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("fukuro-guidance-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let dockerDir = home.appendingPathComponent("Library/Containers/com.docker.docker", isDirectory: true)
        try FileManager.default.createDirectory(at: dockerDir, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 16_384).write(to: dockerDir.appendingPathComponent("Docker.raw"))

        // Even if a rule mistakenly declares tier: .safe and methods: [.trash], guidanceOnly must override it.
        let rule = CleanupRule(
            id: "docker.data",
            tool: "Docker",
            title: "Docker ディスクイメージ",
            detail: "環境全体が消えます。docker system df / docker volume ls で確認してください",
            category: .container,
            paths: ["~/Library/Containers/com.docker.docker"],
            tier: .safe,
            granularity: .directory,
            methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
            process: nil,
            disabled: nil,
            verified: "2026-12",
            analyzer: nil,
            guidanceOnly: true
        )

        XCTAssertTrue(rule.cleanupMethods().isEmpty)

        let target = AICacheScanner.Target(rule: rule, url: dockerDir)
        let candidate = try XCTUnwrap(AICacheScanner.makeCandidate(target, home: home))

        XCTAssertTrue(candidate.isGuidanceOnly)
        XCTAssertGreaterThan(candidate.reclaimableBytes, 0, "size aggregation must remain intact")
        XCTAssertTrue(candidate.methods.isEmpty)
        XCTAssertFalse(candidate.isEligibleForSafeReclaim)

        let planned = CleanupPlanner(runner: StubGuidanceRunner()).plan([candidate], running: .empty)
        XCTAssertEqual(planned.count, 1)
        XCTAssertNil(planned[0].method)
        XCTAssertNil(planned[0].fallback)
        XCTAssertFalse(planned[0].isSelectedByDefault)
        XCTAssertNotNil(planned[0].unavailableReason)

        let suggestions = SuggestionEngine.make([candidate], staleDays: 30, running: .empty)
        XCTAssertTrue(suggestions.isEmpty)

        let logStore = AutoCleanupLogStore(fileURL: home.appendingPathComponent("auto-log.json"))
        let executedBox = LockedFlag()
        let engine = AutoCleanupEngine(
            planner: CleanupPlanner(runner: StubGuidanceRunner()),
            executor: StubGuidanceExecutor { _ in executedBox.setTrue() },
            logStore: logStore,
            minimumTotalBytes: 1
        )
        let report = await engine.run(candidates: [candidate], enabledRuleIDs: ["docker.data"], running: .empty)
        XCTAssertTrue(report.results.isEmpty)
        XCTAssertFalse(executedBox.value, "guidance-only rule must never be executed by auto-clean")
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func setTrue() {
        lock.withLock { flag = true }
    }

    var value: Bool {
        lock.withLock { flag }
    }
}
