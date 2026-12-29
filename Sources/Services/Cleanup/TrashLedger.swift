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
    /// What the item held when it was trashed, so files added to it later are never purged.
    var contents: String? = nil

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

/// A digest of the names, sizes, modification and status-change dates and file numbers of everything in an item.
/// It spots accidental changes; it is not meant to resist deliberate forgery.
enum TrashItemContents {
    /// Nil when any part cannot be inspected, including other volumes mounted inside.
    static func digest(atPath path: String) -> String? {
        guard let root = strdup(path) else { return nil }
        defer { free(root) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let stream = fts_open(&arguments, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(stream) }

        let rootLength = strlen(root)
        var device: dev_t?
        var count = 0
        var sum: UInt64 = 0
        var mixed: UInt64 = 0

        while true {
            errno = 0
            guard let node = fts_read(stream) else {
                guard errno == 0, count > 0 else { return nil }
                return "\(count)-\(String(sum, radix: 16))-\(String(mixed, radix: 16))"
            }
            let info = Int32(node.pointee.fts_info)
            if info == FTS_DP { continue }
            guard info != FTS_DNR, info != FTS_ERR, info != FTS_NS, info != FTS_DC,
                  let status = node.pointee.fts_statp?.pointee else { return nil }
            if device == nil { device = status.st_dev }
            guard status.st_dev == device else { return nil }

            let relative = node.pointee.fts_path + rootLength
            // Finder writes this file when the user merely looks inside a folder.
            if info == FTS_F, String(cString: relative).hasSuffix("/.DS_Store") {
                continue
            }

            // FNV-1a: `Hasher` is seeded per launch, and the digest is stored on disk.
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            func add(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
            func add(_ value: UInt64) { for shift in stride(from: 0, to: 64, by: 8) { add(UInt8(truncatingIfNeeded: value >> UInt64(shift))) } }
            var cursor = relative
            while cursor.pointee != 0 {
                add(UInt8(bitPattern: cursor.pointee))
                cursor += 1
            }
            add(UInt64(status.st_ino))
            add(UInt64(status.st_mode))
            if info != FTS_D { // a folder's own size and date also change with .DS_Store
                add(UInt64(bitPattern: Int64(status.st_size)))
                add(UInt64(bitPattern: Int64(status.st_mtimespec.tv_sec)))
                add(UInt64(bitPattern: Int64(status.st_mtimespec.tv_nsec)))
                // Copying with preserved dates restores the modification date but not this one.
                // Not for the item itself: macOS tags it with an attribute just after trashing it.
                if node.pointee.fts_level > FTS_ROOTLEVEL {
                    add(UInt64(bitPattern: Int64(status.st_ctimespec.tv_sec)))
                    add(UInt64(bitPattern: Int64(status.st_ctimespec.tv_nsec)))
                }
            }
            count += 1
            sum = sum &+ hash
            mixed ^= hash &* hash
        }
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
    /// Left in the Trash because it changed since, or could not be checked.
    var keptCount = 0
}

/// Records what Fukuro itself moved to the Trash, so it can be purged without
/// ever touching items the user trashed on their own.
final class TrashLedger: @unchecked Sendable {
    private let fileURL: URL
    private let trashDirectory: URL
    private let fileManager: FileManager
    private let readIdentity: @Sendable (String) -> TrashItemIdentity?
    /// Shared by all instances, because they work on the same file.
    private static let lock = NSLock()
    private var lock: NSLock { Self.lock }

    init(
        fileURL: URL,
        trashDirectory: URL,
        fileManager: FileManager = .default,
        readIdentity: @escaping @Sendable (String) -> TrashItemIdentity? = { TrashItemIdentity.read(atPath: $0) }
    ) {
        self.fileURL = fileURL
        self.trashDirectory = trashDirectory.standardizedFileURL
        self.fileManager = fileManager
        self.readIdentity = readIdentity
    }

    static func makeDefault(home: URL = AppSupportStorage.defaultHome) -> TrashLedger {
        TrashLedger(
            fileURL: AppSupportStorage.resolveFileURL(named: AppSupportStorage.trashLedgerFilename, home: home),
            trashDirectory: home.appendingPathComponent(".Trash")
        )
    }

    func record(_ entries: [TrashLedgerEntry]) {
        guard !entries.isEmpty else { return }
        // Before taking the lock: reading a large folder takes a while and the UI reads the ledger.
        // All identities first, so an item swapped while an earlier one is read is noticed.
        let identities = entries.map { readIdentity($0.trashPath) }
        let stampedEntries = zip(entries, identities).map(stamped)
        lock.lock(); defer { lock.unlock() }
        guard var current = load() else { return }
        // Another item may have taken the path meanwhile, with a record of its own.
        let fresh = stampedEntries.filter { entry in
            guard let now = readIdentity(entry.trashPath) else { return false }
            return now.fileNumber == entry.fileNumber && now.createdAt == entry.createdAt
                && now.addedToTrashAt == entry.addedToTrashAt
        }
        current.removeAll { existing in fresh.contains { $0.trashPath == existing.trashPath } }
        current.append(contentsOf: fresh)
        save(current)
    }

    private func stamped(_ entry: TrashLedgerEntry, identity: TrashItemIdentity?) -> TrashLedgerEntry {
        guard let identity else { return entry }
        var copy = entry
        copy.fileNumber = identity.fileNumber
        copy.createdAt = identity.createdAt
        copy.addedToTrashAt = identity.addedToTrashAt
        let contents = TrashItemContents.digest(atPath: entry.trashPath)
        // Swapped while it was being read: leave it without contents, so it is never purged.
        if readIdentity(entry.trashPath) == identity { copy.contents = contents }
        return copy
    }

    private enum Ownership { case ours, notOurs, unknown }

    /// `.ours` only when the item at `trashPath` is the very one Fukuro put there. Entries recorded
    /// without a full identity (older versions, unreadable dates or contents) never are.
    private func ownership(of entry: TrashLedgerEntry) -> Ownership {
        guard isInsideTrash(entry.trashPath),
              let fileNumber = entry.fileNumber, let createdAt = entry.createdAt,
              let added = entry.addedToTrashAt, entry.contents != nil,
              !isMissing(entry.trashPath) else { return .notOurs }
        guard let current = readIdentity(entry.trashPath) else { return .unknown }
        guard current.fileNumber == fileNumber,
              abs(current.createdAt - createdAt) < 0.001 else { return .notOurs }
        guard let currentAdded = current.addedToTrashAt else { return .unknown }
        // Put back by the user and trashed again by hand: that is now the user's item. Compared
        // exactly, because that can take less than a second.
        return currentAdded == added ? .ours : .notOurs
    }

    /// False when the item cannot be looked at, e.g. without permission: it may still be there.
    private func isMissing(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    /// Drops entries that are no longer in the Trash (emptied, put back or replaced) and returns
    /// Fukuro's own. Entries that cannot be judged right now stay on file but are not returned.
    @discardableResult
    func pruneAndLoad() -> [TrashLedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        guard let current = load() else { return [] }
        let judged = current.map { (entry: $0, ownership: ownership(of: $0)) }
        let kept = judged.filter { $0.ownership != .notOurs }
        if kept.count != current.count { save(kept.map(\.entry)) }
        return kept.filter { $0.ownership == .ours }.map(\.entry)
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

    /// Permanently deletes `confirmed`, the entries the user was shown and agreed to, as far as
    /// they are still on file and unchanged in `~/.Trash`. Nothing else is ever deleted.
    func purge(_ confirmed: [TrashLedgerEntry]) -> PurgeResult {
        let onFile = lock.withLock { load() } ?? []
        var settled: [TrashLedgerEntry] = []
        var result = PurgeResult(freedBytes: 0, failedCount: 0)

        // The lock is not held here: deleting takes a while and the UI reads the ledger.
        for entry in confirmed {
            if isMissing(entry.trashPath) { // emptied or put back by the user
                settled.append(entry)
                continue
            }
            guard onFile.contains(entry), ownership(of: entry) == .ours else {
                result.keptCount += 1
                continue
            }
            // Renamed before its contents are read, so nothing can be added through the old path
            // while a large folder is checked. It stays in the Trash in case Fukuro quits here.
            let original = URL(fileURLWithPath: entry.trashPath)
            let isolated = original.deletingLastPathComponent()
                .appendingPathComponent("Fukuro-\(UUID().uuidString)").path
            guard renamex_np(entry.trashPath, isolated, UInt32(RENAME_EXCL)) == 0 else {
                result.failedCount += 1
                continue
            }
            let identity = readIdentity(isolated)
            guard identity?.fileNumber == entry.fileNumber,
                  TrashItemContents.digest(atPath: isolated) == entry.contents else {
                // Something was added or changed: the item is the user's from now on.
                putBackName(isolated, entry.trashPath)
                result.keptCount += 1
                settled.append(entry)
                continue
            }
            do {
                try fileManager.removeItem(atPath: isolated)
                result.freedBytes += entry.bytes
                settled.append(entry)
            } catch {
                putBackName(isolated, entry.trashPath)
                result.failedCount += 1
            }
        }

        lock.withLock {
            guard let current = load() else { return }
            save(current.filter { !settled.contains($0) })
        }
        return result
    }

    /// Never replaces an item that took the name meanwhile; the isolated one then keeps its new name.
    private func putBackName(_ isolated: String, _ original: String) {
        _ = renamex_np(isolated, original, UInt32(RENAME_EXCL))
    }

    private func isInsideTrash(_ path: String) -> Bool {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        guard standardized.path != trashDirectory.path else { return false }
        return PathMatching.isSameOrDescendant(standardized, of: trashDirectory)
    }

    /// Nil when the file exists but cannot be read; saving then would wipe every other record.
    private func load() -> [TrashLedgerEntry]? {
        if isMissing(fileURL.path) { return [] }
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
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
