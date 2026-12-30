import Foundation

enum PopoverTab: String, CaseIterable, Identifiable, Sendable {
    case storage
    case aiCache

    var id: String { rawValue }
}

enum SafetyTier: Int, Comparable, Sendable {
    /// 自動で再生成される。一括整理で最初から選択される。
    case safe = 0
    /// モデル・ブラウザ等。再ダウンロードに時間がかかる。
    case redownloadable = 1
    /// 会話履歴・ワークスペース状態など。最初は未選択。
    case caution = 2

    static func < (lhs: SafetyTier, rhs: SafetyTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    fileprivate var jsonName: String {
        switch self {
        case .safe: return "safe"
        case .redownloadable: return "redownloadable"
        case .caution: return "caution"
        }
    }

    var label: String {
        switch self {
        case .safe: return "安全"
        case .redownloadable: return "再取得が必要"
        case .caution: return "履歴が消える"
        }
    }

    var warning: String? {
        switch self {
        case .safe: return nil
        case .redownloadable: return "削除すると再ダウンロードが必要になります"
        case .caution: return "会話履歴やワークスペースの状態が失われる場合があります"
        }
    }
}

extension SafetyTier: Codable {
    init(from decoder: Decoder) throws {
        let name = try decoder.singleValueContainer().decode(String.self)
        guard let tier = [SafetyTier.safe, .redownloadable, .caution].first(where: { $0.jsonName == name }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown tier \(name)"))
        }
        self = tier
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(jsonName)
    }
}

enum RuleCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case aiApp
    case localModel
    case devRuntime
    case container

    var id: String { rawValue }

    var label: String {
        switch self {
        case .aiApp: return "AIアプリ"
        case .localModel: return "モデル"
        case .devRuntime: return "開発ツール"
        case .container: return "コンテナ"
        }
    }
}

struct CommandSpec: Codable, Hashable, Sendable {
    /// `command[0]` is the binary name (or absolute path); the rest are arguments.
    let command: [String]
    let binaryCandidates: [String]

    var displayText: String {
        command.joined(separator: " ")
    }
}

enum CleanupMethod: Hashable, Sendable {
    case command(CommandSpec)
    case trash

    var isTrash: Bool {
        if case .trash = self { return true }
        return false
    }
}

struct ToolProcessMatcher: Codable, Hashable, Sendable {
    let names: [String]
    let bundleIDs: [String]

    init(names: [String] = [], bundleIDs: [String] = []) {
        self.names = names
        self.bundleIDs = bundleIDs
    }

    var isEmpty: Bool { names.isEmpty && bundleIDs.isEmpty }
}

enum CandidateReason: String, Sendable, Hashable {
    case cache
    case model
    case orphanData
    case staleRevision
    case unusedBlob
    case staleWorktree
    case devArtifact
}

enum AgeFilterBucket: Int, CaseIterable, Identifiable, Sendable, Hashable {
    case all = 0
    case days30 = 30
    case days90 = 90
    case days180 = 180

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .all: return "すべて"
        case .days30: return "30日以上前"
        case .days90: return "90日以上前"
        case .days180: return "180日以上前"
        }
    }

    func cutoffDate(now: Date = Date()) -> Date? {
        guard rawValue > 0 else { return nil }
        return now.addingTimeInterval(-Double(rawValue) * 86_400)
    }
}

/// An atomic deletion unit inside a partial-cleanup candidate (e.g. a single Codex session
/// or a Claude `<uuid>.jsonl` paired with its `<uuid>/` subagents directory).
struct CleanupUnit: Sendable, Hashable {
    let urls: [URL]
    let bytes: Int64
    let lastModified: Date?
}

struct CleanupCandidate: Identifiable, Sendable, Hashable {
    let id: String
    let ruleID: String
    let toolName: String
    let title: String
    let detail: String
    let category: RuleCategory
    let tier: SafetyTier
    let urls: [URL]
    let reclaimableBytes: Int64
    let lastUsed: Date?
    /// Methods in the order declared by the rule.
    let methods: [CleanupMethod]
    let hostProcess: ToolProcessMatcher?
    var reason: CandidateReason = .cache
    /// Use the declared command first even for non-safe tiers (e.g. `ollama rm`).
    var prefersCommand = false
    /// Non-empty when this candidate supports age-based partial cleanup.
    var units: [CleanupUnit] = []
    /// True for file-level candidates that should be grouped into a single staging batch before trashing.
    var usesBatchTrash = false
    /// Optional root under which empty subdirectories may be cleaned after partial cleanup (never the root itself).
    var parentCleanupRoot: URL? = nil
    /// True for whole-environment stores (e.g. Docker disk image) that Fukuro displays for guidance only and never cleans.
    var isGuidanceOnly = false
    /// Optional safe inspection commands shown with copy buttons for guidance-only candidates.
    var guidanceCommands: [String] = []
    /// True when cleaning removes only part of the measured size by an unknown amount
    /// (`pnpm store prune`, `simctl delete unavailable`, …).
    var isPartialReclaim = false
    /// What cleaning really does, when the tier warning alone would be misleading.
    var consequence: String? = nil

    var url: URL { urls[0] }

    var supportsAgeFilter: Bool { !units.isEmpty }

    /// Whether this candidate counts toward safe bulk cleanup, auto-clean, and safe reclaimable totals.
    /// Excludes guidance-only items, partial reclaims (size unknown), dev artifacts, stale worktrees, and candidates without a runnable cleanup method.
    var isEligibleForSafeReclaim: Bool {
        tier == .safe
            && !isGuidanceOnly
            && !isPartialReclaim
            && !methods.isEmpty
            && reason != .devArtifact
            && reason != .staleWorktree
    }

    /// Unattended cleanup must be able to tell that the tool is not in use, so items without any
    /// process information are left to manual cleanup. Only the Trash is ever used.
    var isEligibleForAutoClean: Bool {
        isEligibleForSafeReclaim && methods.contains(.trash) && hostProcess?.isEmpty == false
    }

    func filteredUnits(for bucket: AgeFilterBucket, now: Date = Date()) -> [CleanupUnit] {
        guard !units.isEmpty else { return [] }
        guard let cutoff = bucket.cutoffDate(now: now) else { return units }
        return units.filter { unit in
            guard let modified = unit.lastModified else { return false }
            return modified <= cutoff
        }
    }

    func filteredBytes(for bucket: AgeFilterBucket, now: Date = Date()) -> Int64 {
        guard supportsAgeFilter, bucket != .all else { return reclaimableBytes }
        return filteredUnits(for: bucket, now: now).reduce(0) { $0 + $1.bytes }
    }

    func filteredURLs(for bucket: AgeFilterBucket, now: Date = Date()) -> [URL] {
        guard supportsAgeFilter, bucket != .all else { return urls }
        return filteredUnits(for: bucket, now: now).flatMap(\.urls)
    }

    func daysSinceLastUsed(now: Date = Date()) -> Int? {
        guard let lastUsed else { return nil }
        return max(0, Calendar.current.dateComponents([.day], from: lastUsed, to: now).day ?? 0)
    }

    func isStale(thresholdDays: Int = 30, now: Date = Date()) -> Bool {
        (daysSinceLastUsed(now: now) ?? 0) >= thresholdDays
    }
}

struct CleanupPlanItem: Identifiable, Sendable, Hashable {
    let candidate: CleanupCandidate
    /// `nil` when no method can be run right now.
    let method: CleanupMethod?
    /// Used only when `method` is a command that fails.
    let fallback: CleanupMethod?
    let isHostRunning: Bool
    let unavailableReason: String?
    /// Selected age bucket when the candidate supports partial cleanup.
    var ageFilter: AgeFilterBucket = .all

    var id: String { candidate.id }

    func effectiveBytes(now: Date = Date()) -> Int64 {
        candidate.filteredBytes(for: ageFilter, now: now)
    }

    func effectiveURLs(now: Date = Date()) -> [URL] {
        candidate.filteredURLs(for: ageFilter, now: now)
    }

    var methodLabel: String {
        switch method {
        case .command(let spec): return spec.displayText
        case .trash: return "ゴミ箱へ移動"
        case nil: return "実行不可"
        }
    }

    var isSelectedByDefault: Bool {
        method != nil && candidate.isEligibleForSafeReclaim && !isHostRunning
    }

    /// The age range the confirmation sheet opens with.
    static let initialAgeFilter = AgeFilterBucket.days90

    /// What this item contributes to the total of a freshly opened confirmation sheet.
    var initiallySelectedBytes: Int64 {
        isSelectedByDefault ? candidate.filteredBytes(for: Self.initialAgeFilter) : 0
    }

    var warning: String? {
        if let unavailableReason { return unavailableReason }
        if isHostRunning { return "\(candidate.toolName) が実行中です。終了してから整理することをおすすめします" }
        return candidate.tier.warning
    }
}

struct CleanupItemResult: Sendable, Equatable {
    enum Outcome: Sendable, Equatable {
        case freed(Int64)
        case trashed(Int64)
        case unchanged
        case failed(String)
    }

    let candidateID: String
    let title: String
    let urls: [URL]
    let outcome: Outcome
    var skippedModifiedCount: Int = 0
    /// Set when some of the item was cleaned and some could not be.
    var failureNote: String? = nil
    /// Set when the pre-run check decided not to touch the item at all.
    var skippedReason: String? = nil

    var failureMessage: String? {
        if case .failed(let message) = outcome { return message }
        return failureNote
    }
}

struct CleanupReport: Sendable, Equatable {
    var results: [CleanupItemResult]

    var freedBytes: Int64 {
        results.reduce(0) { total, result in
            if case .freed(let bytes) = result.outcome { return total + bytes }
            return total
        }
    }

    var trashedBytes: Int64 {
        results.reduce(0) { total, result in
            if case .trashed(let bytes) = result.outcome { return total + bytes }
            return total
        }
    }

    var skippedModifiedCount: Int {
        results.reduce(0) { $0 + $1.skippedModifiedCount }
    }

    var failures: [CleanupItemResult] {
        results.filter { $0.failureMessage != nil }
    }

    var skipped: [CleanupItemResult] {
        results.filter { $0.skippedReason != nil }
    }

    var summaryMessage: String {
        var parts: [String] = []
        // Problems first so they are not cut off in the one-line status bar.
        if let first = failures.first, let message = first.failureMessage {
            parts.append("失敗 \(failures.count) 件（\(first.title): \(message)）")
        }
        if let first = skipped.first, let reason = first.skippedReason {
            parts.append("\(skipped.count) 件は整理しませんでした（\(first.title): \(reason)）")
        }
        if freedBytes > 0 {
            parts.append("\(ByteFormat.string(from: freedBytes)) を解放")
        }
        if trashedBytes > 0 {
            parts.append("\(ByteFormat.string(from: trashedBytes)) をゴミ箱へ移動（ゴミ箱を空にすると解放されます）")
        }
        if skippedModifiedCount > 0 {
            parts.append("スキャン後に更新された \(skippedModifiedCount) 件を除外")
        }
        if parts.isEmpty {
            parts.append("容量は変わりませんでした")
        }
        return parts.joined(separator: " · ")
    }
}

struct RunningSnapshot: Sendable, Equatable {
    var bundleIDs: Set<String>
    var processNames: Set<String>

    static let empty = RunningSnapshot(bundleIDs: [], processNames: [])

    func matches(_ matcher: ToolProcessMatcher?) -> Bool {
        guard let matcher, !matcher.isEmpty else { return false }
        if matcher.bundleIDs.contains(where: bundleIDs.contains) { return true }
        let lowered = Set(processNames.map { $0.lowercased() })
        return matcher.names.contains { lowered.contains($0.lowercased()) }
    }
}

enum AISortOrder: String, CaseIterable, Identifiable {
    case size
    case oldest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .size: return "サイズ順"
        case .oldest: return "古い順"
        }
    }
}
