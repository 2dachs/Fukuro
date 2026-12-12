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
        var result = DirectoryMeasurement(bytes: 0, fileCount: 0, lastModified: nil)

        func add(_ fileURL: URL) {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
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

        for case let fileURL as URL in enumerator {
            add(fileURL)
        }
        return result
    }
}

struct AICacheScanner: Sendable {
    let home: URL
    let rules: [CleanupRule]
    let maxConcurrency: Int

    init(home: URL, rules: [CleanupRule], maxConcurrency: Int = 4) {
        self.home = home.standardizedFileURL
        self.rules = rules
        self.maxConcurrency = max(1, maxConcurrency)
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
                    targets.append(Target(rule: rule, url: root))
                case .children:
                    let children = (try? fileManager.contentsOfDirectory(
                        at: root,
                        includingPropertiesForKeys: nil,
                        options: []
                    )) ?? []
                    for child in children where child.lastPathComponent != ".DS_Store" {
                        let standardized = child.standardizedFileURL
                        if guardian.isValidTarget(standardized) {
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
        let targets = resolveTargets()
        let home = self.home
        let limit = maxConcurrency

        return AsyncStream { continuation in
            let task = Task {
                await withTaskGroup(of: CleanupCandidate?.self) { group in
                    var iterator = targets.makeIterator()
                    var running = 0

                    func addNext() -> Bool {
                        guard let target = iterator.next() else { return false }
                        group.addTask { Self.makeCandidate(target, home: home) }
                        return true
                    }

                    while running < limit, addNext() { running += 1 }

                    while let candidate = await group.next() {
                        if Task.isCancelled { break }
                        if let candidate { continuation.yield(candidate) }
                        _ = addNext()
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func makeCandidate(_ target: Target, home: URL) -> CleanupCandidate? {
        let measurement = DirectoryMeasurer.measure(target.url)
        guard measurement.bytes > 0 else { return nil }

        let rule = target.rule
        let isChild = rule.granularity == .children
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
            urls: [target.url],
            reclaimableBytes: measurement.bytes,
            lastUsed: measurement.lastModified,
            methods: rule.cleanupMethods(),
            hostProcess: rule.matcher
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
