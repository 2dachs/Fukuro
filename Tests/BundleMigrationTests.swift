import XCTest
@testable import Fukuro

@MainActor
final class BundleMigrationTests: XCTestCase {
    func testMigratesUnsetKeysFromLegacySuiteOnceWithoutOverwritingOrMutatingLegacy() throws {
        let legacy = try makeTestDefaults()
        let target = try makeTestDefaults()

        // Populate legacy `com.local.sukima` settings.
        legacy.set(true, forKey: "allowPurgingSukimaTrash")
        legacy.set(60, forKey: "staleDays")
        legacy.set(["/Users/test/Projects"], forKey: "projectRoots")
        legacy.set(["npm.cache"], forKey: "disabledRuleIDs")
        legacy.set("weekly", forKey: "backgroundScanSchedule")
        legacy.set(true, forKey: "notificationsEnabled")
        legacy.set(true, forKey: "autoCleanEnabled")
        legacy.set(["uv.cache", "pip.cache"], forKey: "autoCleanRuleIDs")
        legacy.set(["/Users/test/.cache/ignored"], forKey: "ignoredUnknownCachePaths")

        // Pre-set one key in target to verify existing target values are preserved.
        target.set(30, forKey: "staleDays")

        let prefs = FukuroPreferences(defaults: target, legacyDefaults: legacy)

        XCTAssertTrue(prefs.allowPurgingFukuroTrash)
        XCTAssertEqual(prefs.staleDays, 30, "existing target value must not be overwritten")
        XCTAssertEqual(prefs.projectRoots, ["/Users/test/Projects"])
        XCTAssertEqual(prefs.disabledRuleIDs, ["npm.cache"])
        XCTAssertEqual(prefs.backgroundScanSchedule, .weekly)
        XCTAssertTrue(prefs.notificationsEnabled)
        XCTAssertTrue(prefs.autoCleanEnabled)
        XCTAssertEqual(prefs.autoCleanRuleIDs, ["uv.cache", "pip.cache"])
        XCTAssertEqual(prefs.ignoredUnknownCachePaths, ["/Users/test/.cache/ignored"])

        // Legacy suite remains untouched for rollback safety.
        XCTAssertEqual(legacy.integer(forKey: "staleDays"), 60)

        // Subsequent launch must NOT re-copy keys even if the user later changes/clears them.
        prefs.notificationsEnabled = false
        legacy.set(true, forKey: "notificationsEnabled")
        target.removeObject(forKey: "notificationsEnabled")

        let relaunched = FukuroPreferences(defaults: target, legacyDefaults: legacy)
        XCTAssertFalse(relaunched.notificationsEnabled, "migration must run strictly once")
    }

    func testNewBundleAndServiceIdentifiersMatchFukuroNamespace() {
        XCTAssertEqual(BackgroundMonitor.schedulerIdentifier, "io.github.2dachs.fukuro.background-scan")
        XCTAssertEqual(LocalNotifier.alertIdentifierPrefix, "io.github.2dachs.fukuro.alert.")
        XCTAssertEqual(FukuroPreferences.legacyBundleIdentifier, "com.local.sukima")
    }
}
