import XCTest
@testable import Fukuro

final class AppSupportMigrationTests: XCTestCase {
    private func makeTempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fukuro-appsupport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testCopiesLegacyFilesToFukuroWhilePreservingOriginals() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let fm = FileManager.default
        let legacyDir = AppSupportStorage.legacyDirectory(home: home)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)

        // Seed legacy history.json, trash-ledger.json, auto-cleanup-log.json, and rules.json.
        let legacyHistory = legacyDir.appendingPathComponent("history.json")
        let historyStoreSeed = SizeHistoryStore(fileURL: legacyHistory)
        let now = Date()
        historyStoreSeed.record(SizeSnapshot(
            dayKey: SizeHistoryStore.dayKey(for: now),
            recordedAt: now,
            totalAIBytes: 1_234_567,
            availableDiskBytes: 50_000_000_000,
            bytesByRule: ["npm.cache": 1_234_567],
            toolByRule: ["npm.cache": "npm"]
        ), now: now)

        let trashDir = home.appendingPathComponent(".Trash", isDirectory: true)
        try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
        let trashedFile = trashDir.appendingPathComponent("old-cache.bin")
        try Data(repeating: 0x42, count: 2_048).write(to: trashedFile)

        let legacyLedger = legacyDir.appendingPathComponent("trash-ledger.json")
        let ledgerSeed = TrashLedger(fileURL: legacyLedger, trashDirectory: trashDir)
        ledgerSeed.record([
            TrashLedgerEntry(originalPath: "/tmp/old-cache.bin", trashPath: trashedFile.path, bytes: 2_048, date: now)
        ])

        let legacyAutoLog = legacyDir.appendingPathComponent("auto-cleanup-log.json")
        let autoLogSeed = AutoCleanupLogStore(fileURL: legacyAutoLog)
        autoLogSeed.append([
            AutoCleanupLogEntry(id: "e1", date: now, ruleID: "npm.cache", title: "npm", freedBytes: 120_000_000, trashedBytes: 0, errorMessage: nil)
        ])

        let legacyRules = legacyDir.appendingPathComponent("rules.json")
        let rulesJSON = """
        {
          "schemaVersion": 1,
          "rules": [
            {
              "id": "custom.tool",
              "tool": "Custom",
              "category": "aiApp",
              "paths": ["~/.cache/custom"],
              "tier": "caution",
              "granularity": "directory",
              "methods": [{"trash": true}]
            }
          ]
        }
        """
        try Data(rulesJSON.utf8).write(to: legacyRules)

        // Resolve via default stores -> should copy to Fukuro/ and preserve Sukima/.
        let migratedHistory = SizeHistoryStore.makeDefault(home: home)
        XCTAssertEqual(migratedHistory.allSnapshots.count, 1)
        XCTAssertEqual(migratedHistory.allSnapshots.first?.totalAIBytes, 1_234_567)

        let migratedLedger = TrashLedger.makeDefault(home: home)
        XCTAssertEqual(migratedLedger.totalBytes, 2_048)

        let migratedAutoLog = AutoCleanupLogStore.makeDefault(home: home)
        XCTAssertEqual(migratedAutoLog.allEntries.count, 1)
        XCTAssertEqual(migratedAutoLog.allEntries.first?.ruleID, "npm.cache")

        let resolvedRulesURL = RulePackLoader.defaultUserRulesURL(home: home)
        XCTAssertEqual(resolvedRulesURL.deletingLastPathComponent(), AppSupportStorage.primaryDirectory(home: home))
        XCTAssertTrue(fm.fileExists(atPath: resolvedRulesURL.path))

        // Verify primary copies exist AND legacy copies are untouched.
        for filename in AppSupportStorage.knownDataFilenames {
            let primaryPath = AppSupportStorage.primaryDirectory(home: home).appendingPathComponent(filename).path
            let legacyPath = legacyDir.appendingPathComponent(filename).path
            XCTAssertTrue(fm.fileExists(atPath: primaryPath), "\(filename) should be copied into Fukuro/")
            XCTAssertTrue(fm.fileExists(atPath: legacyPath), "\(filename) must remain intact in Sukima/")
        }
    }

    func testDoesNotOverwriteExistingPrimaryFile() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let fm = FileManager.default
        let primaryDir = AppSupportStorage.primaryDirectory(home: home)
        let legacyDir = AppSupportStorage.legacyDirectory(home: home)
        try fm.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)

        let primaryFile = primaryDir.appendingPathComponent("rules.json")
        let legacyFile = legacyDir.appendingPathComponent("rules.json")
        try Data("{\"primary\":true}".utf8).write(to: primaryFile)
        try Data("{\"legacy\":true}".utf8).write(to: legacyFile)

        let resolved = AppSupportStorage.resolveFileURL(named: "rules.json", home: home)
        XCTAssertEqual(resolved, primaryFile)
        let content = try String(contentsOf: primaryFile, encoding: .utf8)
        XCTAssertEqual(content, "{\"primary\":true}")
    }

    func testFallsBackToLegacyFileWhenPrimaryDirectoryCannotBeCreated() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let fm = FileManager.default
        let legacyDir = AppSupportStorage.legacyDirectory(home: home)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyFile = legacyDir.appendingPathComponent("history.json")
        try Data("[]".utf8).write(to: legacyFile)

        // Block `Application Support/Fukuro` with a regular file so directory creation fails.
        let primaryBlocker = AppSupportStorage.primaryDirectory(home: home)
        try Data("blocker".utf8).write(to: primaryBlocker)

        let resolved = AppSupportStorage.resolveFileURL(named: "history.json", home: home)
        XCTAssertEqual(resolved.standardizedFileURL, legacyFile.standardizedFileURL)
    }

    func testFreshInstallResolvesToPrimaryFukuroDirectory() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let resolved = AppSupportStorage.resolveFileURL(named: "history.json", home: home)
        XCTAssertEqual(resolved.deletingLastPathComponent(), AppSupportStorage.primaryDirectory(home: home))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AppSupportStorage.legacyDirectory(home: home).path))
    }

    func testBatchTrashStagingDiscoversPendingBatchesInBothFukuroAndLegacySukima() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let fm = FileManager.default
        let legacyStaging = AppSupportStorage.legacyStagingDirectory(home: home)
        let legacyBatch = legacyStaging.appendingPathComponent("sukima-batch-20261217-120000-aaaaaaaa", isDirectory: true)
        try fm.createDirectory(at: legacyBatch, withIntermediateDirectories: true)

        let primaryStaging = AppSupportStorage.stagingDirectory(home: home)
        let primaryBatch = primaryStaging.appendingPathComponent("fukuro-batch-20261218-120000-bbbbbbbb", isDirectory: true)
        try fm.createDirectory(at: primaryBatch, withIntermediateDirectories: true)

        let staging = BatchTrashStaging(home: home)
        let pending = staging.pendingBatches()
        XCTAssertEqual(pending.count, 2)
        XCTAssertTrue(pending.contains { $0.directoryURL == legacyBatch.standardizedFileURL })
        XCTAssertTrue(pending.contains { $0.directoryURL == primaryBatch.standardizedFileURL })
    }
}
