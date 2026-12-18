import XCTest
@testable import Fukuro

final class PathMatchingTests: XCTestCase {
    func testMatchesBundlePrefixedNameExactMatch() {
        XCTAssertTrue(PathMatching.matchesBundlePrefixedName("com.example.Editor", bundleID: "com.example.Editor"))
    }

    func testMatchesBundlePrefixedNameWithSuffix() {
        XCTAssertTrue(PathMatching.matchesBundlePrefixedName("com.example.Editor.savedState", bundleID: "com.example.Editor"))
    }

    func testMatchesBundlePrefixedNameRejectsSimilarPrefix() {
        XCTAssertFalse(PathMatching.matchesBundlePrefixedName("com.example.EditorPro", bundleID: "com.example.Editor"))
    }

    func testMatchesGroupContainerNameGroupPrefix() {
        XCTAssertTrue(PathMatching.matchesGroupContainerName("group.com.example.Editor", bundleID: "com.example.Editor"))
    }

    func testMatchesGroupContainerNameTeamSuffix() {
        XCTAssertTrue(PathMatching.matchesGroupContainerName("TEAMID.com.example.Editor", bundleID: "com.example.Editor"))
    }

    func testMatchesGroupContainerNameRejectsPartialContainment() {
        XCTAssertFalse(PathMatching.matchesGroupContainerName("com.example.EditorPro", bundleID: "com.example.Editor"))
    }

    func testIsSameOrDescendantExactPath() throws {
        let base = URL(fileURLWithPath: "/tmp/example")
        let same = URL(fileURLWithPath: "/tmp/example")
        XCTAssertTrue(PathMatching.isSameOrDescendant(same, of: base))
    }

    func testIsSameOrDescendantChildPath() throws {
        let base = URL(fileURLWithPath: "/tmp/example")
        let child = URL(fileURLWithPath: "/tmp/example/nested/file.txt")
        XCTAssertTrue(PathMatching.isSameOrDescendant(child, of: base))
    }

    func testIsSameOrDescendantUnrelatedPath() throws {
        let base = URL(fileURLWithPath: "/tmp/example")
        let other = URL(fileURLWithPath: "/tmp/other")
        XCTAssertFalse(PathMatching.isSameOrDescendant(other, of: base))
    }

    func testIsSameOrDescendantRejectsPrefixSibling() {
        let base = URL(fileURLWithPath: "/tmp/example")
        let sibling = URL(fileURLWithPath: "/tmp/example-extra/file.txt")
        XCTAssertFalse(PathMatching.isSameOrDescendant(sibling, of: base))
    }

    func testProtectedPathsBlocksTopLevelStandardFolderOnly() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let protected = ProtectedPaths()
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true).standardizedFileURL
        let fileInDownloads = downloads.appendingPathComponent("large.zip").standardizedFileURL

        XCTAssertTrue(protected.contains(downloads))
        XCTAssertFalse(protected.contains(fileInDownloads))
    }

    func testScanExclusionsMatchesDescendants() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let exclusions = ScanExclusions()
        let mail = home.appendingPathComponent("Library/Mail", isDirectory: true)
        let nested = mail.appendingPathComponent("V10/foo.mbox")
        let unrelated = home.appendingPathComponent("Library/Caches/foo")

        XCTAssertTrue(exclusions.contains(mail))
        XCTAssertTrue(exclusions.contains(nested))
        XCTAssertFalse(exclusions.contains(unrelated))
    }
}

final class ScanListUpdaterTests: XCTestCase {
    func testRemoveFileAdjustsParentFolderSize() {
        let folderURL = URL(fileURLWithPath: "/Users/test/Downloads")
        let fileURL = URL(fileURLWithPath: "/Users/test/Downloads/huge.zip")
        var folders = [
            FileItem(id: folderURL.path, url: folderURL, name: "Downloads", byteCount: 1_000, isDirectory: true)
        ]
        var files = [
            FileItem(id: fileURL.path, url: fileURL, name: "huge.zip", byteCount: 400, isDirectory: false)
        ]
        let item = files[0]

        ScanListUpdater.removeItem(item, fromFolders: &folders, files: &files)

        XCTAssertTrue(files.isEmpty)
        XCTAssertEqual(folders.count, 1)
        XCTAssertEqual(folders[0].byteCount, 600)
    }

    func testRemoveDirectoryRemovesDescendants() {
        let folderURL = URL(fileURLWithPath: "/Users/test/Projects/big")
        let nestedURL = URL(fileURLWithPath: "/Users/test/Projects/big/nested.bin")
        var folders = [
            FileItem(id: folderURL.path, url: folderURL, name: "big", byteCount: 900, isDirectory: true)
        ]
        var files = [
            FileItem(id: nestedURL.path, url: nestedURL, name: "nested.bin", byteCount: 900, isDirectory: false)
        ]
        let item = folders[0]

        ScanListUpdater.removeItem(item, fromFolders: &folders, files: &files)

        XCTAssertTrue(folders.isEmpty)
        XCTAssertTrue(files.isEmpty)
    }

    func testRemoveURLsDropsMatchingItems() {
        let appURL = URL(fileURLWithPath: "/Users/test/Applications/Demo.app")
        let supportURL = URL(fileURLWithPath: "/Users/test/Library/Application Support/com.demo")
        var folders: [FileItem] = []
        var files = [
            FileItem(id: appURL.path, url: appURL, name: "Demo.app", byteCount: 100, isDirectory: true),
            FileItem(id: supportURL.path, url: supportURL, name: "com.demo", byteCount: 50, isDirectory: true),
        ]

        ScanListUpdater.removeURLs([appURL, supportURL], fromFolders: &folders, files: &files)

        XCTAssertTrue(files.isEmpty)
    }
}

final class TrashServiceTests: XCTestCase {
    func testDeduplicatesAndDropsMissingPaths() {
        let a = URL(fileURLWithPath: "/tmp/a")
        let aDup = URL(fileURLWithPath: "/tmp/a/")
        let missing = URL(fileURLWithPath: "/tmp/missing-sukima-test")
        let existing = Set(["/tmp/a"])

        let result = TrashService.deduplicatedExistingURLs([a, aDup, missing]) { path in
            existing.contains(path)
        }

        XCTAssertEqual(result.map(\.path), ["/tmp/a"])
    }

    func testRecycleThrowsWhenNothingExists() async {
        let service = TrashService(recycler: { _ in
            XCTFail("recycler should not be called")
        })

        do {
            _ = try await service.recycle([URL(fileURLWithPath: "/tmp/sukima-does-not-exist-\(UUID().uuidString)")])
            XCTFail("expected TrashError.nothingToMove")
        } catch is TrashError {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }
}

final class RelatedFileCandidateTests: XCTestCase {
    func testDefaultSelectionIsAppBundleOnly() {
        let app = RelatedFileCandidate(
            url: URL(fileURLWithPath: "/Applications/Demo.app"),
            byteCount: 1,
            category: "アプリケーション",
            isAppBundle: true,
            isHighConfidence: true
        )
        let support = RelatedFileCandidate(
            url: URL(fileURLWithPath: "/Users/x/Library/Application Support/Demo"),
            byteCount: 1,
            category: "Application Support",
            isAppBundle: false,
            isHighConfidence: false
        )

        XCTAssertTrue(app.isSelectedByDefault)
        XCTAssertFalse(support.isSelectedByDefault)
        XCTAssertNotNil(support.selectionWarning)
    }

    func testContainerWarningTakesPrecedence() {
        let container = RelatedFileCandidate(
            url: URL(fileURLWithPath: "/Users/x/Library/Containers/com.demo"),
            byteCount: 1,
            category: "Container",
            isAppBundle: false,
            isHighConfidence: true
        )
        XCTAssertEqual(container.selectionWarning, "アプリ内に保存した書類が含まれる場合があります")
    }
}
