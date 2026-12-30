import XCTest

extension XCTestCase {
    /// Preferences for one test, stored in a temporary folder. A plain suite name would leave an
    /// empty `~/Library/Preferences/<suite>.plist` behind even after its domain is removed.
    func makeTestDefaults() throws -> UserDefaults {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("fukuro-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = folder.appendingPathComponent("prefs").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            defaults.synchronize()
            try? FileManager.default.removeItem(at: folder)
        }
        return defaults
    }
}

final class TestDefaultsTests: XCTestCase {
    func testPreferencesAreStoredOutsideTheRealHome() throws {
        let preferences = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences").path
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: preferences))
        let marker = "fukuro-marker-\(UUID().uuidString)"
        let defaults = try makeTestDefaults()
        defaults.set(marker, forKey: "marker")
        defaults.synchronize()
        XCTAssertEqual(defaults.string(forKey: "marker"), marker)

        for name in Set(try FileManager.default.contentsOfDirectory(atPath: preferences)).subtracting(before) {
            let url = URL(fileURLWithPath: preferences).appendingPathComponent(name)
            XCTAssertNil((try? Data(contentsOf: url))?.range(of: Data(marker.utf8)), name)
            XCTAssertFalse(name.hasPrefix("fukuro-") || name.hasPrefix("sukima-"), name)
        }
    }
}
