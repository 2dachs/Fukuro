import Foundation

enum PackagePaths {
    /// Returns true when `url` is itself a package, or lies inside a package
    /// (e.g. a file inside a `.photoslibrary`). Packages themselves are OK to
    /// delete as wholes; their contents are not.
    static func isInsidePackage(_ url: URL, fileManager: FileManager = .default) -> Bool {
        let standardized = url.standardizedFileURL
        var current = standardized.deletingLastPathComponent()
        let root = URL(fileURLWithPath: "/").standardizedFileURL

        while current.path != root.path, current.path != "/" {
            if isPackage(at: current) {
                return true
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return false
    }

    static func isPackage(at url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isPackageKey])
        return values?.isPackage == true
    }
}
