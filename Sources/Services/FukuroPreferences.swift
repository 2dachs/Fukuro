import Foundation

enum BackgroundScanSchedule: String, CaseIterable, Identifiable, Sendable {
    case off
    case daily
    case weekly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "オフ"
        case .daily: return "毎日"
        case .weekly: return "毎週"
        }
    }

    var intervalSeconds: TimeInterval? {
        switch self {
        case .off: return nil
        case .daily: return 24 * 3600
        case .weekly: return 7 * 24 * 3600
        }
    }
}

@MainActor
final class FukuroPreferences: ObservableObject {
    static let legacyBundleIdentifier = "com.local.sukima"

    private enum Key {
        static let allowPurging = "allowPurgingSukimaTrash"
        static let staleDays = "staleDays"
        static let projectRoots = "projectRoots"
        static let disabledRuleIDs = "disabledRuleIDs"
        static let backgroundScanSchedule = "backgroundScanSchedule"
        static let notificationsEnabled = "notificationsEnabled"
        static let autoCleanEnabled = "autoCleanEnabled"
        static let autoCleanRuleIDs = "autoCleanRuleIDs"
        static let ignoredUnknownCachePaths = "ignoredUnknownCachePaths"
        static let didMigrateLegacyDefaults = "didMigrateFromLegacySukimaDefaults"

        static let migratableKeys: [String] = [
            allowPurging,
            staleDays,
            projectRoots,
            disabledRuleIDs,
            backgroundScanSchedule,
            notificationsEnabled,
            autoCleanEnabled,
            autoCleanRuleIDs,
            ignoredUnknownCachePaths,
        ]
    }

    static let staleDayOptions = [30, 60, 90]

    private let defaults: UserDefaults

    /// 既定はオフ。オンのときだけ「Fukuro がゴミ箱に入れた項目の完全削除」を出す。
    @Published var allowPurgingFukuroTrash: Bool {
        didSet { defaults.set(allowPurgingFukuroTrash, forKey: Key.allowPurging) }
    }

    /// これ以上更新されていないモデルを「未使用」とみなす日数。
    @Published var staleDays: Int {
        didSet { defaults.set(staleDays, forKey: Key.staleDays) }
    }

    /// ユーザーが承認した、worktree・依存フォルダを探すフォルダ。
    @Published var projectRoots: [String] {
        didSet { defaults.set(projectRoots, forKey: Key.projectRoots) }
    }

    @Published var disabledRuleIDs: Set<String> {
        didSet { defaults.set(Array(disabledRuleIDs).sorted(), forKey: Key.disabledRuleIDs) }
    }

    /// 定期 AI キャッシュスキャンの間隔（既定は毎日）。
    @Published var backgroundScanSchedule: BackgroundScanSchedule {
        didSet { defaults.set(backgroundScanSchedule.rawValue, forKey: Key.backgroundScanSchedule) }
    }

    /// 警告時のローカル通知を許可するかどうか（既定はオフ）。
    @Published var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Key.notificationsEnabled) }
    }

    /// 既定はオフ。オンのときだけ、選択された安全ルールをバックグラウンドで自動整理する。
    @Published var autoCleanEnabled: Bool {
        didSet { defaults.set(autoCleanEnabled, forKey: Key.autoCleanEnabled) }
    }

    /// 自動クリーンの対象にするルール ID（🟢 安全ルールのみ実行される）。
    @Published var autoCleanRuleIDs: Set<String> {
        didSet { defaults.set(Array(autoCleanRuleIDs).sorted(), forKey: Key.autoCleanRuleIDs) }
    }

    /// 未知キャッシュ一覧でユーザーが非表示にしたパス。
    @Published var ignoredUnknownCachePaths: Set<String> {
        didSet { defaults.set(Array(ignoredUnknownCachePaths).sorted(), forKey: Key.ignoredUnknownCachePaths) }
    }

    /// Copies unset preference keys once from the legacy `com.local.sukima` domain into `target`.
    /// Never overwrites keys already present in `target` and never mutates `legacy`.
    @discardableResult
    static func migrateFromLegacyDefaultsIfNeeded(
        into target: UserDefaults,
        from legacy: UserDefaults?
    ) -> Bool {
        guard !target.bool(forKey: Key.didMigrateLegacyDefaults) else { return false }
        defer { target.set(true, forKey: Key.didMigrateLegacyDefaults) }

        guard let legacy, legacy !== target else { return false }

        var copiedAny = false
        for key in Key.migratableKeys {
            guard target.object(forKey: key) == nil else { continue }
            guard let value = legacy.object(forKey: key) else { continue }
            target.set(value, forKey: key)
            copiedAny = true
        }
        return copiedAny
    }

    init(
        defaults: UserDefaults = .standard,
        legacyDefaults: UserDefaults? = nil
    ) {
        self.defaults = defaults

        if let explicitLegacy = legacyDefaults {
            Self.migrateFromLegacyDefaultsIfNeeded(into: defaults, from: explicitLegacy)
        } else if defaults === UserDefaults.standard,
                  Bundle.main.bundleIdentifier != Self.legacyBundleIdentifier {
            Self.migrateFromLegacyDefaultsIfNeeded(
                into: defaults,
                from: UserDefaults(suiteName: Self.legacyBundleIdentifier)
            )
        }

        self.allowPurgingFukuroTrash = defaults.bool(forKey: Key.allowPurging)

        let storedDays = defaults.integer(forKey: Key.staleDays)
        self.staleDays = Self.staleDayOptions.contains(storedDays) ? storedDays : 90

        self.projectRoots = defaults.stringArray(forKey: Key.projectRoots) ?? []
        self.disabledRuleIDs = Set(defaults.stringArray(forKey: Key.disabledRuleIDs) ?? [])

        if let rawSchedule = defaults.string(forKey: Key.backgroundScanSchedule),
           let parsed = BackgroundScanSchedule(rawValue: rawSchedule) {
            self.backgroundScanSchedule = parsed
        } else {
            self.backgroundScanSchedule = .daily
        }

        self.notificationsEnabled = defaults.bool(forKey: Key.notificationsEnabled)
        self.autoCleanEnabled = defaults.bool(forKey: Key.autoCleanEnabled)
        self.autoCleanRuleIDs = Set(defaults.stringArray(forKey: Key.autoCleanRuleIDs) ?? [])
        self.ignoredUnknownCachePaths = Set(defaults.stringArray(forKey: Key.ignoredUnknownCachePaths) ?? [])
    }

    var projectRootURLs: [URL] {
        projectRoots.map { URL(fileURLWithPath: $0) }
    }
}
