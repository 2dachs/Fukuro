import Foundation

struct CleanupPlanner: Sendable {
    let runner: any ToolCommandRunning

    /// Picks the method to use for each candidate.
    /// 🟢 follows the rule's order (official command first); 🟡🟠 prefer the Trash.
    func plan(_ candidates: [CleanupCandidate], running: RunningSnapshot) -> [CleanupPlanItem] {
        candidates.map { candidate in
            let isRunning = running.matches(candidate.hostProcess)
            if candidate.isGuidanceOnly {
                let reason = candidate.detail.isEmpty
                    ? "環境全体が消えるおそれがあるため Fukuro からは整理できません"
                    : candidate.detail
                return CleanupPlanItem(
                    candidate: candidate,
                    method: nil,
                    fallback: nil,
                    isHostRunning: isRunning,
                    unavailableReason: reason
                )
            }
            let ordered = orderedMethods(for: candidate)

            var chosen: CleanupMethod?
            var skippedBinary: String?
            for method in ordered {
                switch method {
                case .trash:
                    chosen = .trash
                case .command(let spec):
                    if runner.resolveBinary(for: spec) != nil {
                        chosen = method
                    } else {
                        skippedBinary = spec.command.first
                    }
                }
                if chosen != nil { break }
            }

            var fallback: CleanupMethod?
            if case .command = chosen, candidate.tier == .safe,
               candidate.methods.contains(.trash) {
                fallback = .trash
            }

            var reason: String?
            if chosen == nil {
                reason = skippedBinary.map { "\($0) が見つからないため実行できません" }
                    ?? "このキャッシュを安全に整理する方法がありません"
            }

            return CleanupPlanItem(
                candidate: candidate,
                method: chosen,
                fallback: fallback,
                isHostRunning: isRunning,
                unavailableReason: reason
            )
        }
    }

    private func orderedMethods(for candidate: CleanupCandidate) -> [CleanupMethod] {
        if candidate.tier == .safe || candidate.prefersCommand { return candidate.methods }
        return candidate.methods.filter(\.isTrash) + candidate.methods.filter { !$0.isTrash }
    }
}
