import Foundation

struct AnalyzerContext: Sendable {
    let home: URL
    /// Models/revisions older than this are called "unused".
    let staleDays: Int
    /// Worktrees and dependency folders older than this are called "abandoned".
    let projectStaleDays: Int
    let git: any GitInspecting
    let running: RunningSnapshot
    let now: Date

    init(
        home: URL,
        staleDays: Int = 90,
        projectStaleDays: Int = 30,
        git: any GitInspecting = GitInspector(),
        running: RunningSnapshot = .empty,
        now: Date = Date()
    ) {
        self.home = home
        self.staleDays = staleDays
        self.projectStaleDays = projectStaleDays
        self.git = git
        self.running = running
        self.now = now
    }
}

protocol CandidateAnalyzer: Sendable {
    func analyze(rule: CleanupRule, root: URL, context: AnalyzerContext) -> [CleanupCandidate]
}

enum AnalyzerRegistry {
    static func analyzer(named name: String) -> (any CandidateAnalyzer)? {
        switch name {
        case "ollama": return OllamaAnalyzer()
        case "huggingface": return HuggingFaceAnalyzer()
        case "workspace-storage": return WorkspaceStorageAnalyzer()
        case "claude-projects": return ClaudeProjectsAnalyzer()
        case "codex-sessions": return CodexSessionsAnalyzer()
        case "stale-worktrees": return StaleWorktreeAnalyzer()
        default: return nil
        }
    }
}

enum UnpushedState: Equatable, Sendable {
    case commits(Int)
    /// The branch has no upstream, so nothing says whether its commits exist elsewhere.
    case noUpstream
    case unknown

    var note: String {
        switch self {
        case .commits(0): return "未プッシュなし"
        case .commits(let count): return "未プッシュ \(count) 件"
        case .noUpstream: return "upstream なし（リモート未登録のブランチ）"
        case .unknown: return "未プッシュ件数は不明"
        }
    }
}

protocol GitInspecting: Sendable {
    func unpushedState(at url: URL) -> UnpushedState
    func isClean(at url: URL) -> Bool
    func isOnBranch(at url: URL) -> Bool
    func mainRepository(ofWorktree url: URL) -> URL?
    func hasTrackedFiles(in relativePath: String, at repoURL: URL) -> Bool
}

extension GitInspecting {
    func hasTrackedFiles(in relativePath: String, at repoURL: URL) -> Bool { false }
}

final class GitInspector: GitInspecting, @unchecked Sendable {
    private let timeoutSeconds: TimeInterval
    private let lock = NSLock()
    private var cleanCache: [String: Bool] = [:]
    private var branchCache: [String: Bool] = [:]
    private var unpushedCache: [String: UnpushedState] = [:]
    private var trackedCache: [String: Bool] = [:]

    init(timeoutSeconds: TimeInterval = 5.0) {
        self.timeoutSeconds = max(0.5, timeoutSeconds)
    }

    func clearCache() {
        lock.withLock {
            cleanCache.removeAll()
            branchCache.removeAll()
            unpushedCache.removeAll()
            trackedCache.removeAll()
        }
    }

    func isClean(at url: URL) -> Bool {
        let key = url.standardizedFileURL.path
        if let cached = lock.withLock({ cleanCache[key] }) { return cached }
        let value: Bool
        if let result = run(["-C", key, "status", "--porcelain"]) {
            value = result.status == 0 && result.output.isEmpty
        } else {
            value = false
        }
        lock.withLock { cleanCache[key] = value }
        return value
    }

    func unpushedState(at url: URL) -> UnpushedState {
        let key = url.standardizedFileURL.path
        if let cached = lock.withLock({ unpushedCache[key] }) { return cached }
        let value: UnpushedState
        if let upstream = run(["-C", key, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"]),
           upstream.status == 0 {
            if let count = run(["-C", key, "rev-list", "--count", "@{upstream}..HEAD"]),
               count.status == 0, let parsed = Int(count.output) {
                value = .commits(parsed)
            } else {
                value = .unknown
            }
        } else {
            value = .noUpstream
        }
        lock.withLock { unpushedCache[key] = value }
        return value
    }

    func isOnBranch(at url: URL) -> Bool {
        let key = url.standardizedFileURL.path
        if let cached = lock.withLock({ branchCache[key] }) { return cached }
        let value = run(["-C", key, "symbolic-ref", "-q", "HEAD"])?.status == 0
        lock.withLock { branchCache[key] = value }
        return value
    }

    func hasTrackedFiles(in relativePath: String, at repoURL: URL) -> Bool {
        let repoPath = repoURL.standardizedFileURL.path
        let cacheKey = repoPath + "|" + relativePath
        if let cached = lock.withLock({ trackedCache[cacheKey] }) { return cached }
        let value: Bool
        if let result = run(["-C", repoPath, "ls-files", "--", relativePath]), result.status == 0 {
            value = !result.output.isEmpty
        } else {
            value = false
        }
        lock.withLock { trackedCache[cacheKey] = value }
        return value
    }

    /// A worktree's `.git` is a file: `gitdir: <main>/.git/worktrees/<name>`.
    func mainRepository(ofWorktree url: URL) -> URL? {
        let gitFile = url.appendingPathComponent(".git")
        guard let text = try? String(contentsOf: gitFile, encoding: .utf8),
              text.hasPrefix("gitdir:") else { return nil }
        let raw = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        let gitdir = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : url.appendingPathComponent(raw)
        let main = gitdir.standardizedFileURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: main.appendingPathComponent(".git").path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return main
    }

    private func run(_ arguments: [String]) -> (status: Int32, output: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
        defer { timer.cancel() }

        do { try process.run() } catch { return nil }
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationReason == .uncaughtSignal {
            return nil
        }

        return (
            process.terminationStatus,
            String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

enum AnalyzerSupport {
    static func modificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func children(of url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: []))?
            .filter { $0.lastPathComponent != ".DS_Store" } ?? []
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Only treat a path as "deleted" when it lives on the internal disk under home;
    /// anything else may just be an unmounted volume.
    static func isMissingUnderHome(_ path: String, home: URL) -> Bool {
        path.hasPrefix(home.standardizedFileURL.path + "/") && !FileManager.default.fileExists(atPath: path)
    }

    static func ageDays(of date: Date?, now: Date) -> Int? {
        date.map { max(0, Calendar.current.dateComponents([.day], from: $0, to: now).day ?? 0) }
    }

    static func candidate(
        rule: CleanupRule,
        key: String,
        title: String,
        detail: String,
        tier: SafetyTier,
        urls: [URL],
        bytes: Int64,
        lastUsed: Date?,
        methods: [CleanupMethod],
        reason: CandidateReason,
        prefersCommand: Bool = false,
        units: [CleanupUnit] = [],
        usesBatchTrash: Bool = false,
        parentCleanupRoot: URL? = nil,
        consequence: String? = nil
    ) -> CleanupCandidate {
        CleanupCandidate(
            id: rule.id + "|" + key,
            ruleID: rule.id,
            toolName: rule.tool,
            title: title,
            detail: detail,
            category: rule.category,
            tier: tier,
            urls: urls,
            reclaimableBytes: bytes,
            lastUsed: lastUsed,
            methods: methods,
            hostProcess: rule.matcher,
            reason: reason,
            prefersCommand: prefersCommand,
            units: units,
            usesBatchTrash: usesBatchTrash,
            parentCleanupRoot: parentCleanupRoot,
            consequence: consequence
        )
    }

    /// Every `"cwd":"..."` value found in a chunk of (possibly truncated) JSON lines.
    static func cwds(in data: Data) -> [String] {
        let text = String(decoding: data, as: UTF8.self)
        guard let regex = try? NSRegularExpression(pattern: #""cwd"\s*:\s*"((?:[^"\\]|\\.)*)""#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: text) else { return nil }
            let fragment = Data("\"\(text[r])\"".utf8)
            return (try? JSONSerialization.jsonObject(with: fragment, options: [.fragmentsAllowed])) as? String
        }
    }

    static func readPrefix(of url: URL, bytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: bytes)
    }
}
