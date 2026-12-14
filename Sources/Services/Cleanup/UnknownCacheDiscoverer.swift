import Darwin
import Foundation

struct UnknownCacheItem: Identifiable, Equatable, Sendable {
    let url: URL
    let name: String
    let parentLabel: String
    let bytes: Int64
    let lastModified: Date?

    var id: String { url.standardizedFileURL.path }
}

/// Discovers large cache directories not covered by any active rule.
struct UnknownCacheDiscoverer: Sendable {
    static let defaultMinimumBytes: Int64 = 500_000_000
    static let defaultMaxConcurrency: Int = 4
    static let defaultTimeBudget: TimeInterval = 30

    let home: URL
    let rules: [CleanupRule]
    let ignoredPaths: Set<String>
    let minimumBytes: Int64
    let maxConcurrency: Int
    let timeBudget: TimeInterval?

    init(
        home: URL,
        rules: [CleanupRule],
        ignoredPaths: Set<String> = [],
        minimumBytes: Int64 = defaultMinimumBytes,
        maxConcurrency: Int = defaultMaxConcurrency,
        timeBudget: TimeInterval? = defaultTimeBudget
    ) {
        self.home = home.standardizedFileURL
        self.rules = rules
        self.ignoredPaths = ignoredPaths
        self.minimumBytes = minimumBytes
        self.maxConcurrency = max(1, maxConcurrency)
        self.timeBudget = timeBudget
    }

    private struct Candidate: Sendable {
        let url: URL
        let name: String
        let parentLabel: String
    }

    func discover(fileManager: FileManager = .default) -> [UnknownCacheItem] {
        let guardian = AICacheSafetyGuard(home: home)
        let exclusions = ScanExclusions(fileManager: fileManager)
        let coveredRoots = rules.flatMap { RulePackLoader.expandedURLs(for: $0, home: home) }

        var rawCandidates: [Candidate] = []

        // 1. ~/Library/Caches/*
        let libraryCaches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        for child in directDirectories(in: libraryCaches, fileManager: fileManager) {
            rawCandidates.append(Candidate(url: child, name: child.lastPathComponent, parentLabel: "~/Library/Caches"))
        }

        // 2. ~/.cache/*
        let dotCache = home.appendingPathComponent(".cache", isDirectory: true)
        for child in directDirectories(in: dotCache, fileManager: fileManager) {
            rawCandidates.append(Candidate(url: child, name: child.lastPathComponent, parentLabel: "~/.cache"))
        }

        // 3. ~/Library/Application Support/*/Cache*
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let cacheSubdirNames = Set(["Cache", "Caches", "Code Cache", "GPUCache"])
        for appDir in directDirectories(in: appSupport, fileManager: fileManager) {
            guard !exclusions.contains(appDir) else { continue }
            for sub in directDirectories(in: appDir, fileManager: fileManager) {
                guard cacheSubdirNames.contains(sub.lastPathComponent) else { continue }
                rawCandidates.append(Candidate(
                    url: sub,
                    name: "\(appDir.lastPathComponent) / \(sub.lastPathComponent)",
                    parentLabel: "Application Support"
                ))
            }
        }

        var seen = Set<String>()
        var candidates: [Candidate] = []
        for item in rawCandidates {
            let standardized = item.url.standardizedFileURL
            let path = standardized.path
            guard seen.insert(path).inserted else { continue }
            guard !ignoredPaths.contains(path) else { continue }
            guard guardian.isValidTarget(standardized), !exclusions.contains(standardized) else { continue }

            let isCovered = coveredRoots.contains { covered in
                PathMatching.isSameOrDescendant(standardized, of: covered)
                    || PathMatching.isSameOrDescendant(covered, of: standardized)
            }
            guard !isCovered else { continue }

            candidates.append(Candidate(url: standardized, name: item.name, parentLabel: item.parentLabel))
        }

        guard !candidates.isEmpty else { return [] }

        let deadline = timeBudget.map { CFAbsoluteTimeGetCurrent() + max(0, $0) }
        let workerCount = maxConcurrency
        let minBytes = self.minimumBytes

        if workerCount == 1 {
            var results: [UnknownCacheItem] = []
            for item in candidates {
                if let deadline, CFAbsoluteTimeGetCurrent() >= deadline { break }
                guard let measurement = DirectoryMeasurer.measure(item.url, deadline: deadline) else { break }
                guard measurement.bytes >= minBytes else { continue }
                results.append(UnknownCacheItem(
                    url: item.url,
                    name: item.name,
                    parentLabel: item.parentLabel,
                    bytes: measurement.bytes,
                    lastModified: measurement.lastModified
                ))
            }
            return results.sorted { $0.bytes > $1.bytes }
        }

        struct WorkItem {
            let candidateIndex: Int
            let path: String
            let rootDev: dev_t
        }

        struct CandidateAccumulator {
            var bytes: Int64 = 0
            var maxMtime: TimeInterval?
            var remainingDirs: Int = 0
        }

        var initialWork: [WorkItem] = []
        var accumulators = Array(repeating: CandidateAccumulator(), count: candidates.count)
        for (index, item) in candidates.enumerated() {
            var st = stat()
            guard lstat(item.url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            initialWork.append(WorkItem(candidateIndex: index, path: item.url.path, rootDev: st.st_dev))
            accumulators[index].remainingDirs = 1
        }
        guard !initialWork.isEmpty else { return [] }

        final class SharedState: @unchecked Sendable {
            let condition = NSCondition()
            var queue: [WorkItem]
            var inFlight: Int
            var accumulators: [CandidateAccumulator]
            var timedOut = false

            init(queue: [WorkItem], accumulators: [CandidateAccumulator]) {
                self.queue = queue
                self.inFlight = queue.count
                self.accumulators = accumulators
            }
        }

        let state = SharedState(queue: initialWork, accumulators: accumulators)

        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            let bufferSize = 64 * 1024
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
            defer { buffer.deallocate() }

            while true {
                state.condition.lock()
                while state.queue.isEmpty && state.inFlight > 0 && !state.timedOut {
                    state.condition.wait()
                }
                if state.timedOut || state.inFlight == 0 {
                    state.condition.unlock()
                    break
                }
                let work = state.queue.removeLast()
                state.condition.unlock()

                guard let scan = DirectoryMeasurer.scanSingleDirectory(
                    path: work.path,
                    rootDev: work.rootDev,
                    buffer: buffer,
                    bufferSize: bufferSize,
                    deadline: deadline
                ) else {
                    state.condition.lock()
                    state.timedOut = true
                    state.condition.broadcast()
                    state.condition.unlock()
                    break
                }

                state.condition.lock()
                state.accumulators[work.candidateIndex].bytes += scan.bytes
                if let mtime = scan.maxMtime,
                   state.accumulators[work.candidateIndex].maxMtime.map({ mtime > $0 }) ?? true {
                    state.accumulators[work.candidateIndex].maxMtime = mtime
                }
                let added = scan.subdirectories.count
                if added > 0 {
                    for sub in scan.subdirectories {
                        state.queue.append(WorkItem(
                            candidateIndex: work.candidateIndex,
                            path: sub,
                            rootDev: work.rootDev
                        ))
                    }
                    state.accumulators[work.candidateIndex].remainingDirs += added - 1
                    state.inFlight += added - 1
                    state.condition.broadcast()
                } else {
                    state.accumulators[work.candidateIndex].remainingDirs -= 1
                    state.inFlight -= 1
                    if state.inFlight == 0 {
                        state.condition.broadcast()
                    }
                }
                state.condition.unlock()
            }
        }

        var results: [UnknownCacheItem] = []
        for (index, item) in candidates.enumerated() {
            let acc = state.accumulators[index]
            // Skip candidates that were interrupted before all of their subdirectories finished.
            guard acc.remainingDirs == 0, acc.bytes >= minBytes else { continue }
            results.append(UnknownCacheItem(
                url: item.url,
                name: item.name,
                parentLabel: item.parentLabel,
                bytes: acc.bytes,
                lastModified: acc.maxMtime.map { Date(timeIntervalSince1970: $0) }
            ))
        }
        return results.sorted { $0.bytes > $1.bytes }
    }

    private func directDirectories(in root: URL, fileManager: FileManager) -> [URL] {
        guard let children = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return [] }

        return children.filter { url in
            guard url.lastPathComponent != ".DS_Store" else { return false }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
    }
}
