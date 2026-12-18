import Foundation

struct SizeSnapshot: Codable, Equatable, Sendable {
    let dayKey: String
    let recordedAt: Date
    let totalAIBytes: Int64
    let availableDiskBytes: Int64?
    let totalDiskBytes: Int64?
    let safeReclaimableBytes: Int64?
    let bytesByRule: [String: Int64]
    let toolByRule: [String: String]

    init(
        dayKey: String,
        recordedAt: Date,
        totalAIBytes: Int64,
        availableDiskBytes: Int64?,
        totalDiskBytes: Int64? = nil,
        safeReclaimableBytes: Int64? = nil,
        bytesByRule: [String: Int64],
        toolByRule: [String: String]
    ) {
        self.dayKey = dayKey
        self.recordedAt = recordedAt
        self.totalAIBytes = totalAIBytes
        self.availableDiskBytes = availableDiskBytes
        self.totalDiskBytes = totalDiskBytes
        self.safeReclaimableBytes = safeReclaimableBytes
        self.bytesByRule = bytesByRule
        self.toolByRule = toolByRule
    }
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

    /// Short delta string for the AI cache tab header (e.g. "7日前から +3.1 GB").
    var diffLabel: String {
        let sign = deltaBytes >= 0 ? "+" : "-"
        let magnitude = ByteFormat.string(from: abs(deltaBytes))
        let period = daysCovered >= 6 ? "7日前から" : "\(daysCovered)日前から"
        return "\(period) \(sign)\(magnitude)"
    }

    var text: String {
        let toolNames = topTools.prefix(2).map(\.tool)
        if deltaBytes > 0, !toolNames.isEmpty {
            return "\(diffLabel)（主に \(toolNames.joined(separator: "・"))）"
        }
        return diffLabel
    }
}

private struct HistoryDocument: Codable, Equatable {
    var snapshots: [SizeSnapshot]
    var alertState: AlertMonitorState?
    var lastBackgroundScanDate: Date?
}

final class SizeHistoryStore: @unchecked Sendable {
    static let overwriteWindowSeconds: TimeInterval = 6 * 3600
    static let maxRetentionDays = 90
    static let maxSnapshotCount = 200
    /// Maximum age slack beyond 7 days before a previous snapshot is considered a recording gap.
    static let baselineMaxAgeDays = 10

    private let fileURL: URL
    private let lock = NSLock()
    private var document: HistoryDocument

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.document = Self.load(from: fileURL)
    }

    static func makeDefault() -> SizeHistoryStore {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Sukima", isDirectory: true)
        return SizeHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
    }

    var allSnapshots: [SizeSnapshot] {
        lock.withLock { document.snapshots }
    }

    var alertState: AlertMonitorState {
        lock.withLock { document.alertState ?? AlertMonitorState() }
    }

    var lastBackgroundScanDate: Date? {
        lock.withLock { document.lastBackgroundScanDate }
    }

    func updateAlertState(_ state: AlertMonitorState) {
        lock.withLock {
            document.alertState = state
            saveLocked()
        }
    }

    func recordBackgroundScanDate(_ date: Date = Date()) {
        lock.withLock {
            document.lastBackgroundScanDate = date
            saveLocked()
        }
    }

    func record(
        candidates: [CleanupCandidate],
        availableDiskBytes: Int64?,
        totalDiskBytes: Int64? = nil,
        now: Date = Date()
    ) {
        var bytesByRule: [String: Int64] = [:]
        var toolByRule: [String: String] = [:]
        var safeBytes: Int64 = 0
        for candidate in candidates {
            bytesByRule[candidate.ruleID, default: 0] += candidate.reclaimableBytes
            toolByRule[candidate.ruleID] = candidate.toolName
            if candidate.isEligibleForSafeReclaim {
                safeBytes += candidate.reclaimableBytes
            }
        }

        let snapshot = SizeSnapshot(
            dayKey: Self.dayKey(for: now),
            recordedAt: now,
            totalAIBytes: candidates.reduce(0) { $0 + $1.reclaimableBytes },
            availableDiskBytes: availableDiskBytes,
            totalDiskBytes: totalDiskBytes,
            safeReclaimableBytes: safeBytes,
            bytesByRule: bytesByRule,
            toolByRule: toolByRule
        )
        record(snapshot, now: now)
    }

    func record(_ snapshot: SizeSnapshot, now: Date = Date()) {
        lock.withLock {
            var list = document.snapshots
            if let last = list.last,
               abs(snapshot.recordedAt.timeIntervalSince(last.recordedAt)) <= Self.overwriteWindowSeconds {
                list[list.count - 1] = snapshot
            } else {
                list.append(snapshot)
            }
            list.sort { $0.recordedAt < $1.recordedAt }

            if let cutoff = Calendar.current.date(byAdding: .day, value: -Self.maxRetentionDays, to: now) {
                list.removeAll { $0.recordedAt < cutoff }
            }
            if list.count > Self.maxSnapshotCount {
                list = Array(list.suffix(Self.maxSnapshotCount))
            }
            document.snapshots = list
            saveLocked()
        }
    }

    /// Compares the latest snapshot against the snapshot from ~7 days ago (or the oldest snapshot
    /// within the past 7 days if history is shorter). Returns `nil` when there is only a single
    /// snapshot or when the previous snapshot is older than the recording-gap limit (10 days).
    func weeklyGrowth(now: Date = Date()) -> GrowthSummary? {
        let list = lock.withLock { document.snapshots }
        guard list.count >= 2, let latest = list.last else { return nil }
        guard let baseline = Self.baselineSnapshot(in: list, latest: latest) else { return nil }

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

    /// 7-day AI cache delta in bytes (nil when no valid comparison baseline exists).
    func sevenDayGrowthBytes(now: Date = Date()) -> Int64? {
        weeklyGrowth(now: now)?.deltaBytes
    }

    private static func baselineSnapshot(in sorted: [SizeSnapshot], latest: SizeSnapshot) -> SizeSnapshot? {
        let earlier = sorted.dropLast()
        guard !earlier.isEmpty else { return nil }

        let targetDate = latest.recordedAt.addingTimeInterval(-7 * 86_400)
        let maxAgeDate = latest.recordedAt.addingTimeInterval(-Double(baselineMaxAgeDays) * 86_400)

        // 1. Prefer the snapshot closest to 7 days ago within [10d ago, 7d ago].
        if let atSevenDays = earlier.last(where: { $0.recordedAt >= maxAgeDate && $0.recordedAt <= targetDate }) {
            return atSevenDays
        }

        // 2. Otherwise use the oldest snapshot within the last 7 days.
        if let oldestRecent = earlier.first(where: { $0.recordedAt > targetDate }) {
            return oldestRecent
        }

        // 3. Only stale snapshots (>10 days old) exist -> treat as recording gap, do not false-trigger.
        return nil
    }

    static func dayKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func load(from url: URL) -> HistoryDocument {
        guard let data = try? Data(contentsOf: url) else {
            return HistoryDocument(snapshots: [], alertState: nil, lastBackgroundScanDate: nil)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let doc = try? decoder.decode(HistoryDocument.self, from: data) {
            return doc
        }
        // Backward compatibility with legacy `[SizeSnapshot]` array format.
        if let legacy = try? decoder.decode([SizeSnapshot].self, from: data) {
            return HistoryDocument(snapshots: legacy, alertState: nil, lastBackgroundScanDate: nil)
        }
        return HistoryDocument(snapshots: [], alertState: nil, lastBackgroundScanDate: nil)
    }

    private func saveLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(document) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
