import Foundation

enum PathMatching {
    static func matchesBundlePrefixedName(_ name: String, bundleID: String) -> Bool {
        name == bundleID || name.hasPrefix(bundleID + ".")
    }

    static func matchesGroupContainerName(_ name: String, bundleID: String) -> Bool {
        name == "group." + bundleID || name.hasSuffix("." + bundleID)
    }

    static func isSameOrDescendant(_ url: URL, of ancestor: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let ancestorPath = ancestor.standardizedFileURL.path
        return path == ancestorPath || path.hasPrefix(ancestorPath + "/")
    }
}
