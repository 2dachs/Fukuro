import SwiftUI

struct CleanupConfirmSheetView: View {
    let items: [CleanupPlanItem]
    let onConfirm: ([CleanupPlanItem]) -> Void
    let onCancel: () -> Void

    @State private var selectedIDs: Set<String>
    @State private var ageFilter: AgeFilterBucket

    private var hasAgeFilterableItems: Bool {
        items.contains { $0.candidate.supportsAgeFilter }
    }

    private var hasBatchTrashItems: Bool {
        items.contains { $0.candidate.usesBatchTrash && $0.candidate.urls.count > 1 }
    }

    private var hasSelectedTrashItems: Bool {
        selectedRunnableItems.contains { $0.method == .trash }
    }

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
        _ageFilter = State(initialValue: .days90)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI・開発ツールのキャッシュを整理")
                    .font(.headline)
                Text("公式コマンドがあるものはコマンドで、それ以外はゴミ箱へ移動します。初期状態では「安全」な項目だけが選択されています。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("安全のみ選択") {
                    selectedIDs = Set(items.filter(\.isSelectedByDefault).map(\.id))
                }
                Button("すべて解除") { selectedIDs = [] }
                Spacer()
                if hasAgeFilterableItems {
                    Picker("対象期間", selection: $ageFilter) {
                        ForEach(AgeFilterBucket.allCases) { bucket in
                            Text(bucket.label).tag(bucket)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 170)
                }
            }
            .controlSize(.small)

            List {
                ForEach(items) { item in
                    let bytes = effectiveBytes(for: item)
                    Toggle(isOn: binding(for: item)) {
                        row(for: item, effectiveBytes: bytes)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(item.method == nil || (item.candidate.supportsAgeFilter && bytes == 0))
                }
            }
            .listStyle(.bordered)

            VStack(alignment: .leading, spacing: 3) {
                Text(footerText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if hasSelectedTrashItems {
                    Text("※ ゴミ箱へ移動した項目は、ゴミ箱を空にするまで空き容量は増えません。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                if hasBatchTrashItems {
                    Text("複数ファイルの項目は 1 つのフォルダにまとめてゴミ箱へ移動します（Finder の「戻す」は使えません。同梱の manifest.json で元の場所を確認できます）。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("キャンセル", action: onCancel)
                    // Esc and Enter both cancel: running the cleanup always needs an explicit click.
                    .keyboardShortcut(.cancelAction)
                    .keyboardShortcut(.defaultAction)
                Button(confirmButtonTitle) {
                    let chosen: [CleanupPlanItem] = items.compactMap { item in
                        guard selectedIDs.contains(item.id) else { return nil }
                        var updated = item
                        if item.candidate.supportsAgeFilter {
                            updated.ageFilter = ageFilter
                            guard updated.effectiveBytes() > 0 else { return nil }
                        }
                        return updated
                    }
                    onConfirm(chosen)
                }
                .disabled(selectedRunnableItems.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 560, height: 480)
    }

    private var confirmButtonTitle: String {
        let selected = selectedRunnableItems
        guard !selected.isEmpty else { return "整理する" }
        let total = selected.reduce(Int64(0)) { $0 + effectiveBytes(for: $1) }
        return "\(selected.count) 件・\(ByteFormat.string(from: total)) を整理"
    }

    private func effectiveBytes(for item: CleanupPlanItem) -> Int64 {
        item.candidate.supportsAgeFilter
            ? item.candidate.filteredBytes(for: ageFilter)
            : item.candidate.reclaimableBytes
    }

    private var selectedRunnableItems: [CleanupPlanItem] {
        items.filter { item in
            guard selectedIDs.contains(item.id), item.method != nil else { return false }
            return !item.candidate.supportsAgeFilter || effectiveBytes(for: item) > 0
        }
    }

    private func row(for item: CleanupPlanItem, effectiveBytes bytes: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                TierBadge(tier: item.candidate.tier)
                Text("\(item.candidate.toolName) · \(item.candidate.title)")
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if item.candidate.supportsAgeFilter, bytes == 0 {
                    Text("対象なし")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                } else {
                    Text(ByteFormat.string(from: bytes))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            HStack(spacing: 4) {
                Text(item.methodLabel)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                if item.fallback != nil {
                    Text("（失敗時はゴミ箱へ）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                if item.candidate.supportsAgeFilter, ageFilter != .all {
                    let count = item.candidate.filteredUnits(for: ageFilter).count
                    Text("（\(ageFilter.label): \(count) 件）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            if let warning = item.warning {
                Text(warning)
                    .font(.system(size: 11))
                    .foregroundStyle(item.unavailableReason != nil || item.isHostRunning ? .orange : .secondary)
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
        let selected = selectedRunnableItems
        let immediate = selected.filter { if case .command = $0.method { return true } else { return false } }
        let trashed = selected.filter { $0.method == .trash }
        func total(_ list: [CleanupPlanItem]) -> String {
            ByteFormat.string(from: list.reduce(Int64(0)) { $0 + effectiveBytes(for: $1) })
        }
        return "選択中 \(selected.count) 件 · コマンドで整理 \(total(immediate)) · ゴミ箱へ \(total(trashed))"
    }
}
