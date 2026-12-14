import Foundation

struct SizeSnapshot: Codable, Equatable, Sendable {
    let dayKey: String
    let recordedAt: Date
    let totalAIBytes: Int64
    let availableDiskBytes: Int64?
    let bytesByRule: [String: Int64]
    let toolByRule: [String: String]
}

struct GrowthSummary: Equatable, Sendable {
    let deltaBytes: Int64
    let daysCovered: Int
    let topTools: [(tool: String, deltaBytes: Int64)]

    static func == (lhs: GrowthSummary, rhs: GrowthSummary) -> Bool {
        lhs.deltaBytes == rhs.deltaBytes
            && lhs.daysCovered == rhs.daysCovered
            && lhs.topTools.map(\.tool) == rhs.topTools.map(\.tool)
            && lhs.topTools.map(\.deltaBytes) == rhs.topTools.map(\.deltaBytes)
    }

    var text: String {
        let sign = deltaBytes >= 0 ? "+" : "-"
        let magnitude = ByteFormat.string(from: abs(deltaBytes))
        let period = daysCovered >= 6 ? "今週" : "直近 \(daysCovered) 日"
        let toolNames = topTools.prefix(2).map(\.tool)
        if deltaBytes > 0, !toolNames.isEmpty {
            return "\(period) \(sign)\(magnitude)（主に \(toolNames.joined(separator: "・"))）"
        }
        return "\(period) \(sign)\(magnitude)"
    }
}

final class SizeHistoryStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private let maxRetentionDays = 90
    private var snapshots: [SizeSnapshot]

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.snapshots = Self.load(from: fileURL)
    }

    static func makeDefault() -> SizeHistoryStore {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Sukima", isDirectory: true)
        return SizeHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
    }

    var allSnapshots: [SizeSnapshot] {
        lock.withLock { snapshots }
    }

    func record(
        candidates: [CleanupCandidate],
        availableDiskBytes: Int64?,
        now: Date = Date()
    ) {
        var bytesByRule: [String: Int64] = [:]
        var toolByRule: [String: String] = [:]
        for candidate in candidates {
            bytesByRule[candidate.ruleID, default: 0] += candidate.reclaimableBytes
            toolByRule[candidate.ruleID] = candidate.toolName
        }

        let snapshot = SizeSnapshot(
            dayKey: Self.dayKey(for: now),
            recordedAt: now,
            totalAIBytes: candidates.reduce(0) { $0 + $1.reclaimableBytes },
            availableDiskBytes: availableDiskBytes,
            bytesByRule: bytesByRule,
            toolByRule: toolByRule
        )
        record(snapshot, now: now)
    }

    func record(_ snapshot: SizeSnapshot, now: Date = Date()) {
        lock.withLock {
            snapshots.removeAll { $0.dayKey == snapshot.dayKey }
            snapshots.append(snapshot)
            snapshots.sort { $0.dayKey < $1.dayKey }

            if let cutoff = Calendar.current.date(byAdding: .day, value: -maxRetentionDays, to: now) {
                let cutoffKey = Self.dayKey(for: cutoff)
                snapshots.removeAll { $0.dayKey < cutoffKey }
            }
            saveLocked()
        }
    }

    /// Growth over up to the past 7 days compared against the earliest snapshot in that window.
    func weeklyGrowth(now: Date = Date()) -> GrowthSummary? {
        let list = lock.withLock { snapshots }
        guard let latest = list.last else { return nil }
        guard let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: now) else { return nil }
        let weekAgoKey = Self.dayKey(for: weekAgo)

        guard let baseline = list.first(where: { $0.dayKey >= weekAgoKey && $0.dayKey < latest.dayKey }) else {
            return nil
        }

        let delta = latest.totalAIBytes - baseline.totalAIBytes
        let days = max(1, Calendar.current.dateComponents([.day], from: baseline.recordedAt, to: latest.recordedAt).day ?? 1)

        var toolDeltas: [String: Int64] = [:]
        let allRuleIDs = Set(latest.bytesByRule.keys).union(baseline.bytesByRule.keys)
        for ruleID in allRuleIDs {
            let diff = (latest.bytesByRule[ruleID] ?? 0) - (baseline.bytesByRule[ruleID] ?? 0)
            guard diff > 0 else { continue }
            let tool = latest.toolByRule[ruleID] ?? baseline.toolByRule[ruleID] ?? ruleID
            toolDeltas[tool, default: 0] += diff
        }

        let topTools = toolDeltas
            .map { (tool: $0.key, deltaBytes: $0.value) }
            .sorted { $0.deltaBytes > $1.deltaBytes }

        return GrowthSummary(deltaBytes: delta, daysCovered: days, topTools: topTools)
    }

    /// Positive AI cache growth between the latest snapshot and the immediately preceding day.
    func dailyGrowthBytes() -> Int64 {
        let list = lock.withLock { snapshots }
        guard list.count >= 2 else { return 0 }
        let latest = list[list.count - 1]
        let previous = list[list.count - 2]
        return max(0, latest.totalAIBytes - previous.totalAIBytes)
    }

    static func dayKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func load(from url: URL) -> [SizeSnapshot] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([SizeSnapshot].self, from: data)) ?? []
    }

    private func saveLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshots) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
