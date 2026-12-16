import SwiftUI

struct AICacheListView: View {
    @ObservedObject var viewModel: PopoverViewModel
    let width: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            alertsSection
            suggestionsSection
            summaryBar
            filterBar

            if viewModel.isScanningAI, viewModel.candidates.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("AI・開発ツールのキャッシュを検索中…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if viewModel.filteredCandidates.isEmpty {
                Text("該当する項目はありません")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(viewModel.filteredCandidates) { candidate in
                    AICacheRow(
                        candidate: candidate,
                        isHostRunning: viewModel.isHostRunning(candidate),
                        staleDays: viewModel.preferences.staleDays,
                        isLocked: viewModel.isAIInteractionLocked,
                        onClean: { viewModel.requestCleanup([candidate]) },
                        onReveal: { NSWorkspace.shared.activateFileViewerSelecting([candidate.url]) }
                    )
                }
            }

            unknownCachesSection
            duplicateModelsSection
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    private var alertsSection: some View {
        if !viewModel.activeAlerts.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(viewModel.activeAlerts) { alert in
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Text(alert.message)
                            .font(.caption2)
                            .lineLimit(2)
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.orange.opacity(0.12)))
        }
    }

    @ViewBuilder
    private var suggestionsSection: some View {
        let suggestions = viewModel.suggestions
        if !suggestions.isEmpty, !viewModel.isScanningAI {
            VStack(alignment: .leading, spacing: 4) {
                Text("おすすめ: \(suggestions.count) 回の操作で \(ByteFormat.string(from: viewModel.suggestionsTotalBytes)) 空けられます")
                    .font(.caption.weight(.semibold))

                ForEach(suggestions) { suggestion in
                    SuggestionCard(
                        suggestion: suggestion,
                        isLocked: viewModel.isAIInteractionLocked,
                        onSelect: { viewModel.requestCleanup(suggestion.candidates, preselectAll: true) }
                    )
                }
            }
            .padding(.bottom, 4)

            Divider()
        }
    }

    private var summaryBar: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                if let growth = viewModel.growthSummary {
                    Text("合計 \(ByteFormat.string(from: viewModel.aiTotalBytes))（\(growth.diffLabel)）")
                        .font(.caption)
                } else {
                    Text("合計 \(ByteFormat.string(from: viewModel.aiTotalBytes))（\(viewModel.candidates.count) 件）")
                        .font(.caption)
                }
                Text("安全に整理できる量 \(ByteFormat.string(from: viewModel.safeReclaimableBytes))（\(viewModel.safeCandidates.count) 件）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            AppKitActionButton(
                title: "安全なキャッシュを整理…",
                isEnabled: !viewModel.isAIInteractionLocked && !viewModel.candidates.isEmpty,
                isDestructive: false,
                action: { viewModel.requestCleanup(viewModel.candidates) }
            )
            .frame(width: 168, height: 24)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Picker("", selection: $viewModel.aiCategoryFilter) {
                Text("すべて").tag(RuleCategory?.none)
                ForEach(RuleCategory.allCases) { category in
                    Text(category.label).tag(RuleCategory?.some(category))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 110)

            Picker("", selection: $viewModel.aiSortOrder) {
                ForEach(AISortOrder.allCases) { order in
                    Text(order.label).tag(order)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 130)

            Spacer()
        }
    }

    @ViewBuilder
    private var unknownCachesSection: some View {
        if !viewModel.unknownCaches.isEmpty {
            Divider().padding(.top, 4)
            VStack(alignment: .leading, spacing: 4) {
                Text("未分類の大きいキャッシュ（\(viewModel.unknownCaches.count) 件）")
                    .font(.caption.weight(.semibold))
                ForEach(viewModel.unknownCaches.prefix(5)) { item in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                                .font(.caption)
                                .lineLimit(1)
                                .contentShape(Rectangle())
                                .onTapGesture { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                                .help("Finderで表示")
                            Text(item.parentLabel)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text(ByteFormat.string(from: item.bytes))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        AppKitActionButton(
                            title: "ルールに追加",
                            isEnabled: !viewModel.isAIInteractionLocked,
                            isDestructive: false,
                            action: { viewModel.approveUnknownCache(item) }
                        )
                        .frame(width: 84, height: 22)
                        AppKitActionButton(
                            title: "非表示",
                            isEnabled: true,
                            isDestructive: false,
                            action: { viewModel.ignoreUnknownCache(item) }
                        )
                        .frame(width: 48, height: 22)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    @ViewBuilder
    private var duplicateModelsSection: some View {
        if !viewModel.duplicateModelGroups.isEmpty {
            Divider().padding(.top, 4)
            VStack(alignment: .leading, spacing: 4) {
                let totalWasted = viewModel.duplicateModelGroups.reduce(Int64(0)) { $0 + $1.wastedBytes }
                Text("重複しているモデル（\(viewModel.duplicateModelGroups.count) 組 · 重複分 \(ByteFormat.string(from: totalWasted))）")
                    .font(.caption.weight(.semibold))
                Text("残すファイルを確認し、不要な方を Finder で整理できます")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                ForEach(viewModel.duplicateModelGroups.prefix(4)) { group in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(ByteFormat.string(from: group.fileSize)) × \(group.files.count) 件")
                            .font(.caption2.weight(.medium))
                        ForEach(group.files) { file in
                            HStack(spacing: 4) {
                                Text("· \(file.toolName): \(file.displayName)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                AppKitActionButton(
                                    title: "Finder",
                                    isEnabled: true,
                                    isDestructive: false,
                                    action: { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                                )
                                .frame(width: 50, height: 20)
                            }
                        }
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.08)))
                }
            }
        }
    }
}

private struct AICacheRow: View {
    let candidate: CleanupCandidate
    let isHostRunning: Bool
    let staleDays: Int
    let isLocked: Bool
    let onClean: () -> Void
    let onReveal: () -> Void

    @State private var isHovered = false

    var body: some View {
        HoverTrackingContainer(isHovered: $isHovered) {
            HStack(alignment: .center, spacing: 6) {
                TierBadge(tier: candidate.tier)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text("\(candidate.toolName) · \(candidate.title)")
                            .font(.caption)
                            .lineLimit(1)
                            .contentShape(Rectangle())
                            .onTapGesture(perform: onReveal)
                            .help("Finderで表示")
                        if let days = candidate.daysSinceLastUsed(), candidate.isStale(thresholdDays: staleDays) {
                            Badge(text: "\(days)日更新なし", color: .secondary)
                        }
                        if isHostRunning {
                            Badge(text: "実行中", color: .orange)
                        }
                    }
                    Text(secondLine)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Text(ByteFormat.string(from: candidate.reclaimableBytes))
                    .font(.caption2)
                    .foregroundStyle(isHovered ? .primary : .secondary)
                    .monospacedDigit()

                if candidate.methods.isEmpty {
                    AppKitActionButton(
                        title: "Finder",
                        isEnabled: true,
                        isDestructive: false,
                        accessibilityLabel: "\(candidate.toolName) \(candidate.title)を Finder で表示",
                        action: onReveal
                    )
                    .frame(width: 58, height: 24)
                } else {
                    AppKitActionButton(
                        title: "整理",
                        isEnabled: !isLocked,
                        isDestructive: isHovered,
                        accessibilityLabel: "\(candidate.toolName) \(candidate.title)を整理",
                        action: onClean
                    )
                    .frame(width: 52, height: 24)
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? Color.accentColor.opacity(0.12) : Color.clear)
            )
        }
    }

    private var secondLine: String {
        let path = candidate.url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
        return candidate.detail.isEmpty ? path : "\(candidate.detail) · \(path)"
    }
}

struct TierBadge: View {
    let tier: SafetyTier

    var body: some View {
        Badge(text: tier.label, color: color)
            .frame(width: 52)
    }

    private var color: Color {
        switch tier {
        case .safe: return .green
        case .redownloadable: return .yellow
        case .caution: return .orange
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(color == .secondary ? Color.secondary : color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.15)))
            .lineLimit(1)
            .fixedSize()
    }
}

private struct SuggestionCard: View {
    let suggestion: Suggestion
    let isLocked: Bool
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(suggestion.title)
                    .font(.caption)
                    .lineLimit(1)
                Text(suggestion.detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(ByteFormat.string(from: suggestion.totalBytes))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
            AppKitActionButton(
                title: "確認…",
                isEnabled: !isLocked,
                isDestructive: false,
                accessibilityLabel: "\(suggestion.title)を確認",
                action: onSelect
            )
            .frame(width: 60, height: 24)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.1)))
    }
}
