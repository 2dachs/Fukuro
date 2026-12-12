import SwiftUI

struct CleanupConfirmSheetView: View {
    let items: [CleanupPlanItem]
    let onConfirm: ([CleanupPlanItem]) -> Void
    let onCancel: () -> Void

    @State private var selectedIDs: Set<String>

    init(
        items: [CleanupPlanItem],
        preselectAll: Bool = false,
        onConfirm: @escaping ([CleanupPlanItem]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        let sorted = items.sorted {
            if $0.candidate.tier != $1.candidate.tier { return $0.candidate.tier < $1.candidate.tier }
            return $0.candidate.reclaimableBytes > $1.candidate.reclaimableBytes
        }
        self.items = sorted
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        // A single item comes from an explicit click on 「整理」; a suggestion card is an explicit
        // choice of its whole group. Otherwise only 安全 items start checked.
        let runnable = items.filter { $0.method != nil }
        let initial: Set<String>
        if items.count == 1 {
            initial = Set(runnable.map(\.id))
        } else if preselectAll {
            initial = Set(runnable.filter { !$0.isHostRunning }.map(\.id))
        } else {
            initial = Set(items.filter(\.isSelectedByDefault).map(\.id))
        }
        _selectedIDs = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI・開発ツールのキャッシュを整理")
                    .font(.headline)
                Text("公式コマンドで整理できるものはコマンドで、それ以外はゴミ箱へ移動します。初期状態では「安全」な項目だけが選択されています。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("安全のみ選択") {
                    selectedIDs = Set(items.filter(\.isSelectedByDefault).map(\.id))
                }
                Button("すべて解除") { selectedIDs = [] }
                Spacer()
            }
            .controlSize(.small)

            List {
                ForEach(items) { item in
                    Toggle(isOn: binding(for: item)) {
                        row(for: item)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(item.method == nil)
                }
            }
            .listStyle(.bordered)

            Text(footerText)
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("整理する") {
                    onConfirm(items.filter { selectedIDs.contains($0.id) })
                }
                .disabled(selectedIDs.isEmpty)
                Button("キャンセル", action: onCancel)
                    // Esc and Enter both cancel: running the cleanup always needs an explicit click.
                    .keyboardShortcut(.cancelAction)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 540, height: 460)
    }

    private func row(for item: CleanupPlanItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                TierBadge(tier: item.candidate.tier)
                Text("\(item.candidate.toolName) · \(item.candidate.title)")
                    .font(.caption)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(ByteFormat.string(from: item.candidate.reclaimableBytes))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(spacing: 4) {
                Text(item.methodLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                if item.fallback != nil {
                    Text("（失敗時はゴミ箱へ）")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            if let warning = item.warning {
                Text(warning)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
    }

    private func binding(for item: CleanupPlanItem) -> Binding<Bool> {
        Binding(
            get: { selectedIDs.contains(item.id) },
            set: { isOn in
                if isOn { selectedIDs.insert(item.id) } else { selectedIDs.remove(item.id) }
            }
        )
    }

    private var footerText: String {
        let selected = items.filter { selectedIDs.contains($0.id) }
        let immediate = selected.filter { if case .command = $0.method { return true } else { return false } }
        let trashed = selected.filter { $0.method == .trash }
        func total(_ list: [CleanupPlanItem]) -> String {
            ByteFormat.string(from: list.reduce(Int64(0)) { $0 + $1.candidate.reclaimableBytes })
        }
        return "選択中 \(selected.count) 件 · コマンドで整理 \(total(immediate)) · ゴミ箱へ \(total(trashed))"
    }
}
