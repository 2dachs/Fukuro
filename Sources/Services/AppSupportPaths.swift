import Foundation

enum AppSupportPaths {
    static func directory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.standardizedFileURL.appendingPathComponent("Library/Application Support/Hoot", isDirectory: true)
    }

    /// Migrates `~/Library/Application Support/Sukima` -> `Hoot` once so existing
    /// history, rules, trash ledger, and logs are preserved across the rename.
    static func migrateLegacyDirectoryIfNeeded(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) {
        let legacy = home.standardizedFileURL.appendingPathComponent("Library/Application Support/Sukima", isDirectory: true)
        let current = directory(home: home)
        guard fileManager.fileExists(atPath: legacy.path),
              !fileManager.fileExists(atPath: current.path) else { return }
        try? fileManager.moveItem(at: legacy, to: current)
    }
}
