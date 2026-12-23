import Foundation

/// Allow-list based guard. Only paths that sit at or below a rule-declared root
/// can be deleted, and never the protected roots themselves.
struct AICacheSafetyGuard: Sendable {
    let home: URL
    private let protectedRoots: Set<String>
    private let allowedRoots: [URL]

    init(home: URL, allowedRoots: [URL] = []) {
        let home = home.standardizedFileURL
        self.home = home
        self.allowedRoots = allowedRoots.map(\.standardizedFileURL)

        let relative = [
            "", "Library", "Library/Caches", "Library/Application Support", "Library/Logs",
            "Library/Containers", "Library/Group Containers", "Library/Developer",
            "Library/Developer/Xcode", "Library/Preferences", "Library/Keychains",
            "Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music", "Public", "Applications",
            ".cache", ".config", ".local", ".ssh", ".gnupg", ".aws",
            ".claude", ".codex", ".gemini", ".ollama", ".lmstudio", ".t3", ".npm", ".docker",
            "Library/Application Support/Claude", "Library/Application Support/Cursor",
            "Library/Application Support/Code", "Library/Application Support/Windsurf",
            "Library/Application Support/Antigravity",
        ]
        protectedRoots = Set(relative.map { rel in
            (rel.isEmpty ? home : home.appendingPathComponent(rel)).standardizedFileURL.path.lowercased()
        })
    }

    /// Whether `url` is acceptable as a rule root (or a child of one) at all.
    func isValidTarget(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        guard isStrictlyInsideHome(standardized),
              !protectedRoots.contains(standardized.path.lowercased()),
              !isClaudeProjectMemory(standardized, under: home) else {
            return false
        }

        let resolved = standardized.resolvingSymlinksInPath().standardizedFileURL
        let resolvedHome = home.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(resolvedHome.path + "/"),
              !isClaudeProjectMemory(resolved, under: resolvedHome) else {
            return false
        }
        let resolvedProtected = protectedRoots.contains { protected in
            URL(fileURLWithPath: protected).resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
                == resolved.path.lowercased()
        }
        guard !resolvedProtected else { return false }

        return !PackagePaths.isInsidePackage(standardized)
    }

    /// A valid target that can also be removed as a whole without taking Claude Code's memory along.
    /// (An analyzer rule may scan `~/.claude/projects`, but nothing may delete it or a project in it.)
    func isValidDeletionTarget(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        guard isValidTarget(standardized) else { return false }
        return !Self.holdsClaudeMemory(standardized, home: home)
            && !Self.holdsClaudeMemory(
                standardized.resolvingSymlinksInPath().standardizedFileURL,
                home: home.resolvingSymlinksInPath().standardizedFileURL
            )
    }

    /// True for `~/.claude`, `projects/`, any project folder in it (memory may appear there at any
    /// time) and anything in a `memory/` folder. Case-insensitive, like the default filesystem.
    static func holdsClaudeMemory(_ url: URL, home: URL) -> Bool {
        let path = url.standardizedFileURL.path.lowercased()
        let claude = home.standardizedFileURL.appendingPathComponent(".claude").path.lowercased()
        if path == claude || claude.hasPrefix(path + "/") { return true }
        let projects = claude + "/projects"
        if path == projects { return true }
        guard path.hasPrefix(projects + "/") else { return false }
        let components = path.dropFirst(projects.count + 1).split(separator: "/")
        return components.count < 2 || components[1] == "memory"
    }

    /// Whether the executor may remove `url`: valid target AND under an allowed rule root.
    func canDelete(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        guard isValidDeletionTarget(standardized) else { return false }
        return allowedRoots.contains { PathMatching.isSameOrDescendant(standardized, of: $0) }
    }

    private func isStrictlyInsideHome(_ url: URL) -> Bool {
        url.path.hasPrefix(home.path + "/")
    }

    /// Claude Code's `~/.claude/projects/<project>/memory` is never eligible for cleanup.
    private func isClaudeProjectMemory(_ url: URL, under baseHome: URL) -> Bool {
        let projectsRoot = baseHome.appendingPathComponent(".claude/projects").standardizedFileURL.path.lowercased() + "/"
        let path = url.path.lowercased()
        guard path.hasPrefix(projectsRoot) else { return false }
        let components = path.dropFirst(projectsRoot.count).split(separator: "/")
        return components.count >= 2 && components[1] == "memory"
    }
}
