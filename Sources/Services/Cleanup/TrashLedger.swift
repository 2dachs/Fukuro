import Foundation

struct TrashLedgerEntry: Codable, Equatable, Sendable {
    let originalPath: String
    let trashPath: String
    let bytes: Int64
    let date: Date
}

struct PurgeResult: Equatable, Sendable {
    var freedBytes: Int64
    var failedCount: Int
}

/// Records what Sukima itself moved to the Trash, so it can be purged without
/// ever touching items the user trashed on their own.
final class TrashLedger: @unchecked Sendable {
    private let fileURL: URL
    private let trashDirectory: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    init(
        fileURL: URL,
        trashDirectory: URL,
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.trashDirectory = trashDirectory.standardizedFileURL
        self.fileManager = fileManager
    }

    static func makeDefault() -> TrashLedger {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return TrashLedger(
            fileURL: home.appendingPathComponent("Library/Application Support/Sukima/trash-ledger.json"),
            trashDirectory: home.appendingPathComponent(".Trash")
        )
    }

    func record(_ entries: [TrashLedgerEntry]) {
        guard !entries.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var current = load()
        current.removeAll { existing in entries.contains { $0.trashPath == existing.trashPath } }
        current.append(contentsOf: entries)
        save(current)
    }

    /// Drops entries that are no longer in the Trash (emptied or put back) and returns the rest.
    @discardableResult
    func pruneAndLoad() -> [TrashLedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        let current = load()
        let alive = current.filter { isInsideTrash($0.trashPath) && itemExists(atPath: $0.trashPath) }
        if alive.count != current.count { save(alive) }
        return alive
    }

    var totalBytes: Int64 {
        pruneAndLoad().reduce(0) { $0 + $1.bytes }
    }

    /// Permanently deletes ledger entries that are still inside `~/.Trash`.
    func purge() -> PurgeResult {
        lock.lock(); defer { lock.unlock() }
        var remaining: [TrashLedgerEntry] = []
        var result = PurgeResult(freedBytes: 0, failedCount: 0)

        for entry in load() {
            guard isInsideTrash(entry.trashPath) else { continue }
            guard itemExists(atPath: entry.trashPath) else { continue }
            do {
                try fileManager.removeItem(atPath: entry.trashPath)
                result.freedBytes += entry.bytes
            } catch {
                result.failedCount += 1
                remaining.append(entry)
            }
        }
        save(remaining)
        return result
    }

    private func isInsideTrash(_ path: String) -> Bool {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        guard standardized.path != trashDirectory.path else { return false }
        return PathMatching.isSameOrDescendant(standardized, of: trashDirectory)
    }

    private func itemExists(atPath path: String) -> Bool {
        // `fileExists` follows symlinks; a dangling link in the Trash still counts.
        (try? fileManager.attributesOfItem(atPath: path)) != nil
    }

    private func load() -> [TrashLedgerEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([TrashLedgerEntry].self, from: data)) ?? []
    }

    private func save(_ entries: [TrashLedgerEntry]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
