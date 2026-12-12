import Foundation

/// Pure helpers for updating scan result lists after a trash move.
enum ScanListUpdater {
    static func removeItem(
        _ item: FileItem,
        fromFolders folders: inout [FileItem],
        files: inout [FileItem]
    ) {
        folders.removeAll { PathMatching.isSameOrDescendant($0.url, of: item.url) }
        files.removeAll { PathMatching.isSameOrDescendant($0.url, of: item.url) }

        if !item.isDirectory {
            adjustParentFolderSize(for: item, in: &folders)
        }
    }

    static func removeURLs(
        _ urls: [URL],
        fromFolders folders: inout [FileItem],
        files: inout [FileItem]
    ) {
        folders.removeAll { folder in
            urls.contains { PathMatching.isSameOrDescendant(folder.url, of: $0) }
        }
        files.removeAll { file in
            urls.contains { PathMatching.isSameOrDescendant(file.url, of: $0) }
        }
    }

    static func adjustParentFolderSize(for item: FileItem, in folders: inout [FileItem]) {
        let itemPath = item.url.standardizedFileURL.path
        guard let index = folders.firstIndex(where: { folder in
            itemPath.hasPrefix(folder.url.standardizedFileURL.path + "/")
        }) else {
            return
        }

        let folder = folders[index]
        folders[index] = FileItem(
            id: folder.id,
            url: folder.url,
            name: folder.name,
            byteCount: max(0, folder.byteCount - item.byteCount),
            isDirectory: folder.isDirectory
        )
    }
}
