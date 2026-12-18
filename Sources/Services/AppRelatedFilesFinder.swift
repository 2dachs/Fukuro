import Foundation

struct RelatedFileCandidate: Identifiable, Sendable, Hashable {
    let id: String
    let url: URL
    let byteCount: Int64
    let category: String
    let isAppBundle: Bool
    let isHighConfidence: Bool

    init(
        url: URL,
        byteCount: Int64,
        category: String,
        isAppBundle: Bool,
        isHighConfidence: Bool
    ) {
        self.id = url.standardizedFileURL.path
        self.url = url.standardizedFileURL
        self.byteCount = byteCount
        self.category = category
        self.isAppBundle = isAppBundle
        self.isHighConfidence = isHighConfidence
    }

    var isSelectedByDefault: Bool {
        isAppBundle
    }

    var selectionWarning: String? {
        if category == "Container" {
            return "アプリ内に保存した書類が含まれる場合があります"
        }
        if category == "Group Container" {
            return "他のアプリと共有されている可能性があります"
        }
        if !isHighConfidence {
            return "アプリ名による推定です。別アプリのデータである可能性があります"
        }
        return nil
    }
}

struct AppRelatedFilesFinder: Sendable {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func findRelatedFiles(for appURL: URL) async -> [RelatedFileCandidate] {
        await Task.detached(priority: .userInitiated) {
            self.collectRelatedFiles(for: appURL.standardizedFileURL)
        }.value
    }

    private func collectRelatedFiles(for appURL: URL) -> [RelatedFileCandidate] {
        var results: [RelatedFileCandidate] = []
        var seen = Set<String>()

        let appSize = directoryAllocatedSize(at: appURL) ?? 0
        append(
            RelatedFileCandidate(
                url: appURL,
                byteCount: appSize,
                category: "アプリケーション",
                isAppBundle: true,
                isHighConfidence: true
            ),
            to: &results,
            seen: &seen
        )

        let bundle = Bundle(url: appURL)
        let bundleID = bundle?.bundleIdentifier
        let appName = appURL.deletingPathExtension().lastPathComponent
        let home = fileManager.homeDirectoryForCurrentUser.standardizedFileURL
        let library = home.appendingPathComponent("Library", isDirectory: true)

        if let bundleID, !bundleID.isEmpty {
            let highConfidencePaths: [(URL, String)] = [
                (library.appendingPathComponent("Application Support/\(bundleID)", isDirectory: true), "Application Support"),
                (library.appendingPathComponent("Preferences/\(bundleID).plist"), "設定"),
                (library.appendingPathComponent("Caches/\(bundleID)", isDirectory: true), "キャッシュ"),
                (library.appendingPathComponent("Logs/\(bundleID)", isDirectory: true), "ログ"),
                (library.appendingPathComponent("Containers/\(bundleID)", isDirectory: true), "Container"),
                (library.appendingPathComponent("Saved Application State/\(bundleID).savedState", isDirectory: true), "保存状態"),
                (library.appendingPathComponent("WebKit/\(bundleID)", isDirectory: true), "WebKit"),
                (library.appendingPathComponent("HTTPStorages/\(bundleID)", isDirectory: true), "HTTP Storage"),
                (library.appendingPathComponent("Cookies/\(bundleID).binarycookies"), "Cookie"),
                (library.appendingPathComponent("Application Scripts/\(bundleID)", isDirectory: true), "Scripts"),
                (library.appendingPathComponent("LaunchAgents/\(bundleID).plist"), "LaunchAgent"),
                (library.appendingPathComponent("LaunchDaemons/\(bundleID).plist"), "LaunchDaemon"),
            ]

            for (url, category) in highConfidencePaths {
                appendExisting(url, category: category, highConfidence: true, to: &results, seen: &seen)
            }

            appendExistingChildren(
                in: library.appendingPathComponent("Preferences/ByHost", isDirectory: true),
                whereName: { PathMatching.matchesBundlePrefixedName($0, bundleID: bundleID) },
                category: "設定 (ByHost)",
                highConfidence: true,
                to: &results,
                seen: &seen
            )

            appendExistingChildren(
                in: library.appendingPathComponent("Group Containers", isDirectory: true),
                whereName: { PathMatching.matchesGroupContainerName($0, bundleID: bundleID) },
                category: "Group Container",
                highConfidence: false,
                to: &results,
                seen: &seen
            )

            appendExistingChildren(
                in: library.appendingPathComponent("Caches", isDirectory: true),
                whereName: { PathMatching.matchesBundlePrefixedName($0, bundleID: bundleID) && $0 != bundleID },
                category: "キャッシュ",
                highConfidence: true,
                to: &results,
                seen: &seen
            )

            appendExistingChildren(
                in: library.appendingPathComponent("LaunchAgents", isDirectory: true),
                whereName: { PathMatching.matchesBundlePrefixedName($0, bundleID: bundleID) && $0 != "\(bundleID).plist" },
                category: "LaunchAgent",
                highConfidence: true,
                to: &results,
                seen: &seen
            )

            appendExistingChildren(
                in: library.appendingPathComponent("LaunchDaemons", isDirectory: true),
                whereName: { PathMatching.matchesBundlePrefixedName($0, bundleID: bundleID) && $0 != "\(bundleID).plist" },
                category: "LaunchDaemon",
                highConfidence: true,
                to: &results,
                seen: &seen
            )
        }

        if appName.count >= 3, !hasConflictingInstalledApp(named: appName, excluding: appURL) {
            let lowConfidencePaths: [(URL, String)] = [
                (library.appendingPathComponent("Application Support/\(appName)", isDirectory: true), "Application Support"),
                (library.appendingPathComponent("Caches/\(appName)", isDirectory: true), "キャッシュ"),
                (library.appendingPathComponent("Logs/\(appName)", isDirectory: true), "ログ"),
            ]

            for (url, category) in lowConfidencePaths {
                appendExisting(url, category: category, highConfidence: false, to: &results, seen: &seen)
            }
        }

        return results.sorted { lhs, rhs in
            if lhs.isAppBundle != rhs.isAppBundle {
                return lhs.isAppBundle
            }
            if lhs.isHighConfidence != rhs.isHighConfidence {
                return lhs.isHighConfidence
            }
            return lhs.byteCount > rhs.byteCount
        }
    }

    /// Returns true when another installed app shares this display name,
    /// so name-based related-file guesses are too risky.
    private func hasConflictingInstalledApp(named appName: String, excluding appURL: URL) -> Bool {
        let searchRoots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications", isDirectory: true),
        ]
        let targetName = appName + ".app"
        let excluded = appURL.standardizedFileURL.path

        for root in searchRoots {
            guard let children = try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for child in children where child.lastPathComponent == targetName {
                if child.standardizedFileURL.path != excluded {
                    return true
                }
            }
        }

        return false
    }

    private func appendExisting(
        _ url: URL,
        category: String,
        highConfidence: Bool,
        to results: inout [RelatedFileCandidate],
        seen: inout Set<String>
    ) {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }

        let size: Int64
        if isDirectory.boolValue {
            size = directoryAllocatedSize(at: url) ?? 0
        } else {
            size = fileAllocatedSize(at: url) ?? 0
        }

        append(
            RelatedFileCandidate(
                url: url,
                byteCount: size,
                category: category,
                isAppBundle: false,
                isHighConfidence: highConfidence
            ),
            to: &results,
            seen: &seen
        )
    }

    private func appendExistingChildren(
        in directory: URL,
        whereName: (String) -> Bool,
        category: String,
        highConfidence: Bool,
        to results: inout [RelatedFileCandidate],
        seen: inout Set<String>
    ) {
        guard let children = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for child in children where whereName(child.lastPathComponent) {
            appendExisting(
                child,
                category: category,
                highConfidence: highConfidence,
                to: &results,
                seen: &seen
            )
        }
    }

    private func append(
        _ candidate: RelatedFileCandidate,
        to results: inout [RelatedFileCandidate],
        seen: inout Set<String>
    ) {
        guard !seen.contains(candidate.id) else { return }
        seen.insert(candidate.id)
        results.append(candidate)
    }

    private func fileAllocatedSize(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        if let total = values?.totalFileAllocatedSize {
            return Int64(total)
        }
        if let allocated = values?.fileAllocatedSize {
            return Int64(allocated)
        }
        return nil
    }

    private func directoryAllocatedSize(at url: URL) -> Int64? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        let keySet = Set(keys)
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return fileAllocatedSize(at: url)
        }

        var total: Int64 = 0
        var counted = 0
        let limit = 50_000

        while true {
            let finished: Bool = autoreleasepool {
                for _ in 0..<256 {
                    guard let next = enumerator.nextObject() else { return true }
                    counted += 1
                    if counted > limit { return true }
                    guard let fileURL = next as? URL else { continue }

                    let values = try? fileURL.resourceValues(forKeys: keySet)
                    guard values?.isRegularFile == true else { continue }

                    if let size = values?.totalFileAllocatedSize {
                        total += Int64(size)
                    } else if let size = values?.fileAllocatedSize {
                        total += Int64(size)
                    }
                }
                return false
            }
            if finished { break }
        }

        return total
    }
}
