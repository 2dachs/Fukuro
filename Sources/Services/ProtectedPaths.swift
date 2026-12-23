import Foundation

struct ProtectedPaths: Sendable {
    private let protectedURLs: [URL]

    init(fileManager: FileManager = .default) {
        let home = fileManager.homeDirectoryForCurrentUser.standardizedFileURL
        var urls: [URL] = []

        let homeChildNames = [
            "Library",
            "Documents",
            "Desktop",
            "Downloads",
            "Pictures",
            "Movies",
            "Music",
            "Public",
            "Applications",
            ".claude",
        ]
        for name in homeChildNames {
            urls.append(home.appendingPathComponent(name, isDirectory: true).standardizedFileURL)
        }

        let searchPaths: [(FileManager.SearchPathDirectory, FileManager.SearchPathDomainMask)] = [
            (.documentDirectory, .userDomainMask),
            (.desktopDirectory, .userDomainMask),
            (.downloadsDirectory, .userDomainMask),
            (.picturesDirectory, .userDomainMask),
            (.moviesDirectory, .userDomainMask),
            (.musicDirectory, .userDomainMask),
            (.applicationSupportDirectory, .userDomainMask),
            (.libraryDirectory, .userDomainMask),
        ]

        for (directory, domainMask) in searchPaths {
            if let url = fileManager.urls(for: directory, in: domainMask).first {
                urls.append(url.standardizedFileURL)
            }
        }

        var seen = Set<String>()
        protectedURLs = urls.filter { url in
            seen.insert(url.path).inserted
        }
    }

    /// Returns true only for protected top-level directories themselves, not their contents.
    func contains(_ url: URL) -> Bool {
        // Paths, not URLs: URL equality also depends on a trailing slash.
        let path = url.standardizedFileURL.path
        return protectedURLs.contains { $0.path == path }
    }
}
