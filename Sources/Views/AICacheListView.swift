import AppKit
import SwiftUI

struct AICacheListView: View {
    @ObservedObject var viewModel: PopoverViewModel

    @State private var showAllSuggestions = false
    @State private var expandedGroupIDs: Set<String> = []
    @State private var expandedGuidanceIDs: Set<String> = []

    /// Primary button already targets safe caches exclusively, so avoid duplicating that card here.
    private var displayedSuggestions: [Suggestion] {
        viewModel.suggestions.filter { $0.id != "safe-caches" }
    }

    private var groupedRows: [CandidateGroup] {
        var order: [String] = []
        var buckets: [String: [CleanupCandidate]] = [:]

        for candidate in viewModel.filteredCandidates {
            let key = candidate.isGuidanceOnly ? "single|\(candidate.id)" : "rule|\(candidate.ruleID)"
            if buckets[key] == nil {
                order.append(key)
            }
            buckets[key, default: []].append(candidate)
        }

        return order.compactMap { key in
            guard let items = buckets[key], let first = items.first else { return nil }
            let total = items.reduce(Int64(0)) { $0 + $1.reclaimableBytes }
            return CandidateGroup(id: key, toolName: first.toolName, items: items, totalBytes: total)
        }
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            safeSummarySection

            if !displayedSuggestions.isEmpty {
                suggestionsSection
            }

            listHeader

            if viewModel.isScanningAI, viewModel.candidates.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("AI・開発ツールのキャッシュを検索中…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if groupedRows.isEmpty {
                Text("該当する項目はありません")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(groupedRows) { group in
                        if group.items.count == 1, let candidate = group.items.first {
                            if candidate.isGuidanceOnly {
                                GuidanceOnlyRow(
                                    candidate: candidate,
                                    isExpanded: binding(for: candidate.id, in: $expandedGuidanceIDs),
                                    onReveal: { NSWorkspace.shared.activateFileViewerSelecting([candidate.url]) }
                                )
                            } else {
                                AICacheSingleRow(
                                    candidate: candidate,
                                    isHostRunning: viewModel.isHostRunning(candidate),
                                    staleDays: viewModel.preferences.staleDays,
                                    isLocked: viewModel.isAIInteractionLocked,
                                    onClean: { viewModel.requestCleanup([candidate]) },
                                    onReveal: { NSWorkspace.shared.activateFileViewerSelecting([candidate.url]) }
                                )
                            }
                        } else {
                            AICacheGroupRow(
                                group: group,
                                isExpanded: binding(for: group.id, in: $expandedGroupIDs),
                                isHostRunning: viewModel.isHostRunning,
                                staleDays: viewModel.preferences.staleDays,
                                isLocked: viewModel.isAIInteractionLocked,
                                onCleanGroup: { viewModel.requestCleanup(group.items) },
                                onCleanItem: { viewModel.requestCleanup([$0]) },
                                onRevealItem: { NSWorkspace.shared.activateFileViewerSelecting([$0.url]) }
                            )
                        }
                        Divider().opacity(0.45)
                    }
                }
            }

            if !viewModel.unknownCaches.isEmpty {
                unknownCachesSection
            }
            if !viewModel.duplicateModelGroups.isEmpty {
                duplicateModelsSection
            }
        }
        .padding(.bottom, 6)
    }

    private var safeSummarySection: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("安全に整理できる \(ByteFormat.string(from: viewModel.safeReclaimableBytes))")
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                    if viewModel.isScanningAI, !viewModel.candidates.isEmpty {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("更新中")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text("\(viewModel.safeCandidates.count) 件 · 自動で作り直されるキャッシュだけ")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if let growth = viewModel.growthSummary {
                        Text("· \(growth.diffLabel)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                if viewModel.runningSafeCount > 0 {
                    Text("実行中のツールの \(viewModel.runningSafeCount) 件・\(ByteFormat.string(from: viewModel.runningSafeBytes)) は除いています")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 8)
            Button("安全な \(viewModel.safeCandidates.count) 件を整理…") {
                viewModel.requestCleanup(viewModel.safeCandidates)
            }
            .buttonStyle(FukuroButtonStyle(role: .primary))
            .disabled(viewModel.isAIInteractionLocked || viewModel.safeCandidates.isEmpty)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
    }

    private var suggestionsSection: some View {
        let visible = showAllSuggestions ? displayedSuggestions : Array(displayedSuggestions.prefix(2))
        let remaining = max(0, displayedSuggestions.count - 2)

        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("おすすめ")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if remaining > 0 {
                    Button(showAllSuggestions ? "折りたたむ" : "ほか \(remaining) 件を表示") {
                        showAllSuggestions.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                }
            }

            ForEach(visible) { suggestion in
                SuggestionCard(
                    suggestion: suggestion,
                    isLocked: viewModel.isAIInteractionLocked,
                    onSelect: { viewModel.requestCleanup(suggestion.candidates) }
                )
            }
        }
    }

    private var listHeader: some View {
        HStack(spacing: 8) {
            Text("すべての項目")
                .font(.system(size: 12, weight: .semibold))
            Spacer()
            Picker("", selection: $viewModel.aiCategoryFilter) {
                Text("すべて").tag(RuleCategory?.none)
                ForEach(RuleCategory.allCases) { category in
                    Text(category.label).tag(RuleCategory?.some(category))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 108)

            Picker("", selection: $viewModel.aiSortOrder) {
                ForEach(AISortOrder.allCases) { order in
                    Text(order.label).tag(order)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 126)
        }
        .padding(.top, 2)
    }

    private var unknownCachesSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("未分類の大きいキャッシュ（\(viewModel.unknownCaches.count) 件）")
                .font(.system(size: 12, weight: .semibold))
                .padding(.top, 4)
            ForEach(viewModel.unknownCaches.prefix(5)) { item in
                HStack(spacing: 6) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                                .font(.system(size: 12))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(item.parentLabel)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(item.url.path)（クリックで Finder 表示）")

                    Text(ByteFormat.string(from: item.bytes))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Button("ルールに追加") {
                        viewModel.approveUnknownCache(item)
                    }
                    .buttonStyle(FukuroButtonStyle())
                    .disabled(viewModel.isAIInteractionLocked)
                    Button("非表示") {
                        viewModel.ignoreUnknownCache(item)
                    }
                    .buttonStyle(FukuroButtonStyle())
                }
                .padding(.vertical, 3)
            }
        }
    }

    private var duplicateModelsSection: some View {
        let totalWasted = viewModel.duplicateModelGroups.reduce(Int64(0)) { $0 + $1.wastedBytes }
        return VStack(alignment: .leading, spacing: 5) {
            Text("重複しているモデル（\(viewModel.duplicateModelGroups.count) 組 · 重複分 \(ByteFormat.string(from: totalWasted))）")
                .font(.system(size: 12, weight: .semibold))
                .padding(.top, 4)
            Text("残すファイルを確認し、不要な方を Finder で整理できます")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            ForEach(viewModel.duplicateModelGroups.prefix(4)) { group in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(ByteFormat.string(from: group.fileSize)) × \(group.files.count) 件")
                        .font(.system(size: 11, weight: .medium))
                    ForEach(group.files) { file in
                        HStack(spacing: 6) {
                            Text("\(file.toolName): \(file.displayName)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button("Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([file.url])
                            }
                            .buttonStyle(FukuroButtonStyle())
                        }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.08)))
            }
        }
    }

    private func binding(for id: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding(
            get: { set.wrappedValue.contains(id) },
            set: { isExpanded in
                if isExpanded {
                    set.wrappedValue.insert(id)
                } else {
                    set.wrappedValue.remove(id)
                }
            }
        )
    }
}

private struct CandidateGroup: Identifiable {
    let id: String
    let toolName: String
    let items: [CleanupCandidate]
    let totalBytes: Int64

    var primaryTier: SafetyTier {
        items.map(\.tier).max() ?? .safe
    }

    var headline: String {
        guard let first = items.first else { return toolName }
        let suffix = first.detail.isEmpty ? first.title : first.detail.components(separatedBy: "（").first ?? first.detail
        return "\(toolName) · \(suffix)"
    }
}

private struct GuidanceOnlyRow: View {
    let candidate: CleanupCandidate
    @Binding var isExpanded: Bool
    let onReveal: () -> Void

    @State private var copiedCommand: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.toolName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                            Text("環境全体が消えるため、Fukuro からは整理しません")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(candidate.toolName) の整理手順を\(isExpanded ? "閉じる" : "表示")")

                Badge(text: "案内のみ", color: .secondary)

                Text(ByteFormat.string(from: candidate.reclaimableBytes))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Button("Finder", action: onReveal)
                    .buttonStyle(FukuroButtonStyle())
                    .accessibilityLabel("\(candidate.toolName) \(candidate.title)を Finder で表示")
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(candidate.detail.isEmpty ? shortPath : candidate.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(candidate.guidanceCommands, id: \.self) { command in
                        HStack(spacing: 6) {
                            Text(command)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button(copiedCommand == command ? "コピー済み" : "コピー") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                                copiedCommand = command
                            }
                            .buttonStyle(FukuroButtonStyle())
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                        )
                    }

                    Text(shortPath)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.secondary.opacity(0.09))
                )
                .padding(.leading, 16)
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 4)
    }

    private var shortPath: String {
        candidate.url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
    }
}

private struct AICacheGroupRow: View {
    let group: CandidateGroup
    @Binding var isExpanded: Bool
    let isHostRunning: (CleanupCandidate) -> Bool
    let staleDays: Int
    let isLocked: Bool
    let onCleanGroup: () -> Void
    let onCleanItem: (CleanupCandidate) -> Void
    let onRevealItem: (CleanupCandidate) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.headline)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(group.items.count) 件 · クリックで個別に表示")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                TierBadge(tier: group.primaryTier)

                Text(ByteFormat.string(from: group.totalBytes))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                let hasRunnable = group.items.contains { !$0.methods.isEmpty }
                if hasRunnable {
                    Button("整理…", action: onCleanGroup)
                        .buttonStyle(FukuroButtonStyle())
                        .disabled(isLocked)
                }
            }

            if isExpanded {
                VStack(spacing: 2) {
                    ForEach(group.items) { candidate in
                        AICacheSingleRow(
                            candidate: candidate,
                            isHostRunning: isHostRunning(candidate),
                            staleDays: staleDays,
                            isLocked: isLocked,
                            showDetail: true,
                            onClean: { onCleanItem(candidate) },
                            onReveal: { onRevealItem(candidate) }
                        )
                    }
                }
                .padding(.leading, 16)
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 4)
    }
}

private struct AICacheSingleRow: View {
    let candidate: CleanupCandidate
    let isHostRunning: Bool
    let staleDays: Int
    let isLocked: Bool
    var showDetail = false
    let onClean: () -> Void
    let onReveal: () -> Void

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        if !showDetail {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 10)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(showDetail ? candidate.title : "\(candidate.toolName) · \(candidate.title)")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if let days = candidate.daysSinceLastUsed(), candidate.isStale(thresholdDays: staleDays) {
                                    Badge(text: "\(days)日更新なし", color: .secondary)
                                }
                                if isHostRunning {
                                    Badge(text: "実行中", color: .secondary)
                                }
                            }
                            if showDetail {
                                Text(shortPath)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            } else if !candidate.detail.isEmpty {
                                Text(candidate.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(candidate.url.path)

                if !showDetail {
                    TierBadge(tier: candidate.tier)
                }

                Text((candidate.isPartialReclaim ? "全体 " : "") + ByteFormat.string(from: candidate.reclaimableBytes))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .help(candidate.isPartialReclaim ? (candidate.consequence ?? "一部だけが削除されます") : "")

                if candidate.methods.isEmpty {
                    Button("Finder", action: onReveal)
                        .buttonStyle(FukuroButtonStyle())
                        .accessibilityLabel("\(candidate.toolName) \(candidate.title)を Finder で表示")
                } else {
                    Button("整理…", action: onClean)
                        .buttonStyle(FukuroButtonStyle(role: .destructive))
                        .disabled(isLocked)
                        .accessibilityLabel("\(candidate.toolName) \(candidate.title)を整理")
                }
            }

            if isExpanded {
                HStack(spacing: 6) {
                    Text(shortPath)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Finder", action: onReveal)
                        .buttonStyle(FukuroButtonStyle())
                }
                .padding(.leading, showDetail ? 0 : 16)
            }
        }
        .padding(.vertical, showDetail ? 4 : 7)
        .padding(.horizontal, 4)
    }

    private var shortPath: String {
        candidate.url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
    }
}

struct TierBadge: View {
    let tier: SafetyTier

    var body: some View {
        Badge(text: tier.label, color: color)
    }

    /// Orange is reserved exclusively for active alerts/warnings.
    private var color: Color {
        switch tier {
        case .safe: return .green
        case .redownloadable: return .blue
        case .caution: return .secondary
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color == .secondary ? Color.secondary : color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.14)))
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
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(suggestion.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(ByteFormat.string(from: suggestion.totalBytes))
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
            Button("確認…", action: onSelect)
                .buttonStyle(FukuroButtonStyle())
                .disabled(isLocked)
                .accessibilityLabel("\(suggestion.title)を確認")
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.08)))
    }
}
