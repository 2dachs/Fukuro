import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: PopoverViewModel
    @ObservedObject var preferences: SukimaPreferences

    var body: some View {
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
                        Text("システム設定での承認が必要です").font(.caption).foregroundStyle(.secondary)
                        Button("設定を開く", action: viewModel.openLoginItemsSettings).controlSize(.small)
                    }
                }

                if let error = viewModel.launchAtLoginError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }

            Section("ゴミ箱") {
                Toggle("Sukima がゴミ箱に入れた項目の完全削除を許可", isOn: $preferences.allowPurgingSukimaTrash)
                Text("オンにすると、Sukima がゴミ箱へ移動した項目だけを完全に削除できます。あなた自身がゴミ箱に入れたファイルには触れません。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 280)
        .onAppear { viewModel.refreshLaunchAtLoginStatus() }
    }
}
