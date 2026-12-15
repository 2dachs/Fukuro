import Foundation

@MainActor
final class SukimaPreferences: ObservableObject {
    private enum Key {
        static let allowPurging = "allowPurgingSukimaTrash"
        static let staleDays = "staleDays"
        static let projectRoots = "projectRoots"
        static let disabledRuleIDs = "disabledRuleIDs"
        static let lowDiskThresholdGB = "lowDiskThresholdGB"
        static let dailyGrowthThresholdGB = "dailyGrowthThresholdGB"
        static let notificationsEnabled = "notificationsEnabled"
        static let autoCleanEnabled = "autoCleanEnabled"
        static let autoCleanRuleIDs = "autoCleanRuleIDs"
        static let ignoredUnknownCachePaths = "ignoredUnknownCachePaths"
        static let commandIMEEnabled = "commandIMEEnabled"
    }

    static let staleDayOptions = [30, 60, 90]
    static let lowDiskThresholdOptions = [10, 15, 20, 30, 50]
    static let dailyGrowthThresholdOptions = [3, 5, 10, 20]

    private let defaults: UserDefaults

    /// 既定はオフ。オンのときだけ「Sukima がゴミ箱に入れた項目の完全削除」を出す。
    @Published var allowPurgingSukimaTrash: Bool {
        didSet { defaults.set(allowPurgingSukimaTrash, forKey: Key.allowPurging) }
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

    /// 空き容量がこの値を下回ると警告する（GB）。
    @Published var lowDiskThresholdGB: Int {
        didSet { defaults.set(lowDiskThresholdGB, forKey: Key.lowDiskThresholdGB) }
    }

    /// AI キャッシュが 1 日でこの値以上増えると警告する（GB）。
    @Published var dailyGrowthThresholdGB: Int {
        didSet { defaults.set(dailyGrowthThresholdGB, forKey: Key.dailyGrowthThresholdGB) }
    }

    /// 警告時のローカル通知を許可するかどうか。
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

    /// 既定はオフ。オンのとき、左 Command 単押しで英語・右 Command 単押しで日本語へ切り替える。
    @Published var commandIMEEnabled: Bool {
        didSet { defaults.set(commandIMEEnabled, forKey: Key.commandIMEEnabled) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.allowPurgingSukimaTrash = defaults.bool(forKey: Key.allowPurging)

        let storedDays = defaults.integer(forKey: Key.staleDays)
        self.staleDays = Self.staleDayOptions.contains(storedDays) ? storedDays : 90

        self.projectRoots = defaults.stringArray(forKey: Key.projectRoots) ?? []
        self.disabledRuleIDs = Set(defaults.stringArray(forKey: Key.disabledRuleIDs) ?? [])

        let storedLowDisk = defaults.integer(forKey: Key.lowDiskThresholdGB)
        self.lowDiskThresholdGB = Self.lowDiskThresholdOptions.contains(storedLowDisk) ? storedLowDisk : 15

        let storedGrowth = defaults.integer(forKey: Key.dailyGrowthThresholdGB)
        self.dailyGrowthThresholdGB = Self.dailyGrowthThresholdOptions.contains(storedGrowth) ? storedGrowth : 5

        if defaults.object(forKey: Key.notificationsEnabled) == nil {
            self.notificationsEnabled = true
        } else {
            self.notificationsEnabled = defaults.bool(forKey: Key.notificationsEnabled)
        }

        self.autoCleanEnabled = defaults.bool(forKey: Key.autoCleanEnabled)
        self.autoCleanRuleIDs = Set(defaults.stringArray(forKey: Key.autoCleanRuleIDs) ?? [])
        self.ignoredUnknownCachePaths = Set(defaults.stringArray(forKey: Key.ignoredUnknownCachePaths) ?? [])
        self.commandIMEEnabled = defaults.bool(forKey: Key.commandIMEEnabled)
    }

    var projectRootURLs: [URL] {
        projectRoots.map { URL(fileURLWithPath: $0) }
    }
}
