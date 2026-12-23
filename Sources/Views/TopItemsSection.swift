import SwiftUI

struct TopItemsSection: View {
    let title: String
    let items: [FileItem]
    let isDeletable: (URL) -> Bool
    let isInteractionLocked: Bool
    let deletingItemID: String?
    let onRequestDelete: (FileItem) -> Void
    let onRevealInFinder: (FileItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if items.isEmpty {
                Text("項目なし")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 4)
            } else {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        TopItemRow(
                            item: item,
                            showsDeleteButton: isDeletable(item.url),
                            isInteractionLocked: isInteractionLocked,
                            isDeletingThisItem: deletingItemID == item.id,
                            onRequestDelete: { onRequestDelete(item) },
                            onRevealInFinder: { onRevealInFinder(item) }
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TopItemRow: View {
    let item: FileItem
    let showsDeleteButton: Bool
    let isInteractionLocked: Bool
    let isDeletingThisItem: Bool
    let onRequestDelete: () -> Void
    let onRevealInFinder: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Button(action: onRevealInFinder) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(shortPath)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(item.url.path)（クリックで Finder 表示）")
            .accessibilityLabel("\(item.name)を Finder で表示")

            Text(ByteFormat.string(from: item.byteCount))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .layoutPriority(1)

            if showsDeleteButton {
                Button("ゴミ箱へ", action: onRequestDelete)
                    .buttonStyle(FukuroButtonStyle(role: .destructive))
                    .disabled(isInteractionLocked)
                    .accessibilityLabel("\(item.name)をゴミ箱へ")
            } else {
                Text("保護")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(width: 58, alignment: .trailing)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
        .opacity(isDeletingThisItem ? 0.55 : 1)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? Color.secondary.opacity(0.08) : Color.clear)
        )
        .onHover { isHovered = $0 }
    }

    private var shortPath: String {
        item.url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
    }
}
