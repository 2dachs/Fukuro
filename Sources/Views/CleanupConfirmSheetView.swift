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

    private var hasSelectedCommandItems: Bool {
        selectedRunnableItems.contains { $0.method != .trash }
    }

    init(
        items: [CleanupPlanItem],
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
        _selectedIDs = State(initialValue: Self.initialSelection(items))
        _ageFilter = State(initialValue: CleanupPlanItem.initialAgeFilter)
    }

    /// However the sheet was opened, only 安全 items start checked.
    nonisolated static func initialSelection(_ items: [CleanupPlanItem]) -> Set<String> {
        Set(items.filter(\.isSelectedByDefault).map(\.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI・開発ツールのキャッシュを整理")
                    .font(.headline)
                Text("各項目に表示した方法（ゴミ箱へ移動、または公式コマンド）で整理します。初期状態で選択されるのは「安全」な項目（実行中のツールを除く）だけです。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("安全のみ選択") {
                    selectedIDs = Self.initialSelection(items)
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
                if hasSelectedCommandItems {
                    Text("コマンドで整理する項目はゴミ箱に入らず、元に戻せません。")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                if selectedRunnableItems.isEmpty {
                    Text("整理する項目にチェックを入れてください。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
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
        // Partial cleanups free an unknown share of their size, so they are not added up.
        let known = selected.filter { !$0.candidate.isPartialReclaim }
        guard !known.isEmpty else { return "\(selected.count) 件を整理" }
        let total = known.reduce(Int64(0)) { $0 + effectiveBytes(for: $1) }
        return "\(selected.count) 件・\(ByteFormat.string(from: total))\(known.count < selected.count ? " 以上" : "") を整理"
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
                    Text((item.candidate.isPartialReclaim ? "全体 " : "") + ByteFormat.string(from: bytes))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            HStack(spacing: 4) {
                Text(item.methodLabel)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                if item.method != nil, item.method != .trash {
                    Text("（戻せません）")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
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
            if let consequence = item.candidate.consequence {
                Text(consequence)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The tier warning is replaced by the more specific text above.
            if let warning = item.warning,
               item.candidate.consequence == nil || item.isHostRunning || item.unavailableReason != nil {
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
        let partial = selected.filter(\.candidate.isPartialReclaim)
        let known = selected.filter { !$0.candidate.isPartialReclaim }
        let immediate = known.filter { if case .command = $0.method { return true } else { return false } }
        let trashed = known.filter { $0.method == .trash }
        func total(_ list: [CleanupPlanItem]) -> String {
            ByteFormat.string(from: list.reduce(Int64(0)) { $0 + effectiveBytes(for: $1) })
        }
        let text = "選択中 \(selected.count) 件 · コマンドで整理 \(total(immediate)) · ゴミ箱へ \(total(trashed))"
        return partial.isEmpty ? text : text + " · 一部のみ削除 \(partial.count) 件（量は不明）"
    }
}
