import Darwin
import Foundation

struct TrashLedgerEntry: Codable, Equatable, Sendable {
    let originalPath: String
    let trashPath: String
    let bytes: Int64
    let date: Date
    let batchID: String?
    let batchTitle: String?
    let itemCount: Int?
    /// Identity of the item inside the Trash. A path alone is not enough: after the user empties
    /// the Trash, a different item with the same name can appear at the same path.
    var fileNumber: UInt64? = nil
    var createdAt: Double? = nil
    var addedToTrashAt: Double? = nil

    init(
        originalPath: String,
        trashPath: String,
        bytes: Int64,
        date: Date,
        batchID: String? = nil,
        batchTitle: String? = nil,
        itemCount: Int? = nil
    ) {
        self.originalPath = originalPath
        self.trashPath = trashPath
        self.bytes = bytes
        self.date = date
        self.batchID = batchID
        self.batchTitle = batchTitle
        self.itemCount = itemCount
    }
}

struct TrashItemIdentity: Equatable, Sendable {
    let fileNumber: UInt64
    let createdAt: Double
    let addedToTrashAt: Double?

    static func read(atPath path: String) -> TrashItemIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let birth = info.st_birthtimespec
        // A fresh URL so no cached resource value from before a move is returned.
        let added = try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate
        return TrashItemIdentity(
            fileNumber: UInt64(info.st_ino),
            createdAt: Double(birth.tv_sec) + Double(birth.tv_nsec) / 1_000_000_000,
            addedToTrashAt: added?.timeIntervalSince1970
        )
    }
}

struct TrashLedgerGroup: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let date: Date
    let totalBytes: Int64
    let itemCount: Int
    let entries: [TrashLedgerEntry]
}

struct PurgeResult: Equatable, Sendable {
    var freedBytes: Int64
    var failedCount: Int
}

/// Records what Fukuro itself moved to the Trash, so it can be purged without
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

    static func makeDefault(home: URL = AppSupportStorage.defaultHome) -> TrashLedger {
        TrashLedger(
            fileURL: AppSupportStorage.resolveFileURL(named: AppSupportStorage.trashLedgerFilename, home: home),
            trashDirectory: home.appendingPathComponent(".Trash")
        )
    }

    func record(_ entries: [TrashLedgerEntry]) {
        guard !entries.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var current = load()
        current.removeAll { existing in entries.contains { $0.trashPath == existing.trashPath } }
        current.append(contentsOf: entries.map(stamped))
        save(current)
    }

    private func stamped(_ entry: TrashLedgerEntry) -> TrashLedgerEntry {
        guard let identity = TrashItemIdentity.read(atPath: entry.trashPath) else { return entry }
        var copy = entry
        copy.fileNumber = identity.fileNumber
        copy.createdAt = identity.createdAt
        copy.addedToTrashAt = identity.addedToTrashAt
        return copy
    }

    /// True only when the item at `trashPath` is the very one Fukuro put there. Entries written
    /// by older versions carry no identity and are never treated as Fukuro's.
    private func isStillOurs(_ entry: TrashLedgerEntry) -> Bool {
        guard isInsideTrash(entry.trashPath),
              let fileNumber = entry.fileNumber, let createdAt = entry.createdAt,
              let current = TrashItemIdentity.read(atPath: entry.trashPath),
              current.fileNumber == fileNumber,
              abs(current.createdAt - createdAt) < 0.001 else { return false }
        if let added = entry.addedToTrashAt, let now = current.addedToTrashAt {
            // Put back by the user and trashed again by hand: that is now the user's item.
            return abs(now - added) < 1
        }
        return true
    }

    /// Drops entries that are no longer in the Trash (emptied, put back or replaced) and returns the rest.
    @discardableResult
    func pruneAndLoad() -> [TrashLedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        let current = load()
        let alive = current.filter(isStillOurs)
        if alive.count != current.count { save(alive) }
        return alive
    }

    var totalBytes: Int64 {
        pruneAndLoad().reduce(0) { $0 + $1.bytes }
    }

    /// Groups live ledger entries by `batchID` so batch-trashed items appear as one logical unit.
    func groupedEntries() -> [TrashLedgerGroup] {
        let alive = pruneAndLoad()
        var order: [String] = []
        var grouped: [String: [TrashLedgerEntry]] = [:]

        for entry in alive.sorted(by: { $0.date > $1.date }) {
            let key = entry.batchID ?? entry.trashPath
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(entry)
        }

        return order.compactMap { key in
            guard let items = grouped[key], let first = items.first else { return nil }
            let total = items.reduce(Int64(0)) { $0 + $1.bytes }
            let count = items.reduce(0) { $0 + ($1.itemCount ?? 1) }
            let title = first.batchTitle ?? URL(fileURLWithPath: first.originalPath).lastPathComponent
            return TrashLedgerGroup(
                id: key,
                title: title,
                date: first.date,
                totalBytes: total,
                itemCount: count,
                entries: items
            )
        }
    }

    /// Permanently deletes ledger entries that are still inside `~/.Trash`.
    func purge() -> PurgeResult {
        lock.lock(); defer { lock.unlock() }
        var remaining: [TrashLedgerEntry] = []
        var result = PurgeResult(freedBytes: 0, failedCount: 0)

        for entry in load() {
            guard isStillOurs(entry) else { continue }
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
