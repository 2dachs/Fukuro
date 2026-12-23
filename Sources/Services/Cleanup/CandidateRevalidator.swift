import Foundation

/// The list on screen can be hours or days old. Right before cleaning, the candidate's rule is
/// scanned again and nothing is touched unless the reason it was offered still holds.
struct CandidateRevalidator: Sendable {
    let home: URL
    let rules: [CleanupRule]
    let projectRoots: [URL]
    let staleDays: Int
    let running: @Sendable () async -> RunningSnapshot
    var git: @Sendable () -> any GitInspecting = { GitInspector() }

    enum Verdict: Equatable {
        /// Clean the item, limited to what is both shown to the user and still eligible.
        case proceed(CleanupPlanItem)
        case skip(String)
    }

    static let devArtifactsRuleID = "dev-artifacts"

    static func scanKey(for candidate: CleanupCandidate) -> String {
        candidate.ruleID == devArtifactsRuleID ? candidate.id : candidate.ruleID
    }

    /// Fresh candidates for the rule that produced `candidate`.
    func rescan(_ candidate: CleanupCandidate) async -> [CleanupCandidate] {
        let context = AnalyzerContext(home: home, staleDays: staleDays, git: git(), running: await running())

        if candidate.ruleID == Self.devArtifactsRuleID {
            let folder = candidate.url.standardizedFileURL
            // The search folder must still be approved.
            guard projectRoots.contains(where: { PathMatching.isSameOrDescendant(folder, of: $0) }) else { return [] }
            return DevArtifactAnalyzer().analyze(projectRoots: [folder.deletingLastPathComponent()], context: context)
        }

        guard let rule = rules.first(where: { $0.id == candidate.ruleID }) else { return [] }
        let scanner = AICacheScanner(
            home: home, rules: [rule], staleDays: staleDays, git: context.git, running: context.running
        )
        var found: [CleanupCandidate] = []
        for await item in scanner.scan() { found.append(item) }
        return found
    }

    static func verdict(for item: CleanupPlanItem, fresh: CleanupCandidate?) -> Verdict {
        let shown = item.candidate
        let gone = "整理する理由がなくなったためです（再スキャンしてください）"
        guard let method = item.method, let fresh, !fresh.isGuidanceOnly, fresh.reason == shown.reason else {
            return .skip(gone)
        }
        guard fresh.tier <= shown.tier else { return .skip("安全性の区分が変わったためです") }
        guard fresh.methods.contains(method) else {
            return .skip("状態が変わり、この方法では整理できなくなったためです")
        }

        let stillListed = Set(fresh.urls.map(\.standardizedFileURL.path))
        func isStillListed(_ url: URL) -> Bool { stillListed.contains(url.standardizedFileURL.path) }

        if case .command = method {
            // A command acts on everything it was built for, so all of it must still qualify.
            return shown.urls.allSatisfy(isStillListed) ? .proceed(item) : .skip(gone)
        }

        let urls = shown.urls.filter(isStillListed)
        let units = shown.units.filter { $0.urls.allSatisfy(isStillListed) }
        guard !urls.isEmpty, shown.units.isEmpty || !units.isEmpty else { return .skip(gone) }

        var narrowed = CleanupPlanItem(
            candidate: shown.narrowed(to: urls, units: units),
            method: item.method,
            fallback: item.fallback,
            isHostRunning: item.isHostRunning,
            unavailableReason: item.unavailableReason
        )
        narrowed.ageFilter = item.ageFilter
        return .proceed(narrowed)
    }
}

extension CleanupCandidate {
    func narrowed(to urls: [URL], units: [CleanupUnit]) -> CleanupCandidate {
        CleanupCandidate(
            id: id, ruleID: ruleID, toolName: toolName, title: title, detail: detail,
            category: category, tier: tier, urls: urls, reclaimableBytes: reclaimableBytes,
            lastUsed: lastUsed, methods: methods, hostProcess: hostProcess, reason: reason,
            prefersCommand: prefersCommand, units: units, usesBatchTrash: usesBatchTrash,
            parentCleanupRoot: parentCleanupRoot, isGuidanceOnly: isGuidanceOnly,
            guidanceCommands: guidanceCommands, isPartialReclaim: isPartialReclaim, consequence: consequence
        )
    }
}
