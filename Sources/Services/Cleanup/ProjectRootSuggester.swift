import Foundation

struct ProjectRootSuggestion: Identifiable, Equatable, Sendable {
    let path: String
    let projectCount: Int
    var id: String { path }
}

/// Finds where AI tools actually worked, so the user can approve search roots instead of typing them.
struct ProjectRootSuggester: Sendable {
    let home: URL
    var maxCodexSessions = 300

    func suggest() -> [ProjectRootSuggestion] {
        var projects = Set<String>()
        projects.formUnion(claudeProjects())
        projects.formUnion(codexProjects())
        projects.formUnion(editorWorkspaces())

        let homePath = home.standardizedFileURL.path
        var counts: [String: Int] = [:]
        for project in projects {
            guard project.hasPrefix(homePath + "/"), FileManager.default.fileExists(atPath: project) else { continue }
            let parent = URL(fileURLWithPath: project).deletingLastPathComponent().path
            // A project sitting directly in $HOME is proposed as itself, never $HOME.
            counts[parent == homePath ? project : parent, default: 0] += 1
        }
        return counts
            .map { ProjectRootSuggestion(path: $0.key, projectCount: $0.value) }
            .sorted { ($0.projectCount, $1.path) > ($1.projectCount, $0.path) }
    }

    private func claudeProjects() -> [String] {
        let root = home.appendingPathComponent(".claude/projects")
        return AnalyzerSupport.children(of: root).compactMap(ClaudeProjectsAnalyzer.projectPath(for:))
    }

    private func codexProjects() -> [String] {
        let root = home.appendingPathComponent(".codex/sessions")
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        let logs = enumerator.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "jsonl" }
            .sorted { $0.path > $1.path }
            .prefix(maxCodexSessions)
        return logs.compactMap { log in
            AnalyzerSupport.readPrefix(of: log, bytes: 8 * 1024).flatMap { AnalyzerSupport.cwds(in: $0).first }
        }
    }

    private func editorWorkspaces() -> [String] {
        ["Cursor", "Code", "Windsurf"].flatMap { app -> [String] in
            let root = home.appendingPathComponent("Library/Application Support/\(app)/User/workspaceStorage")
            return AnalyzerSupport.children(of: root).compactMap { entry in
                guard let data = try? Data(contentsOf: entry.appendingPathComponent("workspace.json")),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let folder = json["folder"] as? String,
                      let url = URL(string: folder), url.isFileURL else { return nil }
                return url.path
            }
        }
    }
}
