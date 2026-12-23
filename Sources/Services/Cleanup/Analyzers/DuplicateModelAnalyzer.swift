import CryptoKit
import Darwin
import Foundation

struct DuplicateModelFile: Identifiable, Equatable, Sendable {
    let url: URL
    let toolName: String
    let displayName: String
    let bytes: Int64

    var id: String { url.standardizedFileURL.path }
}

struct DuplicateModelGroup: Identifiable, Equatable, Sendable {
    let id: String
    let fileSize: Int64
    let files: [DuplicateModelFile]

    /// Bytes that can be reclaimed by keeping one copy and removing the rest.
    var wastedBytes: Int64 {
        guard files.count > 1 else { return 0 }
        return fileSize * Int64(files.count - 1)
    }
}

/// Finds identical large model files across Ollama, Hugging Face, LM Studio, and MLX caches.
struct DuplicateModelAnalyzer: Sendable {
    static let defaultMinimumFileBytes: Int64 = 1_000_000_000
    static let partialHashChunkSize = 16 * 1024 * 1024

    struct SearchRoot: Sendable {
        let toolName: String
        let url: URL
    }

    let roots: [SearchRoot]
    let minimumFileBytes: Int64

    init(home: URL, minimumFileBytes: Int64 = defaultMinimumFileBytes) {
        let h = home.standardizedFileURL
        self.roots = [
            SearchRoot(toolName: "Ollama", url: h.appendingPathComponent(".ollama/models/blobs", isDirectory: true)),
            SearchRoot(toolName: "Hugging Face", url: h.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)),
            SearchRoot(toolName: "LM Studio", url: h.appendingPathComponent(".lmstudio/models", isDirectory: true)),
            SearchRoot(toolName: "MLX", url: h.appendingPathComponent(".cache/mlx", isDirectory: true)),
        ]
        self.minimumFileBytes = minimumFileBytes
    }

    init(roots: [SearchRoot], minimumFileBytes: Int64 = defaultMinimumFileBytes) {
        self.roots = roots
        self.minimumFileBytes = minimumFileBytes
    }

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    func findDuplicates(fileManager: FileManager = .default) -> [DuplicateModelGroup] {
        var seenInodes = Set<FileIdentity>()
        var bySize: [Int64: [DuplicateModelFile]] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let keySet = Set(keys)

        for root in roots {
            guard fileManager.fileExists(atPath: root.url.path) else { continue }
            guard let enumerator = fileManager.enumerator(
                at: root.url,
                includingPropertiesForKeys: keys,
                options: [],
                errorHandler: { _, _ in true }
            ) else { continue }

            while true {
                let finished: Bool = autoreleasepool {
                    for _ in 0..<256 {
                        guard let next = enumerator.nextObject() else { return true }
                        guard let fileURL = next as? URL else { continue }
                        guard let values = try? fileURL.resourceValues(forKeys: keySet),
                              values.isSymbolicLink != true,
                              values.isRegularFile == true,
                              let size = values.fileSize.map(Int64.init),
                              size >= minimumFileBytes else { continue }

                        let standardized = fileURL.standardizedFileURL
                        if let identity = fileIdentity(at: standardized) {
                            guard seenInodes.insert(identity).inserted else { continue }
                        }

                        let file = DuplicateModelFile(
                            url: standardized,
                            toolName: root.toolName,
                            displayName: displayName(for: standardized, root: root),
                            bytes: size
                        )
                        bySize[size, default: []].append(file)
                    }
                    return false
                }
                if finished { break }
            }
        }

        var groups: [DuplicateModelGroup] = []
        for (size, files) in bySize where files.count >= 2 {
            var byHash: [String: [DuplicateModelFile]] = [:]
            for file in files {
                guard let hash = autoreleasepool(invoking: { Self.partialHash(of: file.url, fileSize: size) }) else { continue }
                byHash[hash, default: []].append(file)
            }

            for (hash, matched) in byHash where matched.count >= 2 {
                let sorted = matched.sorted { $0.url.path < $1.url.path }
                groups.append(DuplicateModelGroup(id: "\(size)-\(hash)", fileSize: size, files: sorted))
            }
        }

        return groups.sorted { $0.wastedBytes > $1.wastedBytes }
    }

    static func partialHash(of url: URL, fileSize: Int64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunk = partialHashChunkSize
        let bufferSize = 1024 * 1024

        func hashRange(byteCount: Int64) -> Bool {
            var remaining = byteCount
            while remaining > 0 {
                let toRead = Int(min(Int64(bufferSize), remaining))
                let readCount: Int = autoreleasepool {
                    guard let data = try? handle.read(upToCount: toRead), !data.isEmpty else {
                        return 0
                    }
                    hasher.update(data: data)
                    return data.count
                }
                guard readCount > 0 else { return remaining == 0 }
                remaining -= Int64(readCount)
            }
            return true
        }

        if fileSize <= Int64(chunk * 2) {
            while true {
                let readCount: Int = autoreleasepool {
                    guard let data = try? handle.read(upToCount: bufferSize), !data.isEmpty else { return 0 }
                    hasher.update(data: data)
                    return data.count
                }
                if readCount == 0 { break }
            }
        } else {
            guard hashRange(byteCount: Int64(chunk)) else { return nil }
            do {
                try handle.seek(toOffset: UInt64(fileSize - Int64(chunk)))
                guard hashRange(byteCount: Int64(chunk)) else { return nil }
            } catch {
                return nil
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func fileIdentity(at url: URL) -> FileIdentity? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return FileIdentity(device: st.st_dev, inode: st.st_ino)
    }

    private func displayName(for url: URL, root: SearchRoot) -> String {
        let components = url.pathComponents
        if root.toolName == "Hugging Face",
           let repoComponent = components.first(where: { $0.hasPrefix("models--") }) {
            return "\(HuggingFaceNaming.displayName(for: repoComponent)) / \(url.lastPathComponent)"
        }
        return url.lastPathComponent
    }
}
