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
        case .redownloadable: return "再DL可"
        case .caution: return "履歴注意"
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

    var url: URL { urls[0] }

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

    var id: String { candidate.id }

    var methodLabel: String {
        switch method {
        case .command(let spec): return spec.displayText
        case .trash: return "ゴミ箱へ移動"
        case nil: return "実行不可"
        }
    }

    var isSelectedByDefault: Bool {
        method != nil && candidate.tier == .safe && !isHostRunning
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

    var failures: [CleanupItemResult] {
        results.filter {
            if case .failed = $0.outcome { return true }
            return false
        }
    }

    var summaryMessage: String {
        var parts: [String] = []
        if freedBytes > 0 {
            parts.append("\(ByteFormat.string(from: freedBytes)) を解放")
        }
        if trashedBytes > 0 {
            parts.append("\(ByteFormat.string(from: trashedBytes)) をゴミ箱へ移動（ゴミ箱を空にすると解放されます）")
        }
        if parts.isEmpty, failures.isEmpty {
            parts.append("容量は変わりませんでした")
        }
        if let first = failures.first {
            var text = "失敗 \(failures.count) 件"
            if case .failed(let message) = first.outcome {
                text += "（\(first.title): \(message)）"
            }
            parts.append(text)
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
