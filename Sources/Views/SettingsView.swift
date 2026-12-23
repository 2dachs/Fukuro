import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: PopoverViewModel
    @ObservedObject var preferences: FukuroPreferences

    @State private var suggestions: [ProjectRootSuggestion] = []
    @State private var isLoadingSuggestions = true
    @State private var rules: [CleanupRule] = []
    @State private var ruleSearchText = ""
    @State private var expandedTools: Set<String> = []
    @State private var expandedAutoCleanTools: Set<String> = []

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("一般", systemImage: "gearshape") }

            autoCleanTab
                .tabItem { Label("自動クリーン", systemImage: "sparkles") }

            scanTargetsTab
                .tabItem { Label("スキャン対象", systemImage: "folder") }
        }
        .frame(width: 540, height: 480)
        .onAppear {
            viewModel.refreshLaunchAtLoginStatus()
            loadRules()
        }
        .task { await loadSuggestions() }
    }

    // MARK: - General

    private var generalTab: some View {
        Form {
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
                        Text("システム設定での承認が必要です").font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("設定を開く", action: viewModel.openLoginItemsSettings).controlSize(.small)
                    }
                }

                if let error = viewModel.launchAtLoginError {
                    Text(error).font(.system(size: 11)).foregroundStyle(.red)
                }

                Picker("モデルを「更新なし」とみなす日数", selection: $preferences.staleDays) {
                    ForEach(FukuroPreferences.staleDayOptions, id: \.self) { Text("\($0) 日").tag($0) }
                }
            }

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
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("ゴミ箱") {
                Toggle("Fukuro がゴミ箱に入れた項目の完全削除を許可", isOn: $preferences.allowPurgingFukuroTrash)
                Text("オンにすると、Fukuro がゴミ箱へ移動した項目だけを完全に削除できます。あなた自身がゴミ箱に入れたファイルには触れません。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Auto clean

    private var autoCleanTab: some View {
        // Only rules that can go to the Trash run unattended.
        let safeRules = rules.filter { $0.tier == .safe && $0.cleanupMethods().contains(.trash) }
        let selectedCount = preferences.autoCleanRuleIDs.intersection(safeRules.map(\.id)).count
        let grouped = groupRulesByTool(safeRules)

        return Form {
            Section("自動クリーン") {
                Toggle("バックグラウンドで安全キャッシュを自動整理する", isOn: $preferences.autoCleanEnabled)
                Text("オンにすると、定期チェック時に、下で選んだ「安全」ルールの合計が 100 MB 以上ならゴミ箱へ移動します。公式コマンドは使わず、完全削除もしません。実行中のツールはスキップします。空き容量はゴミ箱を空にするまで増えません。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if preferences.autoCleanEnabled {
                    HStack(spacing: 8) {
                        Button("すべてオン") {
                            preferences.autoCleanRuleIDs = Set(safeRules.map(\.id))
                        }
                        Button("すべてオフ") {
                            preferences.autoCleanRuleIDs = []
                        }
                        Spacer()
                        Button("今すぐ実行") {
                            Task { await viewModel.runAutoCleanupNow() }
                        }
                        .disabled(viewModel.isAIInteractionLocked || preferences.autoCleanRuleIDs.isEmpty)
                    }
                    .controlSize(.small)
                }
            }

            if preferences.autoCleanEnabled {
                Section("対象ルール（安全ティアでゴミ箱へ移動できるもの · \(selectedCount) / \(safeRules.count) 件）") {
                    ForEach(grouped, id: \.tool) { group in
                        DisclosureGroup(
                            isExpanded: binding(for: group.tool, in: $expandedAutoCleanTools)
                        ) {
                            ForEach(group.rules) { rule in
                                Toggle(isOn: binding(forAutoCleanRule: rule.id)) {
                                    Text(rule.detail ?? rule.id)
                                        .font(.system(size: 12))
                                        .lineLimit(1)
                                }
                            }
                        } label: {
                            let enabledCount = group.rules.filter { preferences.autoCleanRuleIDs.contains($0.id) }.count
                            HStack {
                                Text(group.tool)
                                    .font(.system(size: 12, weight: .medium))
                                Spacer()
                                Text("\(enabledCount) / \(group.rules.count) 件")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                }
            }

            if !viewModel.autoCleanupLogSummaries.isEmpty {
                Section("最近の実行ログ") {
                    ForEach(viewModel.autoCleanupLogSummaries.prefix(5)) { entry in
                        HStack(spacing: 8) {
                            Text(entry.headlineText)
                                .font(.system(size: 11))
                                .foregroundStyle(entry.hasError ? .red : .primary)
                                .lineLimit(1)
                            Spacer()
                            Text(entry.dateText)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Scan targets & rules

    private var scanTargetsTab: some View {
        let filteredRules = rules.filter { rule in
            let query = ruleSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return true }
            return rule.tool.localizedCaseInsensitiveContains(query)
                || rule.id.localizedCaseInsensitiveContains(query)
                || (rule.detail?.localizedCaseInsensitiveContains(query) ?? false)
        }
        let grouped = groupRulesByTool(filteredRules)

        return Form {
            Section("プロジェクトフォルダ") {
                Text("放置された依存フォルダ（node_modules など）を探すフォルダです。チェックしたフォルダの中だけを調べます。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(folderRows) { row in
                    Toggle(isOn: binding(forFolder: row.path)) {
                        HStack {
                            Text(displayPath(row.path)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if row.projectCount > 0 {
                                Text("プロジェクト \(row.projectCount) 件")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if isLoadingSuggestions {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("AI ツールの履歴から候補を探しています…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Button("フォルダを追加…", action: addFolder)
            }

            Section("ルール（\(rules.count) 件）") {
                TextField("ツール名やルール名で絞り込み", text: $ruleSearchText)
                    .textFieldStyle(.roundedBorder)

                ForEach(grouped, id: \.tool) { group in
                    DisclosureGroup(
                        isExpanded: binding(for: group.tool, in: $expandedTools, expandOnSearch: true)
                    ) {
                        ForEach(group.rules) { rule in
                            Toggle(isOn: binding(forRule: rule.id)) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(rule.detail ?? rule.id)
                                        .font(.system(size: 12))
                                        .lineLimit(1)
                                    if let path = rule.paths.first {
                                        Text(path)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                        }
                    } label: {
                        let activeCount = group.rules.filter { !preferences.disabledRuleIDs.contains($0.id) }.count
                        HStack {
                            Text(group.tool)
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text("\(activeCount) / \(group.rules.count) 件")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }

                if let warning = viewModel.userRulesWarning {
                    Text(warning)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button("ユーザールールのフォルダを開く") {
                    let folder = AppSupportStorage.prepareDirectoryForUserAccess()
                    NSWorkspace.shared.open(folder)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Helpers

    private struct FolderRow: Identifiable {
        let path: String
        let projectCount: Int
        var id: String { path }
    }

    private struct ToolRuleGroup {
        let tool: String
        let rules: [CleanupRule]
    }

    private func groupRulesByTool(_ input: [CleanupRule]) -> [ToolRuleGroup] {
        var order: [String] = []
        var byTool: [String: [CleanupRule]] = [:]
        for rule in input {
            if byTool[rule.tool] == nil {
                order.append(rule.tool)
            }
            byTool[rule.tool, default: []].append(rule)
        }
        return order.map { ToolRuleGroup(tool: $0, rules: byTool[$0] ?? []) }
    }

    /// Suggestions first, then folders the user picked by hand.
    private var folderRows: [FolderRow] {
        var rows = suggestions.map { FolderRow(path: $0.path, projectCount: $0.projectCount) }
        for path in preferences.projectRoots where !rows.contains(where: { $0.path == path }) {
            rows.append(FolderRow(path: path, projectCount: 0))
        }
        return rows
    }

    private func binding(for tool: String, in set: Binding<Set<String>>, expandOnSearch: Bool = false) -> Binding<Bool> {
        Binding(
            get: {
                set.wrappedValue.contains(tool)
                    || (expandOnSearch && !ruleSearchText.trimmingCharacters(in: .whitespaces).isEmpty)
            },
            set: { isExpanded in
                if isExpanded {
                    set.wrappedValue.insert(tool)
                } else {
                    set.wrappedValue.remove(tool)
                }
            }
        )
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
