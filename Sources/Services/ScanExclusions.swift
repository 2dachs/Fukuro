import Foundation

struct ScanExclusions: Sendable {
    private let excludedURLs: [URL]

    init(fileManager: FileManager = .default) {
        let home = fileManager.homeDirectoryForCurrentUser.standardizedFileURL
        let relativePaths = [
            ".Trash",
            "Library/Mail",
            "Library/Messages",
            "Library/Safari",
            "Library/Cookies",
            "Library/Keychains",
            "Library/Biome",
            "Library/Autosave Information",
            "Library/Containers",
            "Library/Group Containers",
            "Library/Mobile Documents",
            "Library/CloudStorage",
            "Library/Application Support/MobileSync",
        ]

        excludedURLs = relativePaths.map {
            home.appendingPathComponent($0).standardizedFileURL
        }
    }

    func contains(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        return excludedURLs.contains { excluded in
            standardized == excluded || standardized.path.hasPrefix(excluded.path + "/")
        }
    }
}
