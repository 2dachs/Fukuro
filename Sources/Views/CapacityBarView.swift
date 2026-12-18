import SwiftUI

struct CapacityBarView: View {
    let volumeInfo: VolumeInfo?
    var aiCacheBytes: Int64 = 0
    /// Items Fukuro moved to the Trash that still occupy disk space.
    var trashBytes: Int64 = 0

    var body: some View {
        if let volumeInfo {
            VStack(alignment: .leading, spacing: 4) {
                GeometryReader { geometry in
                    let widths = segmentWidths(for: volumeInfo, totalWidth: geometry.size.width)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.secondary.opacity(0.2))

                        HStack(spacing: 0) {
                            Rectangle().fill(Color.accentColor).frame(width: widths.normal)
                            Rectangle().fill(Color.purple).frame(width: widths.ai)
                            Rectangle().fill(Color.orange).frame(width: widths.trash)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                }
                .frame(height: 6)

                Text(caption(for: volumeInfo))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            Text("容量情報を取得できませんでした")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func caption(for info: VolumeInfo) -> String {
        var text = "使用 \(ByteFormat.string(from: info.usedCapacity))"
        if aiCacheBytes > 0 {
            text += "（AI・開発 \(ByteFormat.string(from: aiCacheBytes))）"
        }
        text += "  ·  空き \(ByteFormat.string(from: info.availableCapacity))"
        if trashBytes > 0 {
            text += "  ·  ゴミ箱 \(ByteFormat.string(from: trashBytes))"
        }
        text += "  ·  合計 \(ByteFormat.string(from: info.totalCapacity))"
        return text
    }

    private func segmentWidths(for info: VolumeInfo, totalWidth: CGFloat) -> (normal: CGFloat, ai: CGFloat, trash: CGFloat) {
        guard info.totalCapacity > 0 else { return (0, 0, 0) }
        func width(_ bytes: Int64) -> CGFloat {
            max(0, min(totalWidth, totalWidth * CGFloat(bytes) / CGFloat(info.totalCapacity)))
        }
        let used = info.usedCapacity
        let trash = min(trashBytes, used)
        let ai = min(aiCacheBytes, used - trash)
        let normal = used - trash - ai
        return (width(normal), width(ai), width(trash))
    }
}
