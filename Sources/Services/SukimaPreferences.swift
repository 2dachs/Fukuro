import Foundation

@MainActor
final class SukimaPreferences: ObservableObject {
    private enum Key {
        static let allowPurging = "allowPurgingSukimaTrash"
        static let staleDays = "staleDays"
        static let projectRoots = "projectRoots"
        static let disabledRuleIDs = "disabledRuleIDs"
    }

    static let staleDayOptions = [30, 60, 90]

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

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.allowPurgingSukimaTrash = defaults.bool(forKey: Key.allowPurging)
        let storedDays = defaults.integer(forKey: Key.staleDays)
        self.staleDays = SukimaPreferences.staleDayOptions.contains(storedDays) ? storedDays : 90
        self.projectRoots = defaults.stringArray(forKey: Key.projectRoots) ?? []
        self.disabledRuleIDs = Set(defaults.stringArray(forKey: Key.disabledRuleIDs) ?? [])
    }

    var projectRootURLs: [URL] {
        projectRoots.map { URL(fileURLWithPath: $0) }
    }
}
