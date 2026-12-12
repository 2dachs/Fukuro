import Foundation

@MainActor
final class SukimaPreferences: ObservableObject {
    private enum Key {
        static let allowPurging = "allowPurgingSukimaTrash"
    }

    private let defaults: UserDefaults

    /// 既定はオフ。オンのときだけ「Sukima がゴミ箱に入れた項目の完全削除」を出す。
    @Published var allowPurgingSukimaTrash: Bool {
        didSet { defaults.set(allowPurgingSukimaTrash, forKey: Key.allowPurging) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.allowPurgingSukimaTrash = defaults.bool(forKey: Key.allowPurging)
    }
}
