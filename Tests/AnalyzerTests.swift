import XCTest
@testable import Fukuro

private func tempHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("sukima-an-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

private func put(_ bytes: Int, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 7, count: bytes).write(to: url)
}

private func putText(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

private func rule(_ id: String, analyzer: String, tool: String = "Tool", tier: SafetyTier = .safe, detail: String? = nil) -> CleanupRule {
    CleanupRule(
        id: id, tool: tool, title: nil, detail: detail, category: .aiApp, paths: ["~/x"], tier: tier,
        granularity: .analyzer, methods: [], process: nil, disabled: nil, verified: nil, analyzer: analyzer
    )
}

private struct StubGit: GitInspecting {
    var clean = true
    var onBranch = true
    var unpushed = UnpushedState.commits(0)
    var trackedFolders: Set<String> = []
    func unpushedState(at url: URL) -> UnpushedState { unpushed }
    func isClean(at url: URL) -> Bool { clean }
    func isOnBranch(at url: URL) -> Bool { onBranch }
    func mainRepository(ofWorktree url: URL) -> URL? { GitInspector().mainRepository(ofWorktree: url) }
    func hasTrackedFiles(in relativePath: String, at repoURL: URL) -> Bool { trackedFolders.contains(relativePath) }
}

final class OllamaAnalyzerTests: XCTestCase {
    private func manifest(_ digests: [String]) -> String {
        let layers = digests.dropFirst().map { "{\"digest\":\"\($0)\",\"size\":1}" }.joined(separator: ",")
        return "{\"config\":{\"digest\":\"\(digests[0])\"},\"layers\":[\(layers)]}"
    }

    func testSharedBlobsAreNotCountedAndOrphansAreReported() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".ollama/models")
        let m = root.appendingPathComponent("manifests/registry.ollama.ai/library")

        try putText(manifest(["sha256:aa", "sha256:bb", "sha256:cc"]), m.appendingPathComponent("alpha/latest"))
        try putText(manifest(["sha256:aa", "sha256:bb", "sha256:dd"]), m.appendingPathComponent("beta/7b"))
        try put(100, root.appendingPathComponent("blobs/sha256-aa"))   // shared config
        try put(5_000, root.appendingPathComponent("blobs/sha256-bb")) // shared weights
        try put(300, root.appendingPathComponent("blobs/sha256-cc"))   // only alpha
        try put(400, root.appendingPathComponent("blobs/sha256-dd"))   // only beta
        try put(900, root.appendingPathComponent("blobs/sha256-ee-partial")) // referenced by nobody

        let result = OllamaAnalyzer().analyze(
            rule: rule("ollama.models", analyzer: "ollama", tool: "Ollama"), root: root,
            context: AnalyzerContext(home: home)
        )
        let byTitle = Dictionary(uniqueKeysWithValues: result.map { ($0.title, $0) })

        XCTAssertEqual(byTitle["alpha:latest"]?.reclaimableBytes, 300)
        XCTAssertEqual(byTitle["beta:7b"]?.reclaimableBytes, 400)
        XCTAssertTrue(byTitle["alpha:latest"]?.prefersCommand ?? false)
        guard case .command(let spec)? = byTitle["alpha:latest"]?.methods.first else { return XCTFail("expected ollama rm") }
        XCTAssertEqual(spec.command, ["ollama", "rm", "alpha:latest"])

        let unused = result.first { $0.reason == .unusedBlob }
        XCTAssertEqual(unused?.reclaimableBytes, 900)
        XCTAssertEqual(unused?.tier, .safe)
    }

    func testTagsPointingAtTheSameDataAreOneCandidate() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".ollama/models")
        let m = root.appendingPathComponent("manifests/registry.ollama.ai/library/qwen")
        try putText(manifest(["sha256:aa", "sha256:bb"]), m.appendingPathComponent("latest"))
        try putText(manifest(["sha256:aa", "sha256:bb"]), m.appendingPathComponent("7b"))
        try put(100, root.appendingPathComponent("blobs/sha256-aa"))
        try put(4_000, root.appendingPathComponent("blobs/sha256-bb"))

        let result = OllamaAnalyzer().analyze(rule: rule("o", analyzer: "ollama"), root: root, context: AnalyzerContext(home: home))
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].reclaimableBytes, 4_100)
        XCTAssertEqual(result[0].title, "qwen:7b, qwen:latest")
        guard case .command(let spec)? = result[0].methods.first else { return XCTFail("expected ollama rm") }
        XCTAssertEqual(spec.command, ["ollama", "rm", "qwen:7b", "qwen:latest"])
    }

    func testCraftedDigestCannotEscapeBlobsAndFailedParseSuppressesOrphans() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".ollama/models")
        let m = root.appendingPathComponent("manifests/registry.ollama.ai/library")
        try putText(manifest(["sha256:aa", "sha256:../../../victim"]), m.appendingPathComponent("evil/latest"))
        try put(50, root.appendingPathComponent("blobs/sha256-aa"))
        try putText("not json", m.appendingPathComponent("broken/latest"))
        try put(700, root.appendingPathComponent("blobs/sha256-zz"))

        let result = OllamaAnalyzer().analyze(rule: rule("o", analyzer: "ollama"), root: root, context: AnalyzerContext(home: home))
        XCTAssertFalse(result.contains { $0.urls.contains { $0.path.contains("victim") } })
        XCTAssertFalse(result.contains { $0.reason == .unusedBlob }, "a manifest we could not read makes 'unreferenced' unreliable")
    }

    func testDigestAndNameParsing() {
        XCTAssertEqual(OllamaAnalyzer.blobName(forDigest: "sha256:ab12"), "sha256-ab12")
        XCTAssertNil(OllamaAnalyzer.blobName(forDigest: "sha256:../x"))
        XCTAssertNil(OllamaAnalyzer.blobName(forDigest: "md5:ab"))
        XCTAssertEqual(OllamaAnalyzer.displayName(from: ["registry.ollama.ai", "library", "qwen2.5-coder", "7b"]), "qwen2.5-coder:7b")
        XCTAssertEqual(OllamaAnalyzer.displayName(from: ["registry.ollama.ai", "someone", "model", "latest"]), "someone/model:latest")
        XCTAssertEqual(OllamaAnalyzer.displayName(from: ["hf.co", "org", "repo", "q4"]), "hf.co/org/repo:q4")
    }
}

final class HuggingFaceAnalyzerTests: XCTestCase {
    func testStaleRevisionsAreSplitFromTheRepo() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let hub = home.appendingPathComponent(".cache/huggingface/hub")
        let repo = hub.appendingPathComponent("models--org--repo")

        try put(1_000, repo.appendingPathComponent("blobs/shared"))
        try put(2_000, repo.appendingPathComponent("blobs/newonly"))
        try put(3_000, repo.appendingPathComponent("blobs/oldonly"))
        try putText("current\n", repo.appendingPathComponent("refs/main"))
        let fm = FileManager.default
        for (snap, blobs) in [("current", ["shared", "newonly"]), ("previous", ["shared", "oldonly"])] {
            for blob in blobs {
                let link = repo.appendingPathComponent("snapshots/\(snap)/\(blob).bin")
                try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../blobs/\(blob)")
            }
        }

        let result = HuggingFaceAnalyzer().analyze(
            rule: rule("hf", analyzer: "huggingface", tool: "Hugging Face", tier: .redownloadable),
            root: hub, context: AnalyzerContext(home: home)
        )

        let stale = try XCTUnwrap(result.first { $0.reason == .staleRevision })
        XCTAssertEqual(stale.reclaimableBytes, 3_000, "only the blob unique to the old revision")
        XCTAssertEqual(stale.tier, .safe)
        let whole = try XCTUnwrap(result.first { $0.reason == .model })
        XCTAssertEqual(whole.title, "org/repo")
        XCTAssertGreaterThanOrEqual(whole.reclaimableBytes, 3_000)
    }

    func testNoRefsMeansNoStaleClaims() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let hub = home.appendingPathComponent("hub")
        let repo = hub.appendingPathComponent("models--a--b")
        try put(500, repo.appendingPathComponent("blobs/x"))
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("snapshots/abc"), withIntermediateDirectories: true)

        let result = HuggingFaceAnalyzer().analyze(rule: rule("hf", analyzer: "huggingface"), root: hub, context: AnalyzerContext(home: home))
        XCTAssertFalse(result.contains { $0.reason == .staleRevision })
    }
}

final class OrphanAnalyzerTests: XCTestCase {
    func testWorkspaceStorageOnlyFlagsMissingFoldersUnderHome() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent("storage")
        let alive = home.appendingPathComponent("alive")
        try FileManager.default.createDirectory(at: alive, withIntermediateDirectories: true)

        func workspace(_ name: String, folder: String) throws {
            try putText("{\"folder\":\"\(folder)\"}", root.appendingPathComponent("\(name)/workspace.json"))
            try put(100, root.appendingPathComponent("\(name)/state.vscdb"))
        }
        try workspace("gone", folder: "file://" + home.path + "/deleted-project")
        try workspace("alive", folder: "file://" + alive.path)
        try workspace("external", folder: "file:///Volumes/Unplugged/project")

        let result = WorkspaceStorageAnalyzer().analyze(rule: rule("w", analyzer: "workspace-storage"), root: root, context: AnalyzerContext(home: home))
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.urls.first?.lastPathComponent, "gone")
        XCTAssertEqual(result.first?.reason, .orphanData)
        XCTAssertEqual(result.first?.tier, .caution, "workspace storage holds chat history")
    }

    func testClaudeProjectsLabelOrphanOnlyWhenRecordedCwdMatchesFolderName() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".claude/projects")
        let gone = home.appendingPathComponent("old.project").path
        let alive = home.appendingPathComponent("live-project")
        try FileManager.default.createDirectory(at: alive, withIntermediateDirectories: true)

        func project(cwd: String, folder: String) throws {
            try putText("{\"type\":\"user\",\"cwd\":\"\(cwd)\"}\n", root.appendingPathComponent("\(folder)/s.jsonl"))
        }
        try project(cwd: gone, folder: ClaudeProjectsAnalyzer.encode(gone))
        try project(cwd: alive.path, folder: ClaudeProjectsAnalyzer.encode(alive.path))
        // cwd was a subfolder that no longer exists, but the project root (folder name) is not that cwd.
        try project(cwd: alive.path + "/deleted-sub", folder: ClaudeProjectsAnalyzer.encode(alive.path) + "-x")
        try put(10, root.appendingPathComponent("no-log/data.bin"))

        let r = rule("c", analyzer: "claude-projects", tier: .caution)
        let result = ClaudeProjectsAnalyzer().analyze(rule: r, root: root, context: AnalyzerContext(home: home))
        let byFolder = Dictionary(uniqueKeysWithValues: result.map { ($0.url.deletingLastPathComponent().lastPathComponent, $0) })

        XCTAssertEqual(byFolder[ClaudeProjectsAnalyzer.encode(gone)]?.tier, .caution)
        XCTAssertEqual(byFolder[ClaudeProjectsAnalyzer.encode(gone)]?.reason, .orphanData)
        XCTAssertEqual(byFolder[ClaudeProjectsAnalyzer.encode(alive.path)]?.tier, .caution)
        XCTAssertEqual(byFolder[ClaudeProjectsAnalyzer.encode(alive.path) + "-x"]?.tier, .caution)
        XCTAssertEqual(byFolder["no-log"]?.tier, .caution)
    }

    func testClaudeProjectsAlwaysExcludesMemoryDirectory() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".claude/projects")
        let gone = home.appendingPathComponent("deleted-proj").path
        let goneFolder = root.appendingPathComponent(ClaudeProjectsAnalyzer.encode(gone))
        let memoryOnlyFolder = root.appendingPathComponent("-Users-only-memory")

        try putText("{\"type\":\"user\",\"cwd\":\"\(gone)\"}\n", goneFolder.appendingPathComponent("session.jsonl"))
        try put(65_536, goneFolder.appendingPathComponent("memory/MEMORY.md"))
        try put(65_536, memoryOnlyFolder.appendingPathComponent("memory/MEMORY.md"))

        let r = rule("c", analyzer: "claude-projects", tier: .caution)
        let result = ClaudeProjectsAnalyzer().analyze(rule: r, root: root, context: AnalyzerContext(home: home))

        // Only the project with non-memory items produces a candidate; memory-only project is skipped.
        XCTAssertEqual(result.count, 1)
        let candidate = try XCTUnwrap(result.first)
        XCTAssertEqual(candidate.urls.map(\.lastPathComponent), ["session.jsonl"])
        XCTAssertFalse(candidate.urls.contains { $0.lastPathComponent == "memory" || $0.path.contains("/memory/") })
        XCTAssertFalse(candidate.urls.contains { $0.standardizedFileURL == goneFolder.standardizedFileURL })
        XCTAssertLessThan(candidate.reclaimableBytes, 65_536, "memory/ size must not be counted")

        // Safety guard also blocks memory/ directly even when projects root is allowed.
        let guarder = AICacheSafetyGuard(home: home, allowedRoots: [root])
        XCTAssertFalse(guarder.canDelete(goneFolder.appendingPathComponent("memory")))
        XCTAssertFalse(guarder.canDelete(goneFolder.appendingPathComponent("memory/MEMORY.md")))
        XCTAssertTrue(guarder.canDelete(goneFolder.appendingPathComponent("session.jsonl")))
    }

    func testCwdExtraction() {
        let data = Data(#"{"a":1,"cwd":"/Users/x/My \"Proj\"","b":{"cwd":"/tmp/y"}}"#.utf8)
        XCTAssertEqual(AnalyzerSupport.cwds(in: data), ["/Users/x/My \"Proj\"", "/tmp/y"])
        XCTAssertEqual(ClaudeProjectsAnalyzer.encode("/Users/a/.t3/b"), "-Users-a--t3-b")
    }
}

final class WorktreeAnalyzerTests: XCTestCase {
    private func makeWorktree(in home: URL) throws -> (main: URL, worktree: URL) {
        let main = home.appendingPathComponent("Projects/app")
        try FileManager.default.createDirectory(at: main.appendingPathComponent(".git/worktrees/wt1"), withIntermediateDirectories: true)
        let worktree = home.appendingPathComponent(".t3/worktrees/app/wt1")
        try putText("gitdir: \(main.path)/.git/worktrees/wt1\n", worktree.appendingPathComponent(".git"))
        try put(2_000, worktree.appendingPathComponent("src/file.swift"))
        return (main, worktree)
    }

    private func analyze(_ home: URL, git: StubGit, daysLater: Double) -> [CleanupCandidate] {
        let root = home.appendingPathComponent(".t3/worktrees")
        let context = AnalyzerContext(home: home, git: git, now: Date().addingTimeInterval(daysLater * 86_400))
        return StaleWorktreeAnalyzer().analyze(rule: rule("t3", analyzer: "stale-worktrees"), root: root, context: context)
    }

    func testIdleCleanWorktreeOnABranchGetsAGitRemoveCommand() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let (main, worktree) = try makeWorktree(in: home)

        let result = analyze(home, git: StubGit(), daysLater: 60)
        XCTAssertEqual(result.count, 1)
        let candidate = try XCTUnwrap(result.first)
        XCTAssertEqual(candidate.reason, .staleWorktree)
        XCTAssertEqual(candidate.urls.map(\.path), [worktree.path])
        guard case .command(let spec)? = candidate.methods.first else { return XCTFail("expected a command") }
        XCTAssertEqual(spec.command, ["git", "-C", main.path, "worktree", "remove", worktree.path])
        XCTAssertFalse(candidate.methods.contains(.trash), "never fall back to deleting a worktree directory")
    }

    func testUnpushedStateIsShownButNeverExcludes() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try makeWorktree(in: home)

        for (state, expected) in [
            (UnpushedState.commits(3), "未プッシュ 3 件"),
            (.noUpstream, "upstream なし"),
            (.commits(0), "未プッシュなし"),
        ] {
            let result = analyze(home, git: StubGit(unpushed: state), daysLater: 60)
            XCTAssertEqual(result.count, 1, "\(state) must not remove the candidate")
            XCTAssertTrue(result[0].detail.contains(expected), result[0].detail)
        }
    }

    func testRecentOrDetachedWorktreesAreSkippedAndDirtyShowsReason() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try makeWorktree(in: home)

        XCTAssertTrue(analyze(home, git: StubGit(), daysLater: 1).isEmpty, "recent")
        XCTAssertTrue(analyze(home, git: StubGit(onBranch: false), daysLater: 60).isEmpty, "detached HEAD")

        let dirty = analyze(home, git: StubGit(clean: false), daysLater: 60)
        XCTAssertEqual(dirty.count, 1)
        XCTAssertTrue(dirty[0].methods.isEmpty, "dirty worktree must not be removable")
        XCTAssertEqual(dirty[0].tier, .caution)
        XCTAssertTrue(dirty[0].detail.contains("未コミットの変更があるため整理できません"), dirty[0].detail)
        XCTAssertTrue(SuggestionEngine.make(dirty, staleDays: 90, running: .empty).isEmpty)
    }

    func testPlainClonesAreNeverTouched() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try put(2_000, home.appendingPathComponent(".t3/worktrees/clone/.git/HEAD"))
        XCTAssertTrue(analyze(home, git: StubGit(), daysLater: 60).isEmpty)
    }

    func testRealGitInspector() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else { throw XCTSkip("git not available") }
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", home.path, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + args
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        }
        try git(["init", "-q", "-b", "main"])
        try putText("a", home.appendingPathComponent("a.txt"))
        try git(["add", "."])
        try git(["commit", "-q", "-m", "init"])

        let inspector = GitInspector()
        XCTAssertTrue(inspector.isClean(at: home))
        XCTAssertTrue(inspector.isOnBranch(at: home))
        XCTAssertEqual(inspector.unpushedState(at: home), .noUpstream)
        XCTAssertTrue(inspector.hasTrackedFiles(in: "a.txt", at: home))
        XCTAssertFalse(inspector.hasTrackedFiles(in: "node_modules", at: home))

        let remote = try tempHome().appendingPathComponent("remote.git")
        defer { try? FileManager.default.removeItem(at: remote.deletingLastPathComponent()) }
        try git(["init", "-q", "--bare", remote.path])
        try git(["remote", "add", "origin", remote.path])
        try git(["push", "-q", "-u", "origin", "main"])
        inspector.clearCache()
        XCTAssertEqual(inspector.unpushedState(at: home), .commits(0))

        try putText("c", home.appendingPathComponent("c.txt"))
        try git(["add", "c.txt"])
        try git(["commit", "-q", "-m", "second"])
        inspector.clearCache()
        XCTAssertEqual(inspector.unpushedState(at: home), .commits(1))

        try putText("b", home.appendingPathComponent("untracked.txt"))
        inspector.clearCache()
        XCTAssertFalse(inspector.isClean(at: home), "untracked files count as work")
        try git(["checkout", "-q", "--detach"])
        inspector.clearCache()
        XCTAssertFalse(inspector.isOnBranch(at: home))
    }
}

final class DevArtifactAnalyzerTests: XCTestCase {
    func testOnlyIdleRebuildableLargeFoldersAreReported() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let projects = home.appendingPathComponent("Projects")

        func project(_ name: String, lockfile: Bool, megabytes: Int) throws {
            let dir = projects.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
            if lockfile { try putText("{}", dir.appendingPathComponent("package-lock.json")) }
            try put(megabytes * 1_048_576, dir.appendingPathComponent("node_modules/pkg/big.bin"))
        }
        try project("rebuildable", lockfile: true, megabytes: 21)
        try project("no-lockfile", lockfile: false, megabytes: 21)
        try project("tiny", lockfile: true, megabytes: 1)

        let context = AnalyzerContext(home: home, now: Date().addingTimeInterval(60 * 86_400))
        let result = DevArtifactAnalyzer().analyze(projectRoots: [projects], context: context)
        XCTAssertEqual(result.map(\.title), ["rebuildable / node_modules"])
        XCTAssertEqual(result.first?.reason, .devArtifact)

        let recent = DevArtifactAnalyzer().analyze(projectRoots: [projects], context: AnalyzerContext(home: home))
        XCTAssertTrue(recent.isEmpty, "recently touched projects are left alone")
    }

    func testTrackedArtifactsAreNonRemovableAndDetectsSwiftBuildAndPods() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let projects = home.appendingPathComponent("Projects")

        let swiftPkg = projects.appendingPathComponent("SwiftApp")
        try FileManager.default.createDirectory(at: swiftPkg.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try putText("// swift-tools-version: 5.9", swiftPkg.appendingPathComponent("Package.swift"))
        try put(21 * 1_048_576, swiftPkg.appendingPathComponent(".build/debug/app.bin"))

        let iosApp = projects.appendingPathComponent("iOSApp")
        try FileManager.default.createDirectory(at: iosApp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try putText("PODS:", iosApp.appendingPathComponent("Podfile.lock"))
        try put(21 * 1_048_576, iosApp.appendingPathComponent("Pods/Lib/big.bin"))

        let trackedApp = projects.appendingPathComponent("TrackedApp")
        try FileManager.default.createDirectory(at: trackedApp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try putText("{}", trackedApp.appendingPathComponent("package-lock.json"))
        try put(21 * 1_048_576, trackedApp.appendingPathComponent("node_modules/pkg/big.bin"))

        let git = StubGit(trackedFolders: ["node_modules"])
        let context = AnalyzerContext(home: home, git: git, now: Date().addingTimeInterval(60 * 86_400))
        let result = DevArtifactAnalyzer().analyze(projectRoots: [projects], context: context)
        let byTitle = Dictionary(uniqueKeysWithValues: result.map { ($0.title, $0) })

        XCTAssertEqual(byTitle["SwiftApp / .build"]?.methods, [.trash])
        XCTAssertEqual(byTitle["iOSApp / Pods"]?.methods, [.trash])

        let tracked = try XCTUnwrap(byTitle["TrackedApp / node_modules"])
        XCTAssertTrue(tracked.methods.isEmpty, "git-tracked artifact must not have cleanup methods")
        XCTAssertEqual(tracked.tier, .caution)
        XCTAssertTrue(tracked.detail.contains("要確認"))
        XCTAssertTrue(SuggestionEngine.make([tracked], staleDays: 90, running: .empty).isEmpty)
    }
}

final class ProjectRootSuggesterTests: XCTestCase {
    func testSuggestsParentsOfProjectsAIToolsWorkedIn() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let projects = home.appendingPathComponent("Dev")
        let a = projects.appendingPathComponent("a"), b = projects.appendingPathComponent("b")
        let c = home.appendingPathComponent("loose")
        for dir in [a, b, c] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

        try putText("{\"cwd\":\"\(a.path)\"}\n", home.appendingPathComponent(".claude/projects/\(ClaudeProjectsAnalyzer.encode(a.path))/s.jsonl"))
        try putText("{\"payload\":{\"cwd\":\"\(b.path)\"}}\n", home.appendingPathComponent(".codex/sessions/2026/01/01/rollout.jsonl"))
        try putText("{\"folder\":\"file://\(c.path)\"}", home.appendingPathComponent("Library/Application Support/Cursor/User/workspaceStorage/h/workspace.json"))
        try putText("{\"cwd\":\"/Users/someone-else/x\"}\n", home.appendingPathComponent(".codex/sessions/2026/01/02/other.jsonl"))

        let suggestions = ProjectRootSuggester(home: home).suggest()
        XCTAssertEqual(suggestions.first, ProjectRootSuggestion(path: projects.path, projectCount: 2))
        XCTAssertTrue(suggestions.contains(ProjectRootSuggestion(path: c.path, projectCount: 1)), "a project directly in $HOME is proposed as itself")
        XCTAssertFalse(suggestions.contains { $0.path == home.path })
    }
}

final class SuggestionEngineTests: XCTestCase {
    private func cand(_ id: String, _ reason: CandidateReason, tier: SafetyTier, bytes: Int64, daysOld: Int = 0, host: ToolProcessMatcher? = nil) -> CleanupCandidate {
        CleanupCandidate(
            id: id, ruleID: "r", toolName: "T", title: id, detail: "", category: .devRuntime, tier: tier,
            urls: [URL(fileURLWithPath: "/tmp/\(id)")], reclaimableBytes: bytes,
            lastUsed: Date().addingTimeInterval(-Double(daysOld) * 86_400), methods: [.trash], hostProcess: host, reason: reason
        )
    }

    func testGroupsSortsAndCapsAtFourCards() {
        let candidates = [
            cand("o1", .orphanData, tier: .safe, bytes: 800),
            cand("o2", .orphanData, tier: .safe, bytes: 200),
            cand("w", .staleWorktree, tier: .redownloadable, bytes: 5_000),
            cand("m-old", .model, tier: .redownloadable, bytes: 9_000, daysOld: 120),
            cand("m-new", .model, tier: .redownloadable, bytes: 9_000, daysOld: 3),
            cand("c", .cache, tier: .safe, bytes: 400),
            cand("d", .devArtifact, tier: .redownloadable, bytes: 100),
            cand("u", .unusedBlob, tier: .safe, bytes: 50),
        ]
        let result = SuggestionEngine.make(candidates, staleDays: 90, running: .empty)

        XCTAssertEqual(result.count, 4)
        XCTAssertEqual(result.map(\.id), ["stale-models", "worktree", "orphan", "safe-caches"])
        XCTAssertEqual(result.first(where: { $0.id == "orphan" })?.totalBytes, 1_000)
        XCTAssertFalse(result.flatMap(\.candidates).contains { $0.id == "m-new" }, "recently updated models are not suggested")
    }

    func testRunningToolsAreExcluded() {
        let running = RunningSnapshot(bundleIDs: [], processNames: ["Cursor"])
        let candidates = [cand("c", .cache, tier: .safe, bytes: 10, host: ToolProcessMatcher(names: ["cursor"]))]
        XCTAssertTrue(SuggestionEngine.make(candidates, staleDays: 90, running: running).isEmpty)
    }
}

@MainActor
final class PreferencesAndScannerTests: XCTestCase {
    func testPreferencesPersistAndDefault() {
        let suite = "sukima-prefs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = FukuroPreferences(defaults: defaults)
        XCTAssertEqual(prefs.staleDays, 90)
        XCTAssertTrue(prefs.projectRoots.isEmpty)
        XCTAssertFalse(prefs.notificationsEnabled)
        XCTAssertFalse(prefs.autoCleanEnabled)
        prefs.staleDays = 30
        prefs.projectRoots = ["/Users/x/Dev"]
        prefs.disabledRuleIDs = ["a"]

        let reloaded = FukuroPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.staleDays, 30)
        XCTAssertEqual(reloaded.projectRoots, ["/Users/x/Dev"])
        XCTAssertEqual(reloaded.disabledRuleIDs, ["a"])
    }

    func testScannerRunsAnalyzerRulesAndDevArtifacts() async throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let storage = home.appendingPathComponent("Library/Application Support/Cursor/User/workspaceStorage")
        try putText("{\"folder\":\"file://\(home.path)/gone\"}", storage.appendingPathComponent("h/workspace.json"))
        try put(100, storage.appendingPathComponent("h/state"))

        var analyzerRule = rule("cursor.workspaces", analyzer: "workspace-storage", tool: "Cursor")
        analyzerRule = CleanupRule(
            id: analyzerRule.id, tool: "Cursor", title: nil, detail: nil, category: .aiApp,
            paths: ["~/Library/Application Support/Cursor/User/workspaceStorage"], tier: .safe,
            granularity: .analyzer, methods: [], process: nil, disabled: nil, verified: nil, analyzer: "workspace-storage"
        )

        var found: [CleanupCandidate] = []
        for await c in AICacheScanner(home: home, rules: [analyzerRule]).scan() { found.append(c) }
        XCTAssertEqual(found.map(\.reason), [.orphanData])
    }
}
