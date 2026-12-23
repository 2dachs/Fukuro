import Foundation

/// Resolves Fukuro's local Application Support storage under `~/Library/Application Support/Fukuro`
/// with lossless copy-and-fallback migration from legacy `~/Library/Application Support/Sukima`.
enum AppSupportStorage {
    static let primaryFolderName = "Fukuro"
    static let legacyFolderName = "Sukima"

    static let rulesFilename = "rules.json"
    static let historyFilename = "history.json"
    static let trashLedgerFilename = "trash-ledger.json"
    static let autoCleanupLogFilename = "auto-cleanup-log.json"
    static let unknownCachesFilename = "unknown-caches.json"

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// The home folder Fukuro keeps its own data under. Unit tests run inside the app process,
    /// so they get a throwaway folder and can never touch the user's history or ledger.
    static let defaultHome: URL = isRunningTests
        ? FileManager.default.temporaryDirectory
            .appendingPathComponent("fukuro-tests-home-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        : FileManager.default.homeDirectoryForCurrentUser

    static let knownDataFilenames: [String] = [
        rulesFilename,
        historyFilename,
        trashLedgerFilename,
        autoCleanupLogFilename,
    ]

    static func primaryDirectory(
        home: URL = AppSupportStorage.defaultHome
    ) -> URL {
        home.standardizedFileURL
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(primaryFolderName, isDirectory: true)
    }

    static func legacyDirectory(
        home: URL = AppSupportStorage.defaultHome
    ) -> URL {
        home.standardizedFileURL
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(legacyFolderName, isDirectory: true)
    }

    static func stagingDirectory(
        home: URL = AppSupportStorage.defaultHome
    ) -> URL {
        primaryDirectory(home: home).appendingPathComponent("staging", isDirectory: true)
    }

    static func legacyStagingDirectory(
        home: URL = AppSupportStorage.defaultHome
    ) -> URL {
        legacyDirectory(home: home).appendingPathComponent("staging", isDirectory: true)
    }

    /// Resolves the URL for a data file under `Fukuro/`:
    /// - If the file already exists under `Fukuro/`, returns it directly.
    /// - Otherwise, if it exists under legacy `Sukima/`, atomically copies it to `Fukuro/`
    ///   without modifying or removing the legacy file.
    /// - If copying fails for any reason, falls back to returning the legacy `Sukima/` URL
    ///   so existing data remains readable.
    /// - On a fresh install (neither exists), returns the new `Fukuro/` URL.
    static func resolveFileURL(
        named filename: String,
        home: URL = AppSupportStorage.defaultHome,
        fileManager: FileManager = .default
    ) -> URL {
        let primaryDir = primaryDirectory(home: home)
        let primaryURL = primaryDir.appendingPathComponent(filename)
        if fileManager.fileExists(atPath: primaryURL.path) {
            return primaryURL
        }

        let legacyURL = legacyDirectory(home: home).appendingPathComponent(filename)
        guard fileManager.fileExists(atPath: legacyURL.path) else {
            return primaryURL
        }

        if copyAtomically(from: legacyURL, to: primaryURL, fileManager: fileManager) {
            return primaryURL
        }
        return legacyURL
    }

    /// Ensures `Fukuro/` exists and copies any unmigrated legacy data files before opening the folder for the user.
    /// Falls back to `Sukima/` if `Fukuro/` cannot be created.
    static func prepareDirectoryForUserAccess(
        home: URL = AppSupportStorage.defaultHome,
        fileManager: FileManager = .default
    ) -> URL {
        let primaryDir = primaryDirectory(home: home)
        do {
            try fileManager.createDirectory(at: primaryDir, withIntermediateDirectories: true)
            for filename in knownDataFilenames {
                _ = resolveFileURL(named: filename, home: home, fileManager: fileManager)
            }
            return primaryDir
        } catch {
            let legacyDir = legacyDirectory(home: home)
            if fileManager.fileExists(atPath: legacyDir.path) {
                return legacyDir
            }
            return primaryDir
        }
    }

    private static func copyAtomically(
        from source: URL,
        to destination: URL,
        fileManager: FileManager
    ) -> Bool {
        let destDir = destination.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)
            let tempURL = destDir.appendingPathComponent(".\(destination.lastPathComponent).migrating-\(UUID().uuidString)")
            defer {
                if fileManager.fileExists(atPath: tempURL.path) {
                    try? fileManager.removeItem(at: tempURL)
                }
            }
            try fileManager.copyItem(at: source, to: tempURL)
            if fileManager.fileExists(atPath: destination.path) {
                return true
            }
            try fileManager.moveItem(at: tempURL, to: destination)
            return true
        } catch {
            return fileManager.fileExists(atPath: destination.path)
        }
    }
}
