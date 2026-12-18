import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: PopoverViewModel
    @ObservedObject var preferences: FukuroPreferences

    @State private var suggestions: [ProjectRootSuggestion] = []
    @State private var isLoadingSuggestions = true
    @State private var rules: [CleanupRule] = []

    var body: some View {
        Form {
            generalSection
            notificationsSection
            autoCleanSection
            trashSection
            projectFoldersSection
            rulesSection
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 660)
        .onAppear {
            viewModel.refreshLaunchAtLoginStatus()
            loadRules()
        }
        .task { await loadSuggestions() }
    }

    private var generalSection: some View {
        Section("一般") {
            Toggle(
                "ログイン時に起動",
                isOn: Binding(
                    get: { viewModel.launchAtLoginStatus == .enabled },
                    set: { viewModel.setLaunchAtLogin(enabled: $0) }
                )
            )
            .disabled(viewModel.launchAtLoginStatus == .requiresApproval)

            if viewModel.launchAtLoginStatus == .requiresApproval {
                HStack {
                    Text("システム設定での承認が必要です").font(.caption).foregroundStyle(.secondary)
                    Button("設定を開く", action: viewModel.openLoginItemsSettings).controlSize(.small)
                }
            }

            if let error = viewModel.launchAtLoginError {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            Picker("モデルを「更新なし」とみなす日数", selection: $preferences.staleDays) {
                ForEach(FukuroPreferences.staleDayOptions, id: \.self) { Text("\($0) 日").tag($0) }
            }
        }
    }

    private var notificationsSection: some View {
        Section("定期チェックと通知") {
            Picker("定期 AI キャッシュスキャン", selection: $preferences.backgroundScanSchedule) {
                ForEach(BackgroundScanSchedule.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            Toggle(
                "容量低下・急増時にローカル通知を送る",
                isOn: Binding(
                    get: { preferences.notificationsEnabled },
                    set: { isOn in
                        preferences.notificationsEnabled = isOn
                        if isOn {
                            Task { await LocalNotifier.requestAuthorizationIfNeeded() }
                        }
                    }
                )
            )
            Text("空き容量 20 GB（または 10%）未満、7日間で +5 GB 以上の急増、または安全に整理できる量が 10 GB 以上になったときに通知します（同種アラートは解除されるまで 7 日間再通知しません）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var autoCleanSection: some View {
        Section("自動クリーン") {
            Toggle("バックグラウンドで安全キャッシュを自動整理する", isOn: $preferences.autoCleanEnabled)
            Text("オンにすると、定期チェック時に合計 100 MB 以上かつ下で選んだ「安全」ルールだけを自動整理します。実行中のツールはスキップされ、完全削除は行いません。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if preferences.autoCleanEnabled {
                let safeRules = rules.filter { $0.tier == .safe && $0.guidanceOnly != true }
                HStack(spacing: 8) {
                    Button("すべてオン") {
                        preferences.autoCleanRuleIDs = Set(safeRules.map(\.id))
                    }
                    Button("すべてオフ") {
                        preferences.autoCleanRuleIDs = []
                    }
                    Spacer()
                }
                .controlSize(.small)

                ForEach(safeRules) { rule in
                    Toggle(isOn: binding(forAutoCleanRule: rule.id)) {
                        Text("\(rule.tool) · \(rule.detail ?? rule.id)")
                            .font(.caption)
                            .lineLimit(1)
                    }
                }

                HStack {
                    Button("今すぐ自動クリーンを実行") {
                        Task { await viewModel.runAutoCleanupNow() }
                    }
                    .controlSize(.small)
                    .disabled(viewModel.isAIInteractionLocked || preferences.autoCleanRuleIDs.isEmpty)
                    Spacer()
                }
            }

            if !viewModel.autoCleanupLogSummaries.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("最近の実行ログ")
                        .font(.caption.weight(.semibold))
                        .padding(.top, 2)
                    ForEach(viewModel.autoCleanupLogSummaries.prefix(5)) { entry in
                        HStack(spacing: 8) {
                            Text(entry.headlineText)
                                .font(.caption2)
                                .foregroundStyle(entry.hasError ? .red : .primary)
                                .lineLimit(1)
                            Spacer()
                            Text(entry.dateText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var trashSection: some View {
        Section("ゴミ箱") {
            Toggle("Fukuro がゴミ箱に入れた項目の完全削除を許可", isOn: $preferences.allowPurgingFukuroTrash)
            Text("オンにすると、Fukuro がゴミ箱へ移動した項目だけを完全に削除できます。あなた自身がゴミ箱に入れたファイルには触れません。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var projectFoldersSection: some View {
        Section("プロジェクトフォルダ") {
            Text("放置された依存フォルダ（node_modules など）を探すフォルダです。チェックしたフォルダの中だけを調べます。変更は次回のスキャンから反映されます。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(folderRows) { row in
                Toggle(isOn: binding(forFolder: row.path)) {
                    HStack {
                        Text(displayPath(row.path)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if row.projectCount > 0 {
                            Text("AI が作業したプロジェクト \(row.projectCount) 件")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if isLoadingSuggestions {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("AI ツールの履歴から候補を探しています…").font(.caption).foregroundStyle(.secondary)
                }
            }

            Button("フォルダを追加…", action: addFolder)
        }
    }

    private var rulesSection: some View {
        Section("ルール") {
            ForEach(rules) { rule in
                Toggle(isOn: binding(forRule: rule.id)) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(rule.tool) · \(rule.detail ?? rule.id)").font(.caption).lineLimit(1)
                        Text(rule.paths.first ?? "").font(.system(size: 10)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            Button("ユーザールールのフォルダを開く") {
                let folder = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/Sukima", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(folder)
            }
        }
    }

    // MARK: - Folder rows

    private struct FolderRow: Identifiable {
        let path: String
        let projectCount: Int
        var id: String { path }
    }

    /// Suggestions first, then folders the user picked by hand.
    private var folderRows: [FolderRow] {
        var rows = suggestions.map { FolderRow(path: $0.path, projectCount: $0.projectCount) }
        for path in preferences.projectRoots where !rows.contains(where: { $0.path == path }) {
            rows.append(FolderRow(path: path, projectCount: 0))
        }
        return rows
    }

    private func binding(forFolder path: String) -> Binding<Bool> {
        Binding(
            get: { preferences.projectRoots.contains(path) },
            set: { isOn in
                if isOn {
                    if !preferences.projectRoots.contains(path) { preferences.projectRoots.append(path) }
                } else {
                    preferences.projectRoots.removeAll { $0 == path }
                }
            }
        )
    }

    private func binding(forRule id: String) -> Binding<Bool> {
        Binding(
            get: { !preferences.disabledRuleIDs.contains(id) },
            set: { isOn in
                if isOn { preferences.disabledRuleIDs.remove(id) } else { preferences.disabledRuleIDs.insert(id) }
            }
        )
    }

    private func binding(forAutoCleanRule id: String) -> Binding<Bool> {
        Binding(
            get: { preferences.autoCleanRuleIDs.contains(id) },
            set: { isOn in
                if isOn { preferences.autoCleanRuleIDs.insert(id) } else { preferences.autoCleanRuleIDs.remove(id) }
            }
        )
    }

    private func displayPath(_ path: String) -> String {
        path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.prompt = "追加"
        guard panel.runModal() == .OK, let url = panel.url?.standardizedFileURL else { return }

        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        // $HOME itself would make every folder a search root.
        guard url.path != home.path, url.path.hasPrefix(home.path + "/") else { return }
        if !preferences.projectRoots.contains(url.path) { preferences.projectRoots.append(url.path) }
    }

    private func loadSuggestions() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        suggestions = await Task.detached { ProjectRootSuggester(home: home).suggest() }.value
        isLoadingSuggestions = false
    }

    private func loadRules() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        rules = RulePackLoader.loadDefault(home: home)
    }
}
