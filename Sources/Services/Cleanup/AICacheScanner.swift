import Darwin
import Foundation

struct DirectoryMeasurement: Sendable, Equatable {
    var bytes: Int64
    var fileCount: Int
    var lastModified: Date?
}

enum DirectoryMeasurer {
    /// Allocated size of a file or directory tree. Symlinks are not followed.
    static func measure(_ url: URL, fileManager: FileManager = .default) -> DirectoryMeasurement {
        measure(url, deadline: nil) ?? DirectoryMeasurement(bytes: 0, fileCount: 0, lastModified: nil)
    }

    /// Allocated size of a file or directory tree with an optional wall-clock deadline
    /// (`CFAbsoluteTime`). Returns `nil` if the deadline is reached before completion.
    /// Symlinks are not followed and other filesystems are not crossed.
    static func measure(_ url: URL, deadline: CFAbsoluteTime?) -> DirectoryMeasurement? {
        if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return nil }

        let path = url.path
        var rootStat = stat()
        guard lstat(path, &rootStat) == 0 else {
            return DirectoryMeasurement(bytes: 0, fileCount: 0, lastModified: nil)
        }

        let fileType = rootStat.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return DirectoryMeasurement(bytes: 0, fileCount: 0, lastModified: nil)
        }
        if fileType == S_IFREG {
            let mtime = timestamp(from: rootStat.st_mtimespec)
            return DirectoryMeasurement(
                bytes: Int64(rootStat.st_blocks) * 512,
                fileCount: 1,
                lastModified: Date(timeIntervalSince1970: mtime)
            )
        }
        guard fileType == S_IFDIR else {
            return DirectoryMeasurement(bytes: 0, fileCount: 0, lastModified: nil)
        }

        let rootDev = rootStat.st_dev
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }

        var totalBytes: Int64 = 0
        var fileCount = 0
        var maxMtime: TimeInterval?

        // Keep directory paths (not open FDs) on the stack so each worker holds at most 1 FD.
        var stack: [String] = [path]

        while let dirPath = stack.popLast() {
            guard let scan = scanSingleDirectory(
                path: dirPath,
                rootDev: rootDev,
                buffer: buffer,
                bufferSize: bufferSize,
                deadline: deadline
            ) else {
                return nil
            }
            totalBytes += scan.bytes
            fileCount += scan.fileCount
            if let mtime = scan.maxMtime, maxMtime.map({ mtime > $0 }) ?? true {
                maxMtime = mtime
            }
            stack.append(contentsOf: scan.subdirectories)
        }

        return DirectoryMeasurement(
            bytes: totalBytes,
            fileCount: fileCount,
            lastModified: maxMtime.map { Date(timeIntervalSince1970: $0) }
        )
    }

    struct SingleDirectoryScan {
        var bytes: Int64
        var fileCount: Int
        var maxMtime: TimeInterval?
        var subdirectories: [String]
    }

    /// Scans direct children of a single directory using `getattrlistbulk` without recursing.
    /// Returns `nil` if the deadline is reached mid-directory.
    static func scanSingleDirectory(
        path: String,
        rootDev: dev_t,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        deadline: CFAbsoluteTime?
    ) -> SingleDirectoryScan? {
        if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { return nil }

        let dirFD = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            return SingleDirectoryScan(bytes: 0, fileCount: 0, maxMtime: nil, subdirectories: [])
        }
        defer { close(dirFD) }

        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0, dirStat.st_dev == rootDev else {
            return SingleDirectoryScan(bytes: 0, fileCount: 0, maxMtime: nil, subdirectories: [])
        }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME)
        attrList.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)

        var totalBytes: Int64 = 0
        var fileCount = 0
        var maxMtime: TimeInterval?
        var subdirectories: [String] = []
        var checked = 0
        let prefix = path.hasSuffix("/") ? path : path + "/"

        while true {
            let count = getattrlistbulk(dirFD, &attrList, buffer, bufferSize, UInt64(FSOPT_NOFOLLOW))
            if count <= 0 { break }

            var cursor = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                checked += 1
                if (checked & 0x3FF) == 0, let deadline, CFAbsoluteTimeGetCurrent() >= deadline {
                    return nil
                }

                let entryLength = Int(cursor.loadUnaligned(as: UInt32.self))
                guard entryLength > 0 else { break }
                let entryStart = cursor
                cursor = cursor.advanced(by: entryLength)

                var field = entryStart.advanced(by: MemoryLayout<UInt32>.size)
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                var namePtr: UnsafePointer<CChar>?
                if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                    let ref = field.loadUnaligned(as: attrreference_t.self)
                    namePtr = field.advanced(by: Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                    field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                }

                var objType: fsobj_type_t = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    objType = field.loadUnaligned(as: fsobj_type_t.self)
                    field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var mtime: TimeInterval?
                if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                    let ts = field.loadUnaligned(as: timespec.self)
                    mtime = timestamp(from: ts)
                    field = field.advanced(by: MemoryLayout<timespec>.size)
                }

                var allocSize: Int64 = 0
                if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
                    allocSize = field.loadUnaligned(as: off_t.self)
                }

                if objType == VREG.rawValue {
                    totalBytes += allocSize
                    fileCount += 1
                    if let mtime, maxMtime.map({ mtime > $0 }) ?? true {
                        maxMtime = mtime
                    }
                } else if objType == VDIR.rawValue, let namePtr {
                    subdirectories.append(prefix + String(cString: namePtr))
                }
            }
        }

        return SingleDirectoryScan(
            bytes: totalBytes,
            fileCount: fileCount,
            maxMtime: maxMtime,
            subdirectories: subdirectories
        )
    }

    private static func timestamp(from ts: timespec) -> TimeInterval {
        TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000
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
        maxConcurrency: Int = 4
    ) {
        self.home = home.standardizedFileURL
        self.rules = rules
        self.projectRoots = projectRoots.map(\.standardizedFileURL)
        self.context = AnalyzerContext(home: home.standardizedFileURL, staleDays: staleDays, git: git)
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
            hostProcess: rule.matcher,
            reason: rule.category == .localModel ? .model : .cache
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
