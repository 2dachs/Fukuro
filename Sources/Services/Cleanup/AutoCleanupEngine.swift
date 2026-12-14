import Foundation

struct AutoCleanupLogEntry: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let date: Date
    let ruleID: String
    let title: String
    let freedBytes: Int64
    let trashedBytes: Int64
    let errorMessage: String?

    var summaryText: String {
        if let errorMessage {
            return "失敗: \(errorMessage)"
        }
        if freedBytes > 0 {
            return "\(ByteFormat.string(from: freedBytes)) を解放"
        }
        if trashedBytes > 0 {
            return "\(ByteFormat.string(from: trashedBytes)) をゴミ箱へ"
        }
        return "変化なし"
    }
}

final class AutoCleanupLogStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private let maxEntries = 100
    private var entries: [AutoCleanupLogEntry]

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.entries = Self.load(from: fileURL)
    }

    static func makeDefault() -> AutoCleanupLogStore {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Sukima", isDirectory: true)
        return AutoCleanupLogStore(fileURL: dir.appendingPathComponent("auto-cleanup-log.json"))
    }

    var allEntries: [AutoCleanupLogEntry] {
        lock.withLock { entries }
    }

    func append(_ newEntries: [AutoCleanupLogEntry]) {
        guard !newEntries.isEmpty else { return }
        lock.withLock {
            entries.insert(contentsOf: newEntries, at: 0)
            if entries.count > maxEntries {
                entries = Array(entries.prefix(maxEntries))
            }
            saveLocked()
        }
    }

    func clear() {
        lock.withLock {
            entries = []
            saveLocked()
        }
    }

    private static func load(from url: URL) -> [AutoCleanupLogEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([AutoCleanupLogEntry].self, from: data)) ?? []
    }

    private func saveLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

struct AutoCleanupEngine: Sendable {
    let planner: CleanupPlanner
    let executor: any CleanupExecuting
    let logStore: AutoCleanupLogStore

    /// Filters candidates to strictly opt-in, `.safe`-tier, non-running items and executes cleanup.
    func run(
        candidates: [CleanupCandidate],
        enabledRuleIDs: Set<String>,
        running: RunningSnapshot,
        now: Date = Date()
    ) async -> CleanupReport {
        guard !enabledRuleIDs.isEmpty else { return CleanupReport(results: []) }

        let eligible = candidates.filter {
            $0.tier == .safe && enabledRuleIDs.contains($0.ruleID)
        }
        guard !eligible.isEmpty else { return CleanupReport(results: []) }

        let planItems = planner.plan(eligible, running: running).filter {
            $0.method != nil && !$0.isHostRunning
        }
        guard !planItems.isEmpty else { return CleanupReport(results: []) }

        let report = await executor.execute(planItems)
        let ruleIDByCandidateID = Dictionary(uniqueKeysWithValues: planItems.map { ($0.candidate.id, $0.candidate.ruleID) })

        let logEntries = report.results.map { result -> AutoCleanupLogEntry in
            var freed: Int64 = 0
            var trashed: Int64 = 0
            var error: String?
            switch result.outcome {
            case .freed(let bytes): freed = bytes
            case .trashed(let bytes): trashed = bytes
            case .unchanged: break
            case .failed(let message): error = message
            }
            return AutoCleanupLogEntry(
                id: UUID().uuidString,
                date: now,
                ruleID: ruleIDByCandidateID[result.candidateID] ?? "",
                title: result.title,
                freedBytes: freed,
                trashedBytes: trashed,
                errorMessage: error
            )
        }
        logStore.append(logEntries)
        return report
    }
}
