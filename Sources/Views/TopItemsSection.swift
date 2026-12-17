import SwiftUI

struct TopItemsSection: View {
    let title: String
    let items: [FileItem]
    let isDeletable: (URL) -> Bool
    let isInteractionLocked: Bool
    let deletingItemID: String?
    let onRequestDelete: (FileItem) -> Void
    let onRevealInFinder: (FileItem) -> Void
    var onGuideHover: ((String, Bool) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if items.isEmpty {
                Text("項目なし")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(items) { item in
                    TopItemRow(
                        item: item,
                        showsDeleteButton: isDeletable(item.url),
                        isInteractionLocked: isInteractionLocked,
                        isDeletingThisItem: deletingItemID == item.id,
                        onRequestDelete: { onRequestDelete(item) },
                        onRevealInFinder: { onRevealInFinder(item) },
                        onGuideHover: onGuideHover
                    )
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
    var onGuideHover: ((String, Bool) -> Void)?

    @State private var isHovered = false

    private var owlGuide: String {
        showsDeleteButton
            ? "クリックで Finder に表示するよ。右の「ゴミ箱へ」でゴミ箱へ移せるよ"
            : "システムや保護対象のフォルダだから Fukuro からは消せないよ。クリックで Finder に開けるよ"
    }

    var body: some View {
        HoverTrackingContainer(isHovered: Binding(
            get: { isHovered },
            set: { newValue in
                isHovered = newValue
                onGuideHover?(owlGuide, newValue)
            }
        )) {
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.caption)
                        .lineLimit(1)
                    Text(item.url.path)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onRevealInFinder)
                .help("\(item.url.path)（クリックで Finder 表示）")

                Spacer(minLength: 4)

                Text(ByteFormat.string(from: item.byteCount))
                    .font(.caption2)
                    .foregroundStyle(isHovered ? .primary : .secondary)
                    .monospacedDigit()

                if showsDeleteButton, isHovered || isDeletingThisItem {
                    AppKitActionButton(
                        title: "ゴミ箱へ",
                        isEnabled: !isInteractionLocked,
                        isDestructive: isHovered,
                        accessibilityLabel: "\(item.name)をゴミ箱へ",
                        action: onRequestDelete
                    )
                    .frame(width: 64, height: 24)
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .opacity(isDeletingThisItem ? 0.55 : 1)
            .background(rowBackground)
            .overlay(rowBorder)
        }
    }

    private var rowBackground: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isHovered ? Color.accentColor.opacity(0.12) : Color.clear)
    }

    private var rowBorder: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .stroke(isHovered ? Color.accentColor.opacity(0.3) : Color.clear, lineWidth: 1)
    }
}
