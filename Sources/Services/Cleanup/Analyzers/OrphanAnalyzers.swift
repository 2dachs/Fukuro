import Foundation

/// Cursor / VS Code / Windsurf `workspaceStorage/<hash>/workspace.json` whose folder no longer exists.
struct WorkspaceStorageAnalyzer: CandidateAnalyzer {
    func analyze(rule: CleanupRule, root: URL, context: AnalyzerContext) -> [CleanupCandidate] {
        AnalyzerSupport.children(of: root).compactMap { entry in
            guard AnalyzerSupport.isDirectory(entry),
                  let data = try? Data(contentsOf: entry.appendingPathComponent("workspace.json")),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let uriString = (json["folder"] as? String) ?? (json["workspace"] as? String),
                  let uri = URL(string: uriString), uri.isFileURL else { return nil }

            let original = uri.path
            guard AnalyzerSupport.isMissingUnderHome(original, home: context.home) else { return nil }

            let bytes = DirectoryMeasurer.measure(entry).bytes
            guard bytes > 0 else { return nil }

            return AnalyzerSupport.candidate(
                rule: rule,
                key: entry.path,
                title: "\(URL(fileURLWithPath: original).lastPathComponent)（削除済みのフォルダ）",
                detail: "元のフォルダ \(original) は存在しません",
                // Editors keep chat sessions in workspace storage, so this is history.
                tier: .caution,
                urls: [entry.standardizedFileURL],
                bytes: bytes,
                lastUsed: AnalyzerSupport.modificationDate(entry),
                methods: [.trash],
                reason: .orphanData
            )
        }
    }
}

/// `~/.claude/projects/<encoded cwd>`: conversation history, so always 履歴注意. A project whose
/// folder is gone is labelled as such but stays 履歴注意 (it may only have been renamed).
/// `memory/` is always excluded so Claude Code's persistent memory is never trashed.
/// Session `<uuid>.jsonl` and its matching `<uuid>/` folder (e.g. `subagents/`) are grouped as one atomic unit.
struct ClaudeProjectsAnalyzer: CandidateAnalyzer {
    func analyze(rule: CleanupRule, root: URL, context: AnalyzerContext) -> [CleanupCandidate] {
        AnalyzerSupport.children(of: root).compactMap { project in
            guard AnalyzerSupport.isDirectory(project) else { return nil }
            let targets = AnalyzerSupport.children(of: project)
                .filter { $0.lastPathComponent != "memory" }
                .map(\.standardizedFileURL)
            guard !targets.isEmpty else { return nil }

            let units = Self.buildUnits(from: targets)
            let totalBytes = units.reduce(Int64(0)) { $0 + $1.bytes }
            guard totalBytes > 0 else { return nil }
            let latestModified = units.compactMap(\.lastModified).max()

            let projectPath = Self.projectPath(for: project)
            let isOrphan = projectPath.map { AnalyzerSupport.isMissingUnderHome($0, home: context.home) } ?? false
            let name = projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? project.lastPathComponent

            return AnalyzerSupport.candidate(
                rule: rule,
                key: project.path,
                title: isOrphan ? "\(name)（削除済みのプロジェクト）" : name,
                detail: isOrphan ? "元のプロジェクト \(projectPath ?? "") は存在しません" : (rule.detail ?? ""),
                tier: .caution,
                urls: targets,
                bytes: totalBytes,
                lastUsed: latestModified,
                methods: [.trash],
                reason: isOrphan ? .orphanData : .cache,
                units: isOrphan ? [] : units,
                usesBatchTrash: true,
                parentCleanupRoot: project.standardizedFileURL
            )
        }
    }

    /// Pairs `<stem>.jsonl` with a sibling directory named `<stem>` so neither half is orphaned during partial cleanup.
    static func buildUnits(from targets: [URL]) -> [CleanupUnit] {
        let dirByName: [String: URL] = Dictionary(
            uniqueKeysWithValues: targets
                .filter { AnalyzerSupport.isDirectory($0) }
                .map { ($0.lastPathComponent, $0) }
        )

        var consumed = Set<URL>()
        var units: [CleanupUnit] = []

        for target in targets where target.pathExtension == "jsonl" {
            let stem = target.deletingPathExtension().lastPathComponent
            var groupURLs = [target]
            consumed.insert(target)

            if let matchingDir = dirByName[stem] {
                groupURLs.append(matchingDir)
                consumed.insert(matchingDir)
            }

            var bytes: Int64 = 0
            var latest: Date?
            for url in groupURLs {
                let m = DirectoryMeasurer.measure(url)
                bytes += m.bytes
                if let mod = m.lastModified, latest.map({ mod > $0 }) ?? true {
                    latest = mod
                }
            }
            if bytes > 0 {
                units.append(CleanupUnit(urls: groupURLs, bytes: bytes, lastModified: latest))
            }
        }

        for target in targets where !consumed.contains(target) {
            let m = DirectoryMeasurer.measure(target)
            if m.bytes > 0 {
                units.append(CleanupUnit(urls: [target], bytes: m.bytes, lastModified: m.lastModified))
            }
        }

        return units
    }

    /// Claude names the folder after the launch directory (`/` and `.` become `-`).
    /// Only a recorded `cwd` that encodes back to the folder name is trusted as the project root.
    static func projectPath(for project: URL) -> String? {
        let folderName = project.lastPathComponent
        let logs = AnalyzerSupport.children(of: project)
            .filter { $0.pathExtension == "jsonl" }
            .prefix(3)
        for log in logs {
            guard let data = AnalyzerSupport.readPrefix(of: log, bytes: 256 * 1024) else { continue }
            if let match = AnalyzerSupport.cwds(in: data).first(where: { encode($0) == folderName }) {
                return match
            }
        }
        return nil
    }

    static func encode(_ path: String) -> String {
        String(path.map { $0 == "/" || $0 == "." ? "-" : $0 })
    }
}
