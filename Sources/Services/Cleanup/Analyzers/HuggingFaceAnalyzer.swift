import Foundation

/// Splits each cached repo into "revisions no ref points to" (nearly pure waste)
/// and the repo itself (re-downloadable).
struct HuggingFaceAnalyzer: CandidateAnalyzer {
    func analyze(rule: CleanupRule, root: URL, context: AnalyzerContext) -> [CleanupCandidate] {
        var result: [CleanupCandidate] = []

        for repo in AnalyzerSupport.children(of: root) {
            let folderName = repo.lastPathComponent
            guard ["models--", "datasets--", "spaces--"].contains(where: folderName.hasPrefix),
                  AnalyzerSupport.isDirectory(repo) else { continue }

            let name = HuggingFaceNaming.displayName(for: folderName)
            let measurement = DirectoryMeasurer.measure(repo)
            guard measurement.bytes > 0 else { continue }

            let stale = staleRevisions(in: repo)
            if let stale, stale.bytes > 0 {
                result.append(AnalyzerSupport.candidate(
                    rule: rule,
                    key: repo.path + "|stale",
                    title: "\(name) の古いリビジョン（\(stale.snapshots.count) 件）",
                    detail: "どの ref からも参照されていないリビジョンです",
                    tier: .safe,
                    urls: stale.snapshots + stale.exclusiveBlobs,
                    bytes: stale.bytes,
                    lastUsed: measurement.lastModified,
                    methods: [.trash],
                    reason: .staleRevision
                ))
            }

            let remaining = measurement.bytes - (stale?.bytes ?? 0)
            if remaining > 0 {
                let repoURL = repo.standardizedFileURL
                result.append(AnalyzerSupport.candidate(
                    rule: rule,
                    key: repo.path,
                    title: name,
                    detail: rule.detail ?? "",
                    tier: rule.tier,
                    urls: [repoURL],
                    bytes: remaining,
                    lastUsed: measurement.lastModified,
                    methods: rule.cleanupMethods().isEmpty ? [.trash] : rule.cleanupMethods(),
                    reason: .model,
                    units: [CleanupUnit(urls: [repoURL], bytes: remaining, lastModified: measurement.lastModified)],
                    usesBatchTrash: false
                ))
            }
        }
        return result
    }

    private struct StaleRevisions {
        let snapshots: [URL]
        let exclusiveBlobs: [URL]
        let bytes: Int64
    }

    private func staleRevisions(in repo: URL) -> StaleRevisions? {
        let refsDir = repo.appendingPathComponent("refs")
        let snapshotsDir = repo.appendingPathComponent("snapshots")
        let blobsDir = repo.appendingPathComponent("blobs")

        // Without any ref we cannot tell which revision is current, so report nothing.
        var referencedCommits = Set<String>()
        if let enumerator = FileManager.default.enumerator(at: refsDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let file as URL in enumerator {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                referencedCommits.insert(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        guard !referencedCommits.isEmpty else { return nil }

        let snapshots = AnalyzerSupport.children(of: snapshotsDir).filter { AnalyzerSupport.isDirectory($0) }
        let stale = snapshots.filter { !referencedCommits.contains($0.lastPathComponent) }
        guard !stale.isEmpty else { return nil }

        let live = Set(snapshots.filter { referencedCommits.contains($0.lastPathComponent) }.flatMap(blobNames(in:)))
        let staleBlobs = Set(stale.flatMap(blobNames(in:))).subtracting(live)
        let blobURLs = staleBlobs.sorted().map { blobsDir.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let bytes = blobURLs.reduce(Int64(0)) { $0 + AnalyzerSupport.fileSize($1) }

        return StaleRevisions(snapshots: stale.map(\.standardizedFileURL), exclusiveBlobs: blobURLs, bytes: bytes)
    }

    /// Blob file names that the symlinks inside a snapshot point to.
    private func blobNames(in snapshot: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: snapshot, includingPropertiesForKeys: nil) else { return [] }
        var names: [String] = []
        for case let file as URL in enumerator {
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) {
                names.append(URL(fileURLWithPath: destination).lastPathComponent)
            }
        }
        return names
    }
}
