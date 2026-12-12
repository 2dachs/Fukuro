import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: PopoverViewModel
    @ObservedObject var preferences: SukimaPreferences

    @State private var suggestions: [ProjectRootSuggestion] = []
    @State private var isLoadingSuggestions = true
    @State private var rules: [CleanupRule] = []

    var body: some View {
        Form {
            generalSection
            trashSection
            projectFoldersSection
            rulesSection
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 600)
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
                ForEach(SukimaPreferences.staleDayOptions, id: \.self) { Text("\($0) 日").tag($0) }
            }
        }
    }

    private var trashSection: some View {
        Section("ゴミ箱") {
            Toggle("Sukima がゴミ箱に入れた項目の完全削除を許可", isOn: $preferences.allowPurgingSukimaTrash)
            Text("オンにすると、Sukima がゴミ箱へ移動した項目だけを完全に削除できます。あなた自身がゴミ箱に入れたファイルには触れません。")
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
