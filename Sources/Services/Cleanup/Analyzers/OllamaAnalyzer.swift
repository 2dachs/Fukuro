import Foundation

/// Per-model view of `~/.ollama/models`. Blobs are content-addressed and shared,
/// so a model's reclaimable size counts only the blobs no other model references.
struct OllamaAnalyzer: CandidateAnalyzer {
    private static let defaultHost = "registry.ollama.ai"
    private static let binaries = [
        "/usr/local/bin/ollama", "/opt/homebrew/bin/ollama",
        "/Applications/Ollama.app/Contents/Resources/ollama",
    ]

    private struct Model {
        let url: URL
        let name: String
        let blobNames: Set<String>
        let date: Date?
    }

    func analyze(rule: CleanupRule, root: URL, context: AnalyzerContext) -> [CleanupCandidate] {
        let manifestsRoot = root.appendingPathComponent("manifests").standardizedFileURL
        let blobsRoot = root.appendingPathComponent("blobs")
        let rootComponents = manifestsRoot.pathComponents.count

        guard let enumerator = FileManager.default.enumerator(
            at: manifestsRoot, includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [] }

        var models: [Model] = []
        var hadParseFailure = false

        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                hadParseFailure = true
                continue
            }

            var digests: [String] = []
            if let config = json["config"] as? [String: Any], let digest = config["digest"] as? String {
                digests.append(digest)
            }
            for layer in (json["layers"] as? [[String: Any]]) ?? [] {
                if let digest = layer["digest"] as? String { digests.append(digest) }
            }
            // A crafted manifest must never be able to point outside `blobs/`.
            let blobNames = Set(digests.compactMap(Self.blobName(forDigest:)))

            let relative = Array(url.standardizedFileURL.pathComponents.dropFirst(rootComponents))
            models.append(Model(
                url: url.standardizedFileURL,
                name: Self.displayName(from: relative),
                blobNames: blobNames,
                date: AnalyzerSupport.modificationDate(url)
            ))
        }

        var referenceCount: [String: Int] = [:]
        for model in models {
            for name in model.blobNames { referenceCount[name, default: 0] += 1 }
        }

        var result: [CleanupCandidate] = []

        // Tags that point at exactly the same data (e.g. `latest` and `7b`) are one deletion unit:
        // removing only one of them would free nothing.
        var groups: [Set<String>: [Model]] = [:]
        for model in models { groups[model.blobNames, default: []].append(model) }

        for (blobNames, members) in groups.sorted(by: { $0.value[0].url.path < $1.value[0].url.path }) {
            let exclusive = blobNames.sorted()
                .filter { referenceCount[$0] == members.count }
                .map { blobsRoot.appendingPathComponent($0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            let bytes = exclusive.reduce(Int64(0)) { $0 + AnalyzerSupport.fileSize($1) }
            guard bytes > 0 else { continue }

            let sorted = members.sorted { $0.name < $1.name }
            let names = sorted.map(\.name)
            let spec = CommandSpec(command: ["ollama", "rm"] + names, binaryCandidates: Self.binaries)
            result.append(AnalyzerSupport.candidate(
                rule: rule,
                key: sorted[0].url.path,
                title: names.joined(separator: ", "),
                detail: members.count > 1 ? "同じデータを指すタグをまとめています" : "他のモデルと共有していない分のサイズです",
                tier: .redownloadable,
                urls: sorted.map(\.url) + exclusive,
                bytes: bytes,
                lastUsed: members.compactMap(\.date).max(),
                methods: [.command(spec)],
                reason: .model,
                prefersCommand: true
            ))
        }

        // Unreferenced blobs (e.g. interrupted downloads) are only reported when every
        // manifest was understood AND Ollama is not currently running (to avoid touching active downloads).
        let ollamaRunning = context.running.matches(rule.matcher)
            || context.running.matches(ToolProcessMatcher(names: ["ollama"]))
        if !models.isEmpty, !hadParseFailure, !ollamaRunning {
            let referenced = Set(referenceCount.keys)
            let orphans = AnalyzerSupport.children(of: blobsRoot).filter { !referenced.contains($0.lastPathComponent) }
            let bytes = orphans.reduce(Int64(0)) { $0 + AnalyzerSupport.fileSize($1) }
            if bytes > 0 {
                result.append(AnalyzerSupport.candidate(
                    rule: rule,
                    key: "unused-blobs",
                    title: "未使用のデータ（\(orphans.count) 件）",
                    detail: "どのモデルからも参照されていません（中断したダウンロードなど）",
                    tier: .safe,
                    urls: orphans.map(\.standardizedFileURL),
                    bytes: bytes,
                    lastUsed: orphans.compactMap(AnalyzerSupport.modificationDate).max(),
                    methods: [.trash],
                    reason: .unusedBlob
                ))
            }
        }
        return result
    }

    /// `sha256:abc…` -> `sha256-abc…`; anything that is not a plain hex digest is rejected.
    static func blobName(forDigest digest: String) -> String? {
        let parts = digest.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == "sha256",
              !parts[1].isEmpty, parts[1].allSatisfy({ $0.isHexDigit }) else { return nil }
        return "sha256-" + parts[1]
    }

    /// `[host, namespace, name, tag]` -> `name:tag` (or `namespace/name:tag`, `host/…`).
    static func displayName(from components: [String]) -> String {
        guard let tag = components.last else { return "" }
        let path = components.dropLast()
        let name = path.last ?? ""
        let namespace = path.dropLast().last
        let host = path.dropLast(2).last

        var parts: [String] = []
        if host == nil || host == defaultHost {
            // Default registry: `library/` is implied.
            if let namespace, namespace != "library" { parts.append(namespace) }
        } else {
            if let host { parts.append(host) }
            if let namespace { parts.append(namespace) }
        }
        parts.append(name)
        return parts.joined(separator: "/") + ":" + tag
    }
}
