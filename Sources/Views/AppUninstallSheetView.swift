import SwiftUI

struct AppUninstallSheetView: View {
    let appItem: FileItem
    let onConfirm: ([URL]) -> Void
    let onCancel: () -> Void

    @State private var rows: [SelectableRelatedFile] = []
    @State private var isLoading = true

    private let finder = AppRelatedFilesFinder()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("「\(appItem.name)」をゴミ箱に移動")
                    .font(.headline)
                Text("関連ファイルもまとめて移動できます。不要な項目のチェックを外してください。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("関連ファイルを検索中…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                List {
                    ForEach($rows) { $row in
                        Toggle(isOn: $row.isSelected) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(row.candidate.url.lastPathComponent)
                                        .font(.system(size: 12))
                                        .lineLimit(1)
                                    if row.candidate.isAppBundle {
                                        Badge(text: "本体", color: .secondary)
                                    } else if !row.candidate.isHighConfidence {
                                        Badge(text: "名前一致", color: .orange)
                                    }
                                    Spacer(minLength: 4)
                                    Text(ByteFormat.string(from: row.candidate.byteCount))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                Text("\(row.candidate.category) · \(row.candidate.url.path)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let warning = row.candidate.selectionWarning {
                                    Text(warning)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.orange)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .disabled(row.candidate.isAppBundle)
                        .toggleStyle(.checkbox)
                    }
                }
                .listStyle(.bordered)

                VStack(alignment: .leading, spacing: 2) {
                    Text("選択中 \(selectedCount) 件 · \(ByteFormat.string(from: selectedBytes))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text("※ ゴミ箱を空にするまで空き容量は増えません。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Spacer()
                Button("キャンセル", action: onCancel)
                    // Esc cancels; Enter also cancels (safe default — delete requires a click).
                    .keyboardShortcut(.cancelAction)
                    .keyboardShortcut(.defaultAction)
                Button("ゴミ箱に移動（\(ByteFormat.string(from: selectedBytes))）") {
                    onConfirm(rows.filter(\.isSelected).map(\.candidate.url))
                }
                .disabled(isLoading || !rows.contains(where: \.isSelected))
            }
        }
        .padding(16)
        .frame(width: 520, height: 420)
        .task {
            let candidates = await finder.findRelatedFiles(for: appItem.url)
            rows = candidates.map {
                SelectableRelatedFile(
                    candidate: $0,
                    isSelected: $0.isSelectedByDefault
                )
            }
            isLoading = false
        }
    }

    private var selectedCount: Int {
        rows.filter(\.isSelected).count
    }

    private var selectedBytes: Int64 {
        rows.filter(\.isSelected).reduce(Int64(0)) { $0 + $1.candidate.byteCount }
    }
}

private struct SelectableRelatedFile: Identifiable {
    let candidate: RelatedFileCandidate
    var isSelected: Bool

    var id: String { candidate.id }
}
