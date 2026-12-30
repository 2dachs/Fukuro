import Foundation

struct AutoCleanupLogEntry: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let date: Date
    let ruleID: String
    let title: String
    let freedBytes: Int64
    let trashedBytes: Int64
    let errorMessage: String?

    var totalAffectedBytes: Int64 {
        freedBytes + trashedBytes
    }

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

/// Display-ready aggregated log row (repeated items within the window are collapsed into one row).
struct AutoCleanupLogSummary: Identifiable, Equatable, Sendable {
    let id: String
    let ruleID: String
    let title: String
    let latestDate: Date
    let count: Int
    let windowDays: Int
    let totalBytes: Int64
    let latestSummaryText: String
    let hasError: Bool

    var headlineText: String {
        if count > 1 {
            return "\(title) · 過去\(windowDays)日で\(count)回 · 合計\(ByteFormat.string(from: totalBytes))"
        }
        return "\(title) · \(latestSummaryText)"
    }

    var dateText: String {
        latestDate.formatted(date: .numeric, time: .shortened)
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

    static func makeDefault(home: URL = AppSupportStorage.defaultHome) -> AutoCleanupLogStore {
        AutoCleanupLogStore(fileURL: AppSupportStorage.resolveFileURL(named: AppSupportStorage.autoCleanupLogFilename, home: home))
    }

    var allEntries: [AutoCleanupLogEntry] {
        lock.withLock { entries }
    }

    /// Aggregates repeated entries for the same `(ruleID, title)` within the past `windowDays` days.
    func aggregatedSummaries(windowDays: Int = 7, now: Date = Date()) -> [AutoCleanupLogSummary] {
        let list = lock.withLock { entries }
        return Self.aggregate(list, windowDays: windowDays, now: now)
    }

    static func aggregate(
        _ entries: [AutoCleanupLogEntry],
        windowDays: Int = 7,
        now: Date = Date()
    ) -> [AutoCleanupLogSummary] {
        guard !entries.isEmpty else { return [] }
        let cutoff = now.addingTimeInterval(-Double(windowDays) * 86_400)

        struct GroupKey: Hashable {
            let ruleID: String
            let title: String
            let isRecent: Bool
        }

        var order: [GroupKey] = []
        var grouped: [GroupKey: [AutoCleanupLogEntry]] = [:]

        for entry in entries.sorted(by: { $0.date > $1.date }) {
            let key = GroupKey(ruleID: entry.ruleID, title: entry.title, isRecent: entry.date >= cutoff)
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(entry)
        }

        return order.compactMap { key in
            guard let group = grouped[key], let latest = group.first else { return nil }
            let totalBytes = group.reduce(Int64(0)) { $0 + $1.totalAffectedBytes }
            let hasError = group.contains { $0.errorMessage != nil }
            return AutoCleanupLogSummary(
                id: "\(key.ruleID)|\(key.title)|\(key.isRecent ? "recent" : "older")|\(latest.id)",
                ruleID: latest.ruleID,
                title: latest.title,
                latestDate: latest.date,
                count: key.isRecent ? group.count : 1,
                windowDays: windowDays,
                totalBytes: key.isRecent ? totalBytes : latest.totalAffectedBytes,
                latestSummaryText: latest.summaryText,
                hasError: hasError
            )
        }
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
    /// Minimum total reclaimable bytes across eligible rules before auto-cleanup executes (100 MB).
    static let defaultMinimumTotalBytes: Int64 = 100_000_000

    let executor: any CleanupExecuting
    let logStore: AutoCleanupLogStore
    let minimumTotalBytes: Int64

    init(
        executor: any CleanupExecuting,
        logStore: AutoCleanupLogStore,
        minimumTotalBytes: Int64 = defaultMinimumTotalBytes
    ) {
        self.executor = executor
        self.logStore = logStore
        self.minimumTotalBytes = minimumTotalBytes
    }

    /// Filters candidates to strictly opt-in, `.safe`-tier, non-running items and moves them to the
    /// Trash only when their combined size meets `minimumTotalBytes`. Official commands delete in
    /// place, so unattended runs never use them; those stay behind the manual confirmation sheet.
    /// Items whose tool cannot be checked for running are skipped as well.
    func run(
        candidates: [CleanupCandidate],
        enabledRuleIDs: Set<String>,
        running: RunningSnapshot,
        now: Date = Date()
    ) async -> CleanupReport {
        guard !enabledRuleIDs.isEmpty else { return CleanupReport(results: []) }

        let eligible = candidates.filter {
            $0.isEligibleForAutoClean && enabledRuleIDs.contains($0.ruleID)
        }
        guard !eligible.isEmpty else { return CleanupReport(results: []) }

        let planItems = eligible
            .filter { !running.matches($0.hostProcess) }
            .map {
                CleanupPlanItem(candidate: $0, method: .trash, fallback: nil, isHostRunning: false, unavailableReason: nil)
            }
        guard !planItems.isEmpty else { return CleanupReport(results: []) }

        let totalReclaimable = planItems.reduce(Int64(0)) { $0 + $1.candidate.reclaimableBytes }
        guard totalReclaimable >= minimumTotalBytes else {
            return CleanupReport(results: [])
        }

        let report = await executor.execute(planItems)
        let ruleIDByCandidateID = Dictionary(uniqueKeysWithValues: planItems.map { ($0.candidate.id, $0.candidate.ruleID) })

        let logEntries = report.results.filter { $0.skippedReason == nil }.map { result -> AutoCleanupLogEntry in
            var freed: Int64 = 0
            var trashed: Int64 = 0
            var error: String?
            switch result.outcome {
            case .freed(let bytes): freed = bytes
            case .trashed(let bytes): trashed = bytes
            case .unchanged: break
            case .failed(let message): error = message
            }
            error = error ?? result.failureNote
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
