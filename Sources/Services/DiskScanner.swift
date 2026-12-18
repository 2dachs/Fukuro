import Foundation

final class DiskScanner: @unchecked Sendable {
    private let fileManager = FileManager.default
    private let propertyKeys: [URLResourceKey] = [
        .isDirectoryKey,
        .isPackageKey,
        .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
    ]
    private let propertyKeySet: Set<URLResourceKey>

    init() {
        propertyKeySet = Set(propertyKeys)
    }

    func scan(root: URL, exclusions: ScanExclusions) -> AsyncThrowingStream<ScanUpdate, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .utility) {
                do {
                    try self.performScan(
                        root: root.standardizedFileURL,
                        exclusions: exclusions,
                        continuation: continuation
                    )
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    private func performScan(
        root: URL,
        exclusions: ScanExclusions,
        continuation: AsyncThrowingStream<ScanUpdate, Error>.Continuation
    ) throws {
        var folderTracker = TopTracker(limit: 10)
        var fileTracker = TopTracker(limit: 10)
        var scannedItemCount = 0
        var skippedItemCount = 0
        var lastYieldDate = Date.distantPast
        let throttleInterval: TimeInterval = 0.3

        func maybeYield(currentTopLevelName: String?, isFinal: Bool = false) {
            let now = Date()
            guard isFinal || now.timeIntervalSince(lastYieldDate) >= throttleInterval else { return }
            continuation.yield(
                ScanUpdate(
                    topFolders: folderTracker.items,
                    topFiles: fileTracker.items,
                    scannedItemCount: scannedItemCount,
                    skippedItemCount: skippedItemCount,
                    currentTopLevelName: currentTopLevelName,
                    isFinal: isFinal
                )
            )
            lastYieldDate = now
        }

        let topLevelEntries: [URL]
        do {
            topLevelEntries = try fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey],
                options: []
            )
        } catch {
            throw error
        }

        for entry in topLevelEntries {
            try Task.checkCancellation()

            let currentTopLevelName = entry.lastPathComponent

            if exclusions.contains(entry) {
                skippedItemCount += 1
                continue
            }

            let entryValues = try? entry.resourceValues(forKeys: propertyKeySet)
            if entryValues?.isSymbolicLink == true {
                skippedItemCount += 1
                continue
            }

            if entryValues?.isDirectory == true {
                // Treat packages (apps, libraries, disk images, etc.) as opaque items.
                if entryValues?.isPackage == true {
                    scannedItemCount += 1
                    let packageSize = packageAllocatedSize(at: entry) ?? 0
                    fileTracker.insert(
                        FileItem(
                            id: entry.path,
                            url: entry,
                            name: entry.lastPathComponent,
                            byteCount: packageSize,
                            isDirectory: true
                        )
                    )
                    folderTracker.insert(
                        FileItem(
                            id: entry.path,
                            url: entry,
                            name: entry.lastPathComponent,
                            byteCount: packageSize,
                            isDirectory: true
                        )
                    )
                    maybeYield(currentTopLevelName: currentTopLevelName)
                    continue
                }

                var folderSize: Int64 = 0

                guard let enumerator = fileManager.enumerator(
                    at: entry,
                    includingPropertiesForKeys: propertyKeys,
                    options: []
                ) else {
                    skippedItemCount += 1
                    continue
                }

                while true {
                    let finished: Bool = try autoreleasepool {
                        for _ in 0..<256 {
                            try Task.checkCancellation()
                            guard let next = enumerator.nextObject() else { return true }
                            guard let fileURL = next as? URL else { continue }
                            scannedItemCount += 1

                            if exclusions.contains(fileURL) {
                                enumerator.skipDescendants()
                                maybeYield(currentTopLevelName: currentTopLevelName)
                                continue
                            }

                            guard let values = try? fileURL.resourceValues(forKeys: propertyKeySet) else {
                                skippedItemCount += 1
                                maybeYield(currentTopLevelName: currentTopLevelName)
                                continue
                            }

                            if values.isSymbolicLink == true {
                                skippedItemCount += 1
                                maybeYield(currentTopLevelName: currentTopLevelName)
                                continue
                            }

                            if values.isDirectory == true {
                                if values.isPackage == true {
                                    let packageSize = packageAllocatedSize(at: fileURL) ?? 0
                                    folderSize += packageSize
                                    fileTracker.insert(
                                        FileItem(
                                            id: fileURL.path,
                                            url: fileURL,
                                            name: fileURL.lastPathComponent,
                                            byteCount: packageSize,
                                            isDirectory: true
                                        )
                                    )
                                    enumerator.skipDescendants()
                                }
                                maybeYield(currentTopLevelName: currentTopLevelName)
                                continue
                            }

                            guard let size = allocatedSize(from: values) else {
                                skippedItemCount += 1
                                maybeYield(currentTopLevelName: currentTopLevelName)
                                continue
                            }

                            folderSize += size
                            fileTracker.insert(
                                FileItem(
                                    id: fileURL.path,
                                    url: fileURL,
                                    name: fileURL.lastPathComponent,
                                    byteCount: size,
                                    isDirectory: false
                                )
                            )
                            maybeYield(currentTopLevelName: currentTopLevelName)
                        }
                        return false
                    }
                    if finished { break }
                }

                folderTracker.insert(
                    FileItem(
                        id: entry.path,
                        url: entry,
                        name: entry.lastPathComponent,
                        byteCount: folderSize,
                        isDirectory: true
                    )
                )
            } else {
                scannedItemCount += 1

                guard let entryValues, let size = allocatedSize(from: entryValues) else {
                    skippedItemCount += 1
                    continue
                }

                fileTracker.insert(
                    FileItem(
                        id: entry.path,
                        url: entry,
                        name: entry.lastPathComponent,
                        byteCount: size,
                        isDirectory: false
                    )
                )
            }

            maybeYield(currentTopLevelName: currentTopLevelName)
        }

        maybeYield(currentTopLevelName: nil, isFinal: true)
        continuation.finish()
    }

    private func allocatedSize(from values: URLResourceValues) -> Int64? {
        if let total = values.totalFileAllocatedSize {
            return Int64(total)
        }

        if let allocated = values.fileAllocatedSize {
            return Int64(allocated)
        }

        return nil
    }

    private func packageAllocatedSize(at url: URL) -> Int64? {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: propertyKeys,
            options: []
        ) else {
            return nil
        }

        var total: Int64 = 0
        while true {
            let finished: Bool = autoreleasepool {
                for _ in 0..<256 {
                    if Task.isCancelled { return true }
                    guard let next = enumerator.nextObject() else { return true }
                    guard let fileURL = next as? URL else { continue }

                    guard let values = try? fileURL.resourceValues(forKeys: propertyKeySet) else {
                        continue
                    }

                    if values.isDirectory == true {
                        continue
                    }

                    if let size = allocatedSize(from: values) {
                        total += size
                    }
                }
                return false
            }
            if finished { break }
        }
        return total
    }
}

private struct TopTracker {
    private(set) var items: [FileItem] = []
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    mutating func insert(_ item: FileItem) {
        if items.count < limit {
            items.append(item)
            items.sort { $0.byteCount > $1.byteCount }
            return
        }

        guard let minimum = items.last, item.byteCount > minimum.byteCount else {
            return
        }

        if let replaceIndex = items.firstIndex(where: { $0.byteCount == minimum.byteCount }) {
            items[replaceIndex] = item
        } else {
            items[items.count - 1] = item
        }
        items.sort { $0.byteCount > $1.byteCount }
    }
}
