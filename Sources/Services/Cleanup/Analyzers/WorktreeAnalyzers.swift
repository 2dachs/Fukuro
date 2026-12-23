import Foundation

enum ProjectActivity {
    /// Latest sign of life: the folder, its top-level entries (except `excluding`) and git's own markers.
    static func lastActivity(of project: URL, excluding: Set<String> = []) -> Date? {
        var dates: [Date] = []
        if let date = AnalyzerSupport.modificationDate(project) { dates.append(date) }
        for child in AnalyzerSupport.children(of: project) where !excluding.contains(child.lastPathComponent) {
            if let date = AnalyzerSupport.modificationDate(child) { dates.append(date) }
        }

        var gitDirs: [URL] = []
        let dotGit = project.appendingPathComponent(".git")
        if AnalyzerSupport.isDirectory(dotGit) {
            gitDirs.append(dotGit)
        } else if let text = try? String(contentsOf: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") {
            let raw = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            gitDirs.append(raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : project.appendingPathComponent(raw))
        }
        for gitDir in gitDirs {
            for marker in ["index", "HEAD", "logs/HEAD"] {
                if let date = AnalyzerSupport.modificationDate(gitDir.appendingPathComponent(marker)) { dates.append(date) }
            }
        }
        return dates.max()
    }

    /// Directories containing `.git` (folder or worktree file), searched to `maxDepth`, never inside a repo.
    static func repositories(under root: URL, maxDepth: Int) -> [URL] {
        var found: [URL] = []
        func walk(_ directory: URL, depth: Int) {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) {
                found.append(directory.standardizedFileURL)
                return
            }
            guard depth < maxDepth else { return }
            for child in AnalyzerSupport.children(of: directory) where AnalyzerSupport.isDirectory(child) {
                if child.lastPathComponent.hasPrefix(".") || child.lastPathComponent == "node_modules" { continue }
                if (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
                if PackagePaths.isPackage(at: child) { continue }
                walk(child, depth: depth + 1)
            }
        }
        walk(root, depth: 0)
        return found
    }
}

/// Agent-created git worktrees that have been idle, are on a branch and have no uncommitted work.
struct StaleWorktreeAnalyzer: CandidateAnalyzer {
    func analyze(rule: CleanupRule, root: URL, context: AnalyzerContext) -> [CleanupCandidate] {
        let binaries = ["/usr/bin/git", "/opt/homebrew/bin/git"]

        return ProjectActivity.repositories(under: root, maxDepth: 3).compactMap { worktree in
            // Only linked worktrees: their `.git` is a file. A plain clone is never touched.
            guard !AnalyzerSupport.isDirectory(worktree.appendingPathComponent(".git")),
                  let main = context.git.mainRepository(ofWorktree: worktree) else { return nil }

            let activity = ProjectActivity.lastActivity(of: worktree)
            guard let age = AnalyzerSupport.ageDays(of: activity, now: context.now),
                  age >= context.projectStaleDays else { return nil }

            // Detached HEADs may hold commits no branch points to.
            guard context.git.isOnBranch(at: worktree) else { return nil }

            let bytes = DirectoryMeasurer.measure(worktree).bytes
            guard bytes > 0 else { return nil }

            let isClean = context.git.isClean(at: worktree)
            let unpushedNote = context.git.unpushedState(at: worktree).note

            if !isClean {
                // Dirty worktrees are surfaced with the reason they cannot be removed (Finder-only).
                return AnalyzerSupport.candidate(
                    rule: rule,
                    key: worktree.path,
                    title: "\(main.lastPathComponent) / \(worktree.lastPathComponent)",
                    detail: "\(age) 日間更新なし · 未コミットの変更があるため整理できません（\(unpushedNote)）",
                    tier: .caution,
                    urls: [worktree],
                    bytes: bytes,
                    lastUsed: activity,
                    methods: [],
                    reason: .staleWorktree,
                    prefersCommand: false
                )
            }

            // `git worktree remove` (without `--force`) refuses when work would be lost,
            // and never falls back to Trash.
            let spec = CommandSpec(
                command: ["git", "-C", main.path, "worktree", "remove", worktree.path],
                binaryCandidates: binaries
            )
            return AnalyzerSupport.candidate(
                rule: rule,
                key: worktree.path,
                title: "\(main.lastPathComponent) / \(worktree.lastPathComponent)",
                detail: "\(age) 日間更新なし・未コミットの変更なし・\(unpushedNote)（ブランチは残ります）",
                tier: .redownloadable,
                urls: [worktree],
                bytes: bytes,
                lastUsed: activity,
                methods: [.command(spec)],
                reason: .staleWorktree,
                prefersCommand: true,
                consequence: "フォルダごと削除します。.env など git が無視しているファイルも消えます（ブランチは残ります）"
            )
        }
    }
}

/// `node_modules`, `.venv`, `target`… of idle projects, only when they can be rebuilt from a manifest.
struct DevArtifactAnalyzer {
    static let artifacts: [(folder: String, manifests: [String], rebuild: String)] = [
        ("node_modules", ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "bun.lock"], "npm install など"),
        (".venv", ["pyproject.toml", "requirements.txt", "uv.lock", "Pipfile"], "uv sync / pip install など"),
        ("target", ["Cargo.toml"], "cargo build"),
        (".next", ["package.json"], "next build / next dev"),
        (".build", ["Package.swift"], "swift build"),
        ("Pods", ["Podfile.lock"], "pod install"),
    ]
    static let minimumBytes: Int64 = 20 * 1024 * 1024

    func analyze(projectRoots: [URL], context: AnalyzerContext) -> [CleanupCandidate] {
        let rule = CleanupRule(
            id: "dev-artifacts", tool: "プロジェクト", title: nil, detail: nil, category: .devRuntime,
            paths: [], tier: .redownloadable, granularity: .analyzer, methods: [],
            process: nil, disabled: nil, verified: nil, analyzer: nil
        )
        var result: [CleanupCandidate] = []
        var seen = Set<String>()

        for root in projectRoots {
            for project in ProjectActivity.repositories(under: root, maxDepth: 4) where seen.insert(project.path).inserted {
                for artifact in Self.artifacts {
                    let folder = project.appendingPathComponent(artifact.folder)
                    guard AnalyzerSupport.isDirectory(folder),
                          artifact.manifests.contains(where: {
                              FileManager.default.fileExists(atPath: project.appendingPathComponent($0).path)
                          }) else { continue }

                    let activity = ProjectActivity.lastActivity(of: project, excluding: [artifact.folder])
                    guard let age = AnalyzerSupport.ageDays(of: activity, now: context.now),
                          age >= context.projectStaleDays else { continue }

                    let bytes = DirectoryMeasurer.measure(folder).bytes
                    guard bytes >= Self.minimumBytes else { continue }

                    let isTracked = context.git.hasTrackedFiles(in: artifact.folder, at: project)
                    result.append(AnalyzerSupport.candidate(
                        rule: rule,
                        key: folder.path,
                        title: "\(project.lastPathComponent) / \(artifact.folder)",
                        detail: isTracked
                            ? "要確認: git で追跡中のため整理できません（Finder で確認してください）"
                            : "\(age) 日間更新なし · \(artifact.rebuild) で再作成できます",
                        tier: isTracked ? .caution : .redownloadable,
                        urls: [folder.standardizedFileURL],
                        bytes: bytes,
                        lastUsed: activity,
                        methods: isTracked ? [] : [.trash],
                        reason: .devArtifact
                    ))
                }
            }
        }
        return result
    }
}
