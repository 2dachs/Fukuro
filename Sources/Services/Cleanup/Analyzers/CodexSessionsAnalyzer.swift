import Foundation

/// `~/.codex/sessions/YYYY/MM/DD/*.jsonl`:
/// Groups sessions by recorded `cwd`. Sessions whose project under `$HOME` no longer exists
/// are labelled `.orphanData` but stay `.caution`: they are still conversation history.
struct CodexSessionsAnalyzer: CandidateAnalyzer {
    func analyze(rule: CleanupRule, root: URL, context: AnalyzerContext) -> [CleanupCandidate] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey,
        ]
        let keySet = Set(keys)
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return [] }

        struct SessionFile {
            let url: URL
            let bytes: Int64
            let modified: Date?
        }

        var orphanByCwd: [String: [SessionFile]] = [:]
        var activeFiles: [SessionFile] = []

        while true {
            let finished: Bool = autoreleasepool {
                for _ in 0..<64 {
                    guard let next = enumerator.nextObject() else { return true }
                    guard let fileURL = next as? URL, fileURL.pathExtension == "jsonl" else { continue }
                    guard let values = try? fileURL.resourceValues(forKeys: keySet),
                          values.isRegularFile == true else { continue }
                    let bytes = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                    guard bytes > 0 else { continue }

                    let entry = SessionFile(
                        url: fileURL.standardizedFileURL,
                        bytes: bytes,
                        modified: values.contentModificationDate
                    )

                    if let data = AnalyzerSupport.readPrefix(of: fileURL, bytes: 64 * 1024),
                       let cwd = AnalyzerSupport.cwds(in: data).first,
                       AnalyzerSupport.isMissingUnderHome(cwd, home: context.home) {
                        orphanByCwd[cwd, default: []].append(entry)
                    } else {
                        activeFiles.append(entry)
                    }
                }
                return false
            }
            if finished { break }
        }

        var results: [CleanupCandidate] = []

        for (cwd, files) in orphanByCwd {
            let totalBytes = files.reduce(Int64(0)) { $0 + $1.bytes }
            guard totalBytes > 0 else { continue }
            let name = URL(fileURLWithPath: cwd).lastPathComponent
            let latest = files.compactMap(\.modified).max()

            results.append(AnalyzerSupport.candidate(
                rule: rule,
                key: "orphan:" + cwd,
                title: "\(name)（削除済みのプロジェクト）",
                detail: "元のプロジェクト \(cwd) は存在しません（\(files.count) 件のセッション）",
                tier: .caution,
                urls: files.map(\.url),
                bytes: totalBytes,
                lastUsed: latest,
                methods: [.trash],
                reason: .orphanData
            ))
        }

        let activeBytes = activeFiles.reduce(Int64(0)) { $0 + $1.bytes }
        if activeBytes > 0 {
            let latest = activeFiles.compactMap(\.modified).max()
            let units = activeFiles.map { CleanupUnit(urls: [$0.url], bytes: $0.bytes, lastModified: $0.modified) }
            results.append(AnalyzerSupport.candidate(
                rule: rule,
                key: "active:" + root.path,
                title: "会話の記録（\(activeFiles.count) 件）",
                detail: rule.detail ?? "会話の記録",
                tier: rule.tier,
                urls: activeFiles.map(\.url),
                bytes: activeBytes,
                lastUsed: latest,
                methods: [.trash],
                reason: .cache,
                units: units,
                usesBatchTrash: true,
                parentCleanupRoot: root.standardizedFileURL
            ))
        }

        return results.sorted { $0.reclaimableBytes > $1.reclaimableBytes }
    }
}
