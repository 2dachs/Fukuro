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
    /// Rule IDs excluded from growth tracking: guidance-only ones (e.g. Docker) and project-folder items.
    /// Stored so comparisons against older pre-upgrade snapshots can subtract those rule bytes cleanly.
    let excludedGuidanceRuleIDs: [String]?
    /// Every rule that was switched on for this scan, including those that found nothing. Tells a
    /// rule that measured zero from one that was not looked at. Nil in snapshots before 0.9.2.
    let scannedRuleIDs: [String]?

    init(
        dayKey: String,
        recordedAt: Date,
        totalAIBytes: Int64,
        availableDiskBytes: Int64?,
        totalDiskBytes: Int64? = nil,
        safeReclaimableBytes: Int64? = nil,
        bytesByRule: [String: Int64],
        toolByRule: [String: String],
        excludedGuidanceRuleIDs: [String]? = nil,
        scannedRuleIDs: [String]? = nil
    ) {
        self.dayKey = dayKey
        self.recordedAt = recordedAt
        self.totalAIBytes = totalAIBytes
        self.availableDiskBytes = availableDiskBytes
        self.totalDiskBytes = totalDiskBytes
        self.safeReclaimableBytes = safeReclaimableBytes
        self.bytesByRule = bytesByRule
        self.toolByRule = toolByRule
        self.excludedGuidanceRuleIDs = excludedGuidanceRuleIDs
        self.scannedRuleIDs = scannedRuleIDs
    }

    /// Rules this snapshot has a size for, zero included.
    var measuredRuleIDs: Set<String> {
        Set(bytesByRule.keys).union(scannedRuleIDs ?? [])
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
    /// Inclusive age range around 7 days ago accepted as a valid 7-day comparison baseline.
    static let baselineMinAgeDays = 6
    static let baselineMaxAgeDays = 8
    static let baselineTargetAgeDays = 7

    private let fileURL: URL
    private let lock = NSLock()
    private var document: HistoryDocument

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.document = Self.load(from: fileURL)
    }

    static func makeDefault(home: URL = AppSupportStorage.defaultHome) -> SizeHistoryStore {
        SizeHistoryStore(fileURL: AppSupportStorage.resolveFileURL(named: AppSupportStorage.historyFilename, home: home))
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
        scannedRuleIDs: Set<String>? = nil,
        availableDiskBytes: Int64?,
        totalDiskBytes: Int64? = nil,
        now: Date = Date()
    ) {
        var bytesByRule: [String: Int64] = [:]
        var toolByRule: [String: String] = [:]
        var excludedGuidanceRuleIDs: Set<String> = []
        var trackedTotalBytes: Int64 = 0
        var safeBytes: Int64 = 0
        for candidate in candidates {
            // Project folders are only searched by manual scans, so counting them would make
            // every manual scan look like growth compared with a background one.
            if candidate.isGuidanceOnly || candidate.ruleID == CandidateRevalidator.devArtifactsRuleID {
                excludedGuidanceRuleIDs.insert(candidate.ruleID)
                continue
            }
            bytesByRule[candidate.ruleID, default: 0] += candidate.reclaimableBytes
            toolByRule[candidate.ruleID] = candidate.toolName
            trackedTotalBytes += candidate.reclaimableBytes
            if candidate.isEligibleForSafeReclaim {
                safeBytes += candidate.reclaimableBytes
            }
        }

        let snapshot = SizeSnapshot(
            dayKey: Self.dayKey(for: now),
            recordedAt: now,
            totalAIBytes: trackedTotalBytes,
            availableDiskBytes: availableDiskBytes,
            totalDiskBytes: totalDiskBytes,
            safeReclaimableBytes: safeBytes,
            bytesByRule: bytesByRule,
            toolByRule: toolByRule,
            excludedGuidanceRuleIDs: excludedGuidanceRuleIDs.isEmpty ? nil : excludedGuidanceRuleIDs.sorted(),
            scannedRuleIDs: scannedRuleIDs?.sorted()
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

    /// Compares the latest snapshot against an existing snapshot recorded 6 to 8 days earlier
    /// (picking the one closest to 7 days ago). Returns `nil` when no snapshot exists in that
    /// window so shallow history or recording gaps never display a synthetic delta or fire
    /// a false rapid-growth alert. Only rules measured in both snapshots are compared, so adding,
    /// enabling or disabling a rule never looks like growth or shrinkage.
    func weeklyGrowth(now: Date = Date()) -> GrowthSummary? {
        let list = lock.withLock { document.snapshots }
        guard list.count >= 2, let latest = list.last else { return nil }
        guard let baseline = Self.baselineSnapshot(in: list, latest: latest) else { return nil }

        let excludedRuleIDs = Set(latest.excludedGuidanceRuleIDs ?? [])
            .union(baseline.excludedGuidanceRuleIDs ?? [])
            .union([CandidateRevalidator.devArtifactsRuleID])
        let comparableRuleIDs = latest.measuredRuleIDs
            .intersection(baseline.measuredRuleIDs)
            .subtracting(excludedRuleIDs)
        guard !comparableRuleIDs.isEmpty else { return nil }

        let delta = comparableRuleIDs.reduce(Int64(0)) {
            $0 + (latest.bytesByRule[$1] ?? 0) - (baseline.bytesByRule[$1] ?? 0)
        }
        let elapsedDays = Int((latest.recordedAt.timeIntervalSince(baseline.recordedAt) / 86_400).rounded())
        let days = max(Self.baselineMinAgeDays, min(Self.baselineMaxAgeDays, elapsedDays))

        var toolDeltas: [String: Int64] = [:]
        for ruleID in comparableRuleIDs {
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

    /// 7-day AI cache delta in bytes (`nil` when no snapshot exists 6–8 days before the latest).
    func sevenDayGrowthBytes(now: Date = Date()) -> Int64? {
        weeklyGrowth(now: now)?.deltaBytes
    }

    private static func baselineSnapshot(in sorted: [SizeSnapshot], latest: SizeSnapshot) -> SizeSnapshot? {
        let earlier = sorted.dropLast()
        guard !earlier.isEmpty else { return nil }

        let minAgeSeconds = TimeInterval(baselineMinAgeDays) * 86_400
        let maxAgeSeconds = TimeInterval(baselineMaxAgeDays) * 86_400
        let targetAgeSeconds = TimeInterval(baselineTargetAgeDays) * 86_400

        let inWindow = earlier.filter { snapshot in
            let age = latest.recordedAt.timeIntervalSince(snapshot.recordedAt)
            return age >= minAgeSeconds && age <= maxAgeSeconds
        }

        return inWindow.min { lhs, rhs in
            let lhsDistance = abs(latest.recordedAt.timeIntervalSince(lhs.recordedAt) - targetAgeSeconds)
            let rhsDistance = abs(latest.recordedAt.timeIntervalSince(rhs.recordedAt) - targetAgeSeconds)
            if lhsDistance != rhsDistance {
                return lhsDistance < rhsDistance
            }
            return lhs.recordedAt > rhs.recordedAt
        }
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
