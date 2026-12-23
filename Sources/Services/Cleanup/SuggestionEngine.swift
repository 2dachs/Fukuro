import Foundation

struct Suggestion: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let candidates: [CleanupCandidate]

    var totalBytes: Int64 { candidates.reduce(0) { $0 + $1.reclaimableBytes } }
}

enum SuggestionEngine {
    static let maxCards = 4

    /// Groups candidates into at most four cards, biggest first. A candidate lands in the first matching group.
    static func make(
        _ candidates: [CleanupCandidate],
        staleDays: Int,
        running: RunningSnapshot,
        now: Date = Date()
    ) -> [Suggestion] {
        struct Group {
            let id: String
            let title: (Int) -> String
            let detail: String
            let matches: (CleanupCandidate) -> Bool
        }

        let groups: [Group] = [
            Group(id: "orphan", title: { "孤立した作業データ \($0) 件" },
                  detail: "元のプロジェクトが削除済みです",
                  matches: { $0.reason == .orphanData }),
            Group(id: "worktree", title: { "放置された worktree \($0) 件" },
                  detail: "無視ファイル（.env など）も消えます。ブランチは残ります",
                  matches: { $0.reason == .staleWorktree }),
            Group(id: "unused-model-data", title: { "使われていないモデルデータ \($0) 件" },
                  detail: "古いリビジョンや中断したダウンロードです",
                  matches: { $0.reason == .staleRevision || $0.reason == .unusedBlob }),
            Group(id: "dev-artifacts", title: { "使われていない依存フォルダ \($0) 件" },
                  detail: "node_modules などは再インストールで戻せます",
                  matches: { $0.reason == .devArtifact }),
            Group(id: "stale-models", title: { "\(staleDays) 日以上更新のないモデル \($0) 件" },
                  detail: "必要になったら再ダウンロードできます",
                  matches: { $0.reason == .model && $0.isStale(thresholdDays: staleDays, now: now) }),
            Group(id: "safe-caches", title: { "安全なキャッシュ \($0) 件" },
                  detail: "自動で再生成されます",
                  matches: { $0.reason == .cache && $0.tier == .safe }),
        ]

        var used = Set<String>()
        var suggestions: [Suggestion] = []
        for group in groups {
            let members = candidates.filter {
                !used.contains($0.id) && !$0.isGuidanceOnly && !$0.isPartialReclaim && !$0.methods.isEmpty && !running.matches($0.hostProcess) && group.matches($0)
            }
            guard !members.isEmpty else { continue }
            used.formUnion(members.map(\.id))
            suggestions.append(Suggestion(
                id: group.id, title: group.title(members.count), detail: group.detail,
                candidates: members.sorted { $0.reclaimableBytes > $1.reclaimableBytes }
            ))
        }
        return Array(suggestions.sorted { $0.totalBytes > $1.totalBytes }.prefix(maxCards))
    }
}
