import Foundation

struct DirectoryMeasurement: Sendable, Equatable {
    var bytes: Int64
    var fileCount: Int
    var lastModified: Date?
}

enum DirectoryMeasurer {
    /// Allocated size of a file or directory tree. Symlinks are not followed.
    static func measure(_ url: URL, fileManager: FileManager = .default) -> DirectoryMeasurement {
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey,
        ]
        let keySet = Set(keys)
        var result = DirectoryMeasurement(bytes: 0, fileCount: 0, lastModified: nil)

        func add(_ fileURL: URL) {
            guard let values = try? fileURL.resourceValues(forKeys: keySet),
                  values.isRegularFile == true else { return }
            result.bytes += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            result.fileCount += 1
            if let date = values.contentModificationDate,
               result.lastModified.map({ date > $0 }) ?? true {
                result.lastModified = date
            }
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return result }
        if !isDirectory.boolValue {
            add(url)
            return result
        }

        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return result }

        while true {
            let finished: Bool = autoreleasepool {
                for _ in 0..<256 {
                    guard let next = enumerator.nextObject() else { return true }
                    if let fileURL = next as? URL {
                        add(fileURL)
                    }
                }
                return false
            }
            if finished { break }
        }
        return result
    }
}

struct AICacheScanner: Sendable {
    let home: URL
    let rules: [CleanupRule]
    let maxConcurrency: Int
    let projectRoots: [URL]
    let context: AnalyzerContext

    init(
        home: URL,
        rules: [CleanupRule],
        projectRoots: [URL] = [],
        staleDays: Int = 90,
        git: any GitInspecting = GitInspector(),
        running: RunningSnapshot = .empty,
        maxConcurrency: Int = 4
    ) {
        self.home = home.standardizedFileURL
        self.rules = rules
        self.projectRoots = projectRoots.map(\.standardizedFileURL)
        self.context = AnalyzerContext(home: home.standardizedFileURL, staleDays: staleDays, git: git, running: running)
        self.maxConcurrency = max(1, maxConcurrency)
    }

    private enum Job: Sendable {
        case target(Target)
        case analyzer(CleanupRule, URL)
        case devArtifacts
    }

    /// Existing, guard-approved roots of `analyzer` rules.
    func analyzerRoots(fileManager: FileManager = .default) -> [(rule: CleanupRule, root: URL)] {
        let guardian = AICacheSafetyGuard(home: home)
        return rules.filter { $0.granularity == .analyzer }.flatMap { rule in
            RulePackLoader.expandedURLs(for: rule, home: home)
                .filter { fileManager.fileExists(atPath: $0.path) && guardian.isValidTarget($0) }
                .map { (rule, $0) }
        }
    }

    struct Target: Sendable {
        let rule: CleanupRule
        let url: URL
    }

    /// Expands rules to existing, guard-approved, de-duplicated targets (no sizing yet).
    func resolveTargets(fileManager: FileManager = .default) -> [Target] {
        let guardian = AICacheSafetyGuard(home: home)
        var targets: [Target] = []

        for rule in rules {
            for root in RulePackLoader.expandedURLs(for: rule, home: home) {
                guard fileManager.fileExists(atPath: root.path), guardian.isValidTarget(root) else { continue }

                switch rule.granularity {
                case .directory:
                    guard guardian.isValidDeletionTarget(root) else { continue }
                    targets.append(Target(rule: rule, url: root))
                case .analyzer:
                    break
                case .children:
                    let children = (try? fileManager.contentsOfDirectory(
                        at: root,
                        includingPropertiesForKeys: nil,
                        options: []
                    )) ?? []
                    for child in children where child.lastPathComponent != ".DS_Store" {
                        let standardized = child.standardizedFileURL
                        if guardian.isValidDeletionTarget(standardized) {
                            targets.append(Target(rule: rule, url: standardized))
                        }
                    }
                }
            }
        }

        // Drop targets nested inside another target so sizes are never counted twice.
        let sorted = targets.sorted { $0.url.path.count < $1.url.path.count }
        var kept: [Target] = []
        for target in sorted {
            if kept.contains(where: { PathMatching.isSameOrDescendant(target.url, of: $0.url) }) { continue }
            kept.append(target)
        }
        return kept
    }

    func scan() -> AsyncStream<CleanupCandidate> {
        var jobs: [Job] = resolveTargets().map(Job.target)
        jobs += analyzerRoots().map { Job.analyzer($0.rule, $0.root) }
        if !projectRoots.isEmpty { jobs.append(.devArtifacts) }

        let home = self.home
        let limit = maxConcurrency
        let context = self.context
        let projectRoots = self.projectRoots
        let allJobs = jobs

        return AsyncStream { continuation in
            let task = Task {
                await withTaskGroup(of: [CleanupCandidate].self) { group in
                    var iterator = allJobs.makeIterator()
                    var running = 0

                    func addNext() -> Bool {
                        guard let job = iterator.next() else { return false }
                        group.addTask {
                            switch job {
                            case .target(let target):
                                return Self.makeCandidate(target, home: home).map { [$0] } ?? []
                            case .analyzer(let rule, let root):
                                guard let name = rule.analyzer, let analyzer = AnalyzerRegistry.analyzer(named: name) else { return [] }
                                return analyzer.analyze(rule: rule, root: root, context: context)
                            case .devArtifacts:
                                return DevArtifactAnalyzer().analyze(projectRoots: projectRoots, context: context)
                            }
                        }
                        return true
                    }

                    while running < limit, addNext() { running += 1 }

                    while let batch = await group.next() {
                        if Task.isCancelled { break }
                        for candidate in batch where candidate.reclaimableBytes > 0 { continuation.yield(candidate) }
                        _ = addNext()
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static let fileLevelPartialRuleIDs: Set<String> = [
        "codex.archived",
        "codex.images",
        "claude-code.history",
        "gemini.brain",
    ]

    static func makeCandidate(_ target: Target, home: URL) -> CleanupCandidate? {
        let rule = target.rule
        let isChild = rule.granularity == .children

        var units: [CleanupUnit] = []
        var usesBatchTrash = false
        var parentCleanupRoot: URL? = nil
        let urls: [URL]
        let measurement: DirectoryMeasurement

        if Self.fileLevelPartialRuleIDs.contains(rule.id), AnalyzerSupport.isDirectory(target.url) {
            let children = AnalyzerSupport.children(of: target.url).map(\.standardizedFileURL)
            var totalBytes: Int64 = 0
            var totalFiles = 0
            var latest: Date?
            for child in children {
                let m = DirectoryMeasurer.measure(child)
                guard m.bytes > 0 else { continue }
                units.append(CleanupUnit(urls: [child], bytes: m.bytes, lastModified: m.lastModified))
                totalBytes += m.bytes
                totalFiles += m.fileCount
                if let mod = m.lastModified, latest.map({ mod > $0 }) ?? true {
                    latest = mod
                }
            }
            guard totalBytes > 0 else { return nil }
            measurement = DirectoryMeasurement(bytes: totalBytes, fileCount: totalFiles, lastModified: latest)
            urls = units.flatMap(\.urls)
            usesBatchTrash = true
            parentCleanupRoot = target.url
        } else {
            measurement = DirectoryMeasurer.measure(target.url)
            guard measurement.bytes > 0 else { return nil }
            urls = [target.url]
            if rule.category == .localModel {
                units = [CleanupUnit(urls: [target.url], bytes: measurement.bytes, lastModified: measurement.lastModified)]
            }
        }

        let title: String
        if isChild {
            title = HuggingFaceNaming.displayName(for: target.url.lastPathComponent)
        } else {
            let name = target.url.lastPathComponent
            // "Codex / Codex" reads badly; fall back to the rule's description in that case.
            if rule.title == nil, name.caseInsensitiveCompare(rule.tool) == .orderedSame, let detail = rule.detail {
                title = detail
            } else {
                title = rule.title ?? name
            }
        }

        return CleanupCandidate(
            id: rule.id + "|" + target.url.path,
            ruleID: rule.id,
            toolName: rule.tool,
            title: title,
            detail: rule.detail ?? "",
            category: rule.category,
            tier: rule.tier,
            urls: urls,
            reclaimableBytes: measurement.bytes,
            lastUsed: measurement.lastModified,
            methods: rule.cleanupMethods(),
            hostProcess: rule.matcher,
            reason: rule.category == .localModel ? .model : .cache,
            units: units,
            usesBatchTrash: usesBatchTrash,
            parentCleanupRoot: parentCleanupRoot,
            isGuidanceOnly: rule.guidanceOnly == true,
            guidanceCommands: rule.guidanceCommands ?? [],
            isPartialReclaim: rule.partial == true,
            consequence: rule.consequence
        )
    }
}

enum HuggingFaceNaming {
    /// `models--org--repo` -> `org/repo`. Other names are returned unchanged.
    static func displayName(for folderName: String) -> String {
        for prefix in ["models--", "datasets--", "spaces--"] where folderName.hasPrefix(prefix) {
            let rest = folderName.dropFirst(prefix.count)
            return rest.replacingOccurrences(of: "--", with: "/")
        }
        return folderName
    }
}
