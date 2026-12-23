import Foundation

struct StagingManifestItem: Codable, Equatable, Sendable {
    let originalPath: String
    let stagedRelativePath: String
    let bytes: Int64
}

struct StagingBatchManifest: Codable, Equatable, Sendable {
    let batchID: String
    let title: String
    let createdAt: Date
    let items: [StagingManifestItem]
}

struct PendingStagingBatch: Identifiable, Equatable, Sendable {
    let directoryURL: URL
    let manifest: StagingBatchManifest?

    var id: String { directoryURL.path }
    var title: String { manifest?.title ?? directoryURL.lastPathComponent }
    /// Items that actually made it into the batch folder (the manifest lists every planned one).
    var stagedItems: [StagingManifestItem] {
        (manifest?.items ?? []).filter {
            FileManager.default.fileExists(atPath: directoryURL.appendingPathComponent($0.stagedRelativePath).path)
        }
    }

    var itemCount: Int { stagedItems.count }
    var totalBytes: Int64 {
        manifest == nil
            ? DirectoryMeasurer.measure(directoryURL).bytes
            : stagedItems.reduce(0) { $0 + $1.bytes }
    }
}

struct StagingFailure: Error, LocalizedError {
    let underlying: String
    /// Set when some files could not be put back and remain in the staging folder.
    let stranded: URL?

    var errorDescription: String? {
        if let stranded {
            return "一部を元に戻せませんでした。\(stranded.path) に残っています。Fukuro を再起動すると復元できます（\(underlying)）"
        }
        return "移動できなかったため、すべて元の場所に戻しました（\(underlying)）"
    }
}

struct StagedBatchResult: Sendable {
    let batchID: String
    let batchDirectory: URL?
    let stagedBytes: Int64
    let stagedCount: Int
    /// URLs on a different volume than `stagingRoot` that must be trashed directly to avoid cross-volume copy.
    let directTrashURLs: [(url: URL, bytes: Int64)]
}

/// Assembles file-level partial cleanup items into a single staging folder under
/// `~/Library/Application Support/Fukuro/staging/` before moving that folder to Trash,
/// preserving relative paths and a `manifest.json` for manual restoration or crash recovery.
/// Crash recovery (`pendingBatches`) also inspects legacy `~/Library/Application Support/Sukima/staging/`.
struct BatchTrashStaging: Sendable {
    let home: URL
    let stagingRoot: URL
    let legacyStagingRoot: URL?

    init(
        home: URL = AppSupportStorage.defaultHome,
        stagingRoot: URL? = nil,
        legacyStagingRoot: URL? = nil
    ) {
        let normalizedHome = home.standardizedFileURL
        self.home = normalizedHome
        let resolvedPrimary = (stagingRoot ?? AppSupportStorage.stagingDirectory(home: normalizedHome)).standardizedFileURL
        self.stagingRoot = resolvedPrimary

        let resolvedLegacy: URL?
        if let legacyStagingRoot {
            resolvedLegacy = legacyStagingRoot.standardizedFileURL
        } else if stagingRoot == nil {
            resolvedLegacy = AppSupportStorage.legacyStagingDirectory(home: normalizedHome).standardizedFileURL
        } else {
            resolvedLegacy = nil
        }
        self.legacyStagingRoot = resolvedLegacy == resolvedPrimary ? nil : resolvedLegacy
    }

    /// Moves `items` into one batch folder. The manifest is written before the first move, so an
    /// interrupted batch can always be restored; if any move fails, everything is put back.
    func stage(
        items: [(url: URL, bytes: Int64)],
        title: String,
        now: Date = Date()
    ) throws -> StagedBatchResult {
        let fm = FileManager.default
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let batchID = Self.makeBatchName(now: now)
        let batchDir = stagingRoot.appendingPathComponent(batchID, isDirectory: true)
        let filesRoot = batchDir.appendingPathComponent("files", isDirectory: true)

        var planned: [(source: URL, item: StagingManifestItem)] = []
        var directTrash: [(url: URL, bytes: Int64)] = []

        for (index, item) in items.enumerated() {
            let source = item.url.standardizedFileURL
            guard fm.fileExists(atPath: source.path) else { continue }

            // Avoid cross-volume copy by sending items on another volume straight to Trash.
            guard Self.isOnSameVolume(source, stagingRoot) else {
                directTrash.append(item)
                continue
            }

            planned.append((source, StagingManifestItem(
                originalPath: source.path,
                stagedRelativePath: "files/" + Self.relativePath(of: source, home: home, fallbackIndex: index),
                bytes: item.bytes
            )))
        }

        guard !planned.isEmpty else {
            return StagedBatchResult(
                batchID: batchID, batchDirectory: nil, stagedBytes: 0, stagedCount: 0, directTrashURLs: directTrash
            )
        }

        do {
            try fm.createDirectory(at: filesRoot, withIntermediateDirectories: true)
            let manifest = StagingBatchManifest(
                batchID: batchID, title: title, createdAt: now, items: planned.map(\.item)
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(manifest).write(to: batchDir.appendingPathComponent("manifest.json"), options: .atomic)

            for entry in planned {
                try Task.checkCancellation()
                let destination = batchDir.appendingPathComponent(entry.item.stagedRelativePath)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: entry.source, to: destination)
            }
        } catch {
            throw rollBack(batchDirectory: batchDir, after: error)
        }

        return StagedBatchResult(
            batchID: batchID,
            batchDirectory: batchDir,
            stagedBytes: planned.reduce(0) { $0 + $1.item.bytes },
            stagedCount: planned.count,
            directTrashURLs: directTrash
        )
    }

    /// Puts a half-processed batch back where it came from and describes the outcome.
    func rollBack(batchDirectory: URL, after error: Error) -> Error {
        let manifestURL = batchDirectory.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            // Failed before the manifest existed, so nothing was moved.
            try? FileManager.default.removeItem(at: batchDirectory)
            return error
        }
        let result = restoreBatch(PendingStagingBatch(directoryURL: batchDirectory, manifest: Self.manifest(at: manifestURL)))
        return StagingFailure(
            underlying: error.localizedDescription,
            stranded: result.failed > 0 ? batchDirectory : nil
        )
    }

    private static func manifest(at url: URL) -> StagingBatchManifest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url)).flatMap { try? decoder.decode(StagingBatchManifest.self, from: $0) }
    }

    /// Moves empty subdirectories strictly underneath `root` (never `root` itself) to Trash.
    func cleanupEmptySubdirectories(
        under root: URL,
        startingFrom parents: Set<URL>,
        trash: any TrashRecycling
    ) async {
        let fm = FileManager.default
        let standardizedRoot = root.standardizedFileURL
        var emptyDirs: [URL] = []

        // Sort deepest paths first so parent directories become empty once child directories are queued.
        let orderedParents = parents
            .map(\.standardizedFileURL)
            .sorted { $0.pathComponents.count > $1.pathComponents.count }

        var visited = Set<URL>()
        for start in orderedParents {
            var current = start
            while current.path != standardizedRoot.path,
                  PathMatching.isSameOrDescendant(current, of: standardizedRoot),
                  visited.insert(current).inserted {
                guard let contents = try? fm.contentsOfDirectory(at: current, includingPropertiesForKeys: nil, options: []) else {
                    break
                }
                let meaningful = contents.filter { $0.lastPathComponent != ".DS_Store" && !emptyDirs.contains($0.standardizedFileURL) }
                guard meaningful.isEmpty else { break }
                emptyDirs.append(current)
                current = current.deletingLastPathComponent().standardizedFileURL
            }
        }

        // Only trash the topmost empty ancestor in each chain so children go with it.
        let topmost = emptyDirs.filter { candidate in
            !emptyDirs.contains { other in
                other != candidate && PathMatching.isSameOrDescendant(candidate, of: other)
            }
        }
        if !topmost.isEmpty {
            _ = try? await trash.recycleReturningDestinations(topmost)
        }
    }

    // MARK: - Crash recovery

    func pendingBatches() -> [PendingStagingBatch] {
        var roots = [stagingRoot]
        if let legacyStagingRoot {
            roots.append(legacyStagingRoot)
        }

        let fm = FileManager.default

        var seen = Set<String>()
        var batches: [PendingStagingBatch] = []

        for root in roots {
            guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) else {
                continue
            }
            for dir in children where dir.lastPathComponent != ".DS_Store" && AnalyzerSupport.isDirectory(dir) {
                let normalized = dir.standardizedFileURL
                guard seen.insert(normalized.path).inserted else { continue }
                let manifestURL = normalized.appendingPathComponent("manifest.json")
                let batch = PendingStagingBatch(directoryURL: normalized, manifest: Self.manifest(at: manifestURL))
                // Interrupted right after the manifest was written: nothing was moved.
                if batch.manifest != nil, batch.stagedItems.isEmpty {
                    try? fm.removeItem(at: normalized)
                    continue
                }
                batches.append(batch)
            }
        }

        return batches.sorted { $0.directoryURL.lastPathComponent < $1.directoryURL.lastPathComponent }
    }

    /// Restores every item in a leftover staging batch back to its original absolute path.
    @discardableResult
    func restoreBatch(_ batch: PendingStagingBatch) -> (restored: Int, failed: Int) {
        let fm = FileManager.default
        guard let manifest = batch.manifest else { return (0, 1) }

        var restored = 0
        var failed = 0
        for item in manifest.items {
            let stagedURL = batch.directoryURL.appendingPathComponent(item.stagedRelativePath)
            let originalURL = URL(fileURLWithPath: item.originalPath)
            guard fm.fileExists(atPath: stagedURL.path) else { continue }
            do {
                try fm.createDirectory(at: originalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: originalURL.path) {
                    failed += 1
                    continue
                }
                try fm.moveItem(at: stagedURL, to: originalURL)
                restored += 1
            } catch {
                failed += 1
            }
        }

        if failed == 0 {
            try? fm.removeItem(at: batch.directoryURL)
        }
        return (restored, failed)
    }

    /// Sends a leftover staging batch folder to Trash and records it in `TrashLedger`.
    func trashBatch(_ batch: PendingStagingBatch, trash: any TrashRecycling, ledger: TrashLedger) async throws {
        let bytes = batch.totalBytes
        let destinations = try await trash.recycleReturningDestinations([batch.directoryURL])
        let now = Date()
        let entries = destinations.map { original, trashURL in
            TrashLedgerEntry(
                originalPath: original.path,
                trashPath: trashURL.path,
                bytes: bytes,
                date: now,
                batchID: batch.manifest?.batchID ?? batch.directoryURL.lastPathComponent,
                batchTitle: batch.title,
                itemCount: max(1, batch.itemCount)
            )
        }
        ledger.record(entries)
    }

    // MARK: - Helpers

    private static func makeBatchName(now: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let shortID = String(UUID().uuidString.prefix(8))
        return "fukuro-batch-\(formatter.string(from: now))-\(shortID)"
    }

    private static func relativePath(of url: URL, home: URL, fallbackIndex: Int) -> String {
        let prefix = home.path + "/"
        if url.path.hasPrefix(prefix) {
            return String(url.path.dropFirst(prefix.count))
        }
        return "external/\(fallbackIndex)-\(url.lastPathComponent)"
    }

    private static func isOnSameVolume(_ a: URL, _ b: URL) -> Bool {
        let volA = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let volB = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        guard let volA, let volB else { return true }
        return volA.isEqual(volB)
    }
}
