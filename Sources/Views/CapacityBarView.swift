import SwiftUI

struct CapacityBarView: View {
    let volumeInfo: VolumeInfo?
    var aiCacheBytes: Int64 = 0
    /// Items Fukuro moved to the Trash that still occupy disk space.
    var trashBytes: Int64 = 0

    var body: some View {
        if let volumeInfo {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("空き \(ByteFormat.string(from: volumeInfo.availableCapacity))")
                        .font(.system(size: 16, weight: .semibold))
                        .monospacedDigit()
                    Text("/ \(ByteFormat.string(from: volumeInfo.totalCapacity))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer(minLength: 4)
                    if aiCacheBytes > 0 {
                        Text("AI・開発 \(ByteFormat.string(from: aiCacheBytes))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if trashBytes > 0 {
                        Text("ゴミ箱 \(ByteFormat.string(from: trashBytes))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                GeometryReader { geometry in
                    let widths = segmentWidths(for: volumeInfo, totalWidth: geometry.size.width)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.secondary.opacity(0.18))

                        HStack(spacing: 0) {
                            Rectangle().fill(Color.secondary.opacity(0.45)).frame(width: widths.normal)
                            Rectangle().fill(Color.accentColor).frame(width: widths.ai)
                            Rectangle().fill(Color.purple.opacity(0.8)).frame(width: widths.trash)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                }
                .frame(height: 6)
            }
        } else {
            Text("容量情報を取得できませんでした")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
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
