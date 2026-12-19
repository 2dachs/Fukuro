import XCTest
@testable import Fukuro

@MainActor
final class BundleMigrationTests: XCTestCase {
    private func makeIsolatedSuite(_ label: String) throws -> (suiteName: String, defaults: UserDefaults) {
        let name = "io.github.2dachs.fukuro.test.\(label).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return (name, defaults)
    }

    func testMigratesUnsetKeysFromLegacySuiteOnceWithoutOverwritingOrMutatingLegacy() throws {
        let legacy = try makeIsolatedSuite("legacy")
        let target = try makeIsolatedSuite("target")
        defer {
            legacy.defaults.removePersistentDomain(forName: legacy.suiteName)
            target.defaults.removePersistentDomain(forName: target.suiteName)
        }

        // Populate legacy `com.local.sukima` settings.
        legacy.defaults.set(true, forKey: "allowPurgingSukimaTrash")
        legacy.defaults.set(60, forKey: "staleDays")
        legacy.defaults.set(["/Users/test/Projects"], forKey: "projectRoots")
        legacy.defaults.set(["npm.cache"], forKey: "disabledRuleIDs")
        legacy.defaults.set("weekly", forKey: "backgroundScanSchedule")
        legacy.defaults.set(true, forKey: "notificationsEnabled")
        legacy.defaults.set(true, forKey: "autoCleanEnabled")
        legacy.defaults.set(["uv.cache", "pip.cache"], forKey: "autoCleanRuleIDs")
        legacy.defaults.set(["/Users/test/.cache/ignored"], forKey: "ignoredUnknownCachePaths")

        // Pre-set one key in target to verify existing target values are preserved.
        target.defaults.set(30, forKey: "staleDays")

        let prefs = FukuroPreferences(defaults: target.defaults, legacyDefaults: legacy.defaults)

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
        XCTAssertEqual(legacy.defaults.integer(forKey: "staleDays"), 60)

        // Subsequent launch must NOT re-copy keys even if the user later changes/clears them.
        prefs.notificationsEnabled = false
        legacy.defaults.set(true, forKey: "notificationsEnabled")
        target.defaults.removeObject(forKey: "notificationsEnabled")

        let relaunched = FukuroPreferences(defaults: target.defaults, legacyDefaults: legacy.defaults)
        XCTAssertFalse(relaunched.notificationsEnabled, "migration must run strictly once")
    }

    func testNewBundleAndServiceIdentifiersMatchFukuroNamespace() {
        XCTAssertEqual(BackgroundMonitor.schedulerIdentifier, "io.github.2dachs.fukuro.background-scan")
        XCTAssertEqual(LocalNotifier.alertIdentifierPrefix, "io.github.2dachs.fukuro.alert.")
        XCTAssertEqual(FukuroPreferences.legacyBundleIdentifier, "com.local.sukima")
    }
}
