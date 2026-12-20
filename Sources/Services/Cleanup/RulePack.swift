import Foundation

enum RuleGranularity: String, Codable, Sendable {
    /// Each rule path is one candidate.
    case directory
    /// Each direct child of a rule path is its own candidate.
    case children
    /// A dedicated analyzer (see `AnalyzerRegistry`) decides what the candidates are.
    case analyzer
}

struct RuleMethodDefinition: Codable, Hashable, Sendable {
    let command: [String]?
    let binaryCandidates: [String]?
    let trash: Bool?
}

struct RuleProcessDefinition: Codable, Hashable, Sendable {
    let names: [String]?
    let bundleIDs: [String]?
}

struct CleanupRule: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let tool: String
    let title: String?
    let detail: String?
    let category: RuleCategory
    let paths: [String]
    let tier: SafetyTier
    let granularity: RuleGranularity
    let methods: [RuleMethodDefinition]
    let process: RuleProcessDefinition?
    let disabled: Bool?
    let verified: String?
    var analyzer: String?
    var guidanceOnly: Bool? = nil
    var guidanceCommands: [String]? = nil

    var matcher: ToolProcessMatcher? {
        guard let process else { return nil }
        let matcher = ToolProcessMatcher(names: process.names ?? [], bundleIDs: process.bundleIDs ?? [])
        return matcher.isEmpty ? nil : matcher
    }

    func cleanupMethods() -> [CleanupMethod] {
        guard guidanceOnly != true else { return [] }
        return methods.compactMap { definition in
            if let command = definition.command, !command.isEmpty {
                // A command cleans the whole tool cache, so it only makes sense for whole directories.
                guard granularity == .directory else { return nil }
                return .command(CommandSpec(command: command, binaryCandidates: definition.binaryCandidates ?? []))
            }
            if definition.trash == true {
                return .trash
            }
            return nil
        }
    }
}

struct RulePack: Codable, Sendable {
    let schemaVersion: Int
    let rules: [CleanupRule]
}

enum RulePackError: Error, Equatable {
    case unsupportedSchema(Int)
}

enum RulePackLoader {
    static let supportedSchemaVersion = 1

    static func decode(_ data: Data) throws -> RulePack {
        let pack = try JSONDecoder().decode(RulePack.self, from: data)
        guard pack.schemaVersion == supportedSchemaVersion else {
            throw RulePackError.unsupportedSchema(pack.schemaVersion)
        }
        return pack
    }

    /// Merge by `id`: user rules replace built-in ones; `disabled` removes a rule.
    static func merge(builtin: [CleanupRule], user: [CleanupRule]) -> [CleanupRule] {
        var byID: [String: CleanupRule] = [:]
        var order: [String] = []
        for rule in builtin + user {
            if byID[rule.id] == nil { order.append(rule.id) }
            byID[rule.id] = rule
        }
        return order.compactMap { byID[$0] }.filter { $0.disabled != true }
    }

    /// Drops rules whose declared paths would violate the safety guard.
    static func validated(_ rules: [CleanupRule], guardian: AICacheSafetyGuard) -> (valid: [CleanupRule], rejectedIDs: [String]) {
        var valid: [CleanupRule] = []
        var rejected: [String] = []
        for rule in rules {
            let urls = expandedURLs(for: rule, home: guardian.home)
            if !urls.isEmpty, urls.allSatisfy(guardian.isValidTarget) {
                valid.append(rule)
            } else {
                rejected.append(rule.id)
            }
        }
        return (valid, rejected)
    }

    static func defaultUserRulesURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        AppSupportStorage.resolveFileURL(named: AppSupportStorage.rulesFilename, home: home)
    }

    static func loadDefault(home: URL, bundle: Bundle = .main, userRulesURL: URL? = nil) -> [CleanupRule] {
        var builtin: [CleanupRule] = []
        if let url = bundle.url(forResource: "builtin", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let pack = try? decode(data) {
            builtin = pack.rules
        }

        var user: [CleanupRule] = []
        let userURL = userRulesURL ?? defaultUserRulesURL(home: home)
        if let data = try? Data(contentsOf: userURL), let pack = try? decode(data) {
            user = pack.rules
        }

        let merged = merge(builtin: builtin, user: user)
        return validated(merged, guardian: AICacheSafetyGuard(home: home)).valid
    }

    /// Promotes a discovered directory into `rules.json` as a user-managed caution rule.
    @discardableResult
    static func appendUserRule(
        for url: URL,
        name: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        userRulesURL: URL? = nil
    ) throws -> CleanupRule? {
        let standardizedHome = home.standardizedFileURL
        let standardizedURL = url.standardizedFileURL
        let guardian = AICacheSafetyGuard(home: standardizedHome)
        guard guardian.isValidTarget(standardizedURL) else { return nil }

        let relativePath: String
        if standardizedURL.path.hasPrefix(standardizedHome.path + "/") {
            relativePath = "~/" + String(standardizedURL.path.dropFirst(standardizedHome.path.count + 1))
        } else {
            relativePath = standardizedURL.path
        }

        let slug = name.lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .reduce(into: "") { acc, ch in
                if ch == "-", acc.last == "-" { return }
                acc.append(ch)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let ruleID = "user.\(slug.isEmpty ? "cache" : slug)"

        let targetURL = userRulesURL ?? defaultUserRulesURL(home: standardizedHome)
        var existingRules: [CleanupRule] = []
        if let data = try? Data(contentsOf: targetURL), let pack = try? decode(data) {
            existingRules = pack.rules
        }

        if existingRules.contains(where: { $0.paths.contains(relativePath) || $0.id == ruleID }) {
            return existingRules.first(where: { $0.paths.contains(relativePath) || $0.id == ruleID })
        }

        let newRule = CleanupRule(
            id: ruleID,
            tool: name,
            title: nil,
            detail: "未分類から追加したキャッシュ",
            category: .devRuntime,
            paths: [relativePath],
            tier: .caution,
            granularity: .directory,
            methods: [RuleMethodDefinition(command: nil, binaryCandidates: nil, trash: true)],
            process: nil,
            disabled: nil,
            verified: nil,
            analyzer: nil
        )
        existingRules.append(newRule)

        let dir = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(RulePack(schemaVersion: supportedSchemaVersion, rules: existingRules))
        try data.write(to: targetURL, options: .atomic)
        return newRule
    }

    static func expandedURLs(for rule: CleanupRule, home: URL) -> [URL] {
        rule.paths.flatMap { expandBraces($0) }.map { expandTilde($0, home: home) }
    }

    static func expandTilde(_ path: String, home: URL) -> URL {
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home.appendingPathComponent(String(path.dropFirst(2))).standardizedFileURL
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    /// Expands the first `{a,b,c}` group recursively.
    static func expandBraces(_ path: String) -> [String] {
        guard let open = path.firstIndex(of: "{"),
              let close = path[open...].firstIndex(of: "}") else {
            return [path]
        }
        let prefix = String(path[..<open])
        let suffix = String(path[path.index(after: close)...])
        let options = path[path.index(after: open)..<close].split(separator: ",", omittingEmptySubsequences: false)
        return options.flatMap { expandBraces(prefix + $0 + suffix) }
    }
}
