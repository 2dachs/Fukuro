import Foundation

struct UnknownCacheItem: Identifiable, Equatable, Codable, Sendable {
    let url: URL
    let name: String
    let parentLabel: String
    let bytes: Int64
    let lastModified: Date?

    var id: String { url.standardizedFileURL.path }
}

/// Measuring every unclassified cache takes far longer than the rest of a scan, so the result
/// is saved and reused for a day.
final class UnknownCacheStore: @unchecked Sendable {
    static let maxAge: TimeInterval = 24 * 3600

    private struct Snapshot: Codable {
        let scannedAt: Date
        let items: [UnknownCacheItem]
    }

    private let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    static func makeDefault(home: URL = AppSupportStorage.defaultHome) -> UnknownCacheStore {
        UnknownCacheStore(fileURL: AppSupportStorage.resolveFileURL(named: AppSupportStorage.unknownCachesFilename, home: home))
    }

    /// Saved results when younger than a day, otherwise `discover()`. Ignored paths, newly added
    /// rules and deleted folders are applied on every read.
    func items(
        rules: [CleanupRule],
        home: URL,
        ignored: Set<String>,
        now: Date = Date(),
        discover: () -> [UnknownCacheItem]
    ) -> [UnknownCacheItem] {
        lock.lock()
        defer { lock.unlock() }

        let all: [UnknownCacheItem]
        if let saved = load(), (0..<Self.maxAge).contains(now.timeIntervalSince(saved.scannedAt)) {
            all = saved.items
        } else {
            all = discover()
            save(Snapshot(scannedAt: now, items: all))
        }

        let covered = rules.flatMap { RulePackLoader.expandedURLs(for: $0, home: home) }
        return all.filter { item in
            !ignored.contains(item.id)
                && FileManager.default.fileExists(atPath: item.url.path)
                && !covered.contains {
                    PathMatching.isSameOrDescendant(item.url, of: $0) || PathMatching.isSameOrDescendant($0, of: item.url)
                }
        }
    }

    private func load() -> Snapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    private func save(_ snapshot: Snapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// Discovers large cache directories not covered by any active rule.
struct UnknownCacheDiscoverer: Sendable {
    static let defaultMinimumBytes: Int64 = 500_000_000

    let home: URL
    let rules: [CleanupRule]
    let ignoredPaths: Set<String>
    let minimumBytes: Int64

    init(
        home: URL,
        rules: [CleanupRule],
        ignoredPaths: Set<String> = [],
        minimumBytes: Int64 = defaultMinimumBytes
    ) {
        self.home = home.standardizedFileURL
        self.rules = rules
        self.ignoredPaths = ignoredPaths
        self.minimumBytes = minimumBytes
    }

    func discover(fileManager: FileManager = .default) -> [UnknownCacheItem] {
        let guardian = AICacheSafetyGuard(home: home)
        let exclusions = ScanExclusions(fileManager: fileManager)
        let coveredRoots = rules.flatMap { RulePackLoader.expandedURLs(for: $0, home: home) }

        var candidates: [(url: URL, name: String, parentLabel: String)] = []

        // 1. ~/Library/Caches/*
        let libraryCaches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        for child in directDirectories(in: libraryCaches, fileManager: fileManager) {
            candidates.append((child, child.lastPathComponent, "~/Library/Caches"))
        }

        // 2. ~/.cache/*
        let dotCache = home.appendingPathComponent(".cache", isDirectory: true)
        for child in directDirectories(in: dotCache, fileManager: fileManager) {
            candidates.append((child, child.lastPathComponent, "~/.cache"))
        }

        // 3. ~/Library/Application Support/*/Cache*
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let cacheSubdirNames = Set(["Cache", "Caches", "Code Cache", "GPUCache"])
        for appDir in directDirectories(in: appSupport, fileManager: fileManager) {
            guard !exclusions.contains(appDir) else { continue }
            for sub in directDirectories(in: appDir, fileManager: fileManager) {
                guard cacheSubdirNames.contains(sub.lastPathComponent) else { continue }
                candidates.append((sub, "\(appDir.lastPathComponent) / \(sub.lastPathComponent)", "Application Support"))
            }
        }

        var seen = Set<String>()
        var pending: [(url: URL, name: String, parentLabel: String)] = []

        for item in candidates {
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
            pending.append((standardized, item.name, item.parentLabel))
        }

        guard !pending.isEmpty else { return [] }

        let lock = NSLock()
        var results: [UnknownCacheItem] = []

        let measureOne: (Int, FileManager) -> Void = { index, workerFM in
            let item = pending[index]
            let measurement = DirectoryMeasurer.measure(item.url, fileManager: workerFM)
            guard measurement.bytes >= minimumBytes else { return }
            let found = UnknownCacheItem(
                url: item.url,
                name: item.name,
                parentLabel: item.parentLabel,
                bytes: measurement.bytes,
                lastModified: measurement.lastModified
            )
            lock.withLock { results.append(found) }
        }

        if pending.count > 1 && fileManager === FileManager.default {
            let workerCount = min(4, pending.count)
            DispatchQueue.concurrentPerform(iterations: workerCount) { workerID in
                let workerFM = FileManager()
                var index = workerID
                while index < pending.count {
                    measureOne(index, workerFM)
                    index += workerCount
                }
            }
        } else {
            for index in pending.indices {
                measureOne(index, fileManager)
            }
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
