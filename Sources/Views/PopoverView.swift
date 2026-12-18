import SwiftUI

struct PopoverView: View {
    @ObservedObject var viewModel: PopoverViewModel

    private let popoverWidth: CGFloat = 540
    private let popoverMaxHeight: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CapacityBarView(
                volumeInfo: viewModel.volumeInfo,
                aiCacheBytes: viewModel.aiTotalBytes,
                trashBytes: viewModel.ledgerBytes
            )
            .onHover { isHovered in
                viewModel.setOwlGuide(
                    "空き容量と、Fukuro が見つけた AI キャッシュ・ゴミ箱の割合だよ",
                    active: isHovered
                )
            }

            Picker("", selection: $viewModel.selectedTab) {
                Text("ストレージ").tag(PopoverTab.storage)
                Text("AIキャッシュ \(ByteFormat.string(from: viewModel.aiTotalBytes))").tag(PopoverTab.aiCache)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if viewModel.selectedTab == .storage, viewModel.isScanning {
                Text(scanProgressText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if case .failed(let message) = viewModel.scanState {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }

            if let deleteFeedback = viewModel.deleteFeedback {
                Text(deleteFeedback.message)
                    .font(.caption2)
                    .foregroundStyle(deleteFeedback.isFailure ? .red : .secondary)
                    .lineLimit(3)
            }

            if viewModel.selectedTab == .aiCache {
                AppKitScrollView(maxHeight: popoverMaxHeight) {
                    AICacheListView(viewModel: viewModel, width: popoverWidth - 24)
                }
                .frame(height: popoverMaxHeight)
            } else {
            AppKitScrollView(maxHeight: popoverMaxHeight) {
                HStack(alignment: .top, spacing: 12) {
                    TopItemsSection(
                        title: "大きいフォルダ（ホーム直下の合計）",
                        items: viewModel.displayedFolders,
                        isDeletable: viewModel.isDeletable,
                        isInteractionLocked: viewModel.isInteractionLocked,
                        deletingItemID: viewModel.deletingItemID,
                        onRequestDelete: viewModel.requestDelete,
                        onRevealInFinder: viewModel.revealInFinder,
                        onGuideHover: { text, active in viewModel.setOwlGuide(text, active: active) }
                    )

                    Divider()

                    TopItemsSection(
                        title: "大きいファイル／アプリ（全階層）",
                        items: viewModel.displayedFiles,
                        isDeletable: viewModel.isDeletable,
                        isInteractionLocked: viewModel.isInteractionLocked,
                        deletingItemID: viewModel.deletingItemID,
                        onRequestDelete: viewModel.requestDelete,
                        onRevealInFinder: viewModel.revealInFinder,
                        onGuideHover: { text, active in viewModel.setOwlGuide(text, active: active) }
                    )
                }
                .frame(width: popoverWidth - 24)
            }
            .frame(height: popoverMaxHeight)
            }

            HStack(spacing: 8) {
                AppKitActionButton(
                    title: "再スキャン",
                    isEnabled: viewModel.selectedTab == .aiCache
                        ? !viewModel.isAIInteractionLocked
                        : !viewModel.isInteractionLocked,
                    isDestructive: false,
                    onHoverChange: { viewModel.setOwlGuide("今のタブの内容を最新状態に調べ直すよ", active: $0) },
                    action: viewModel.rescanActiveTab
                )
                .frame(width: 72, height: 24)

                if viewModel.ledgerBytes > 0 {
                    AppKitActionButton(
                        title: "ゴミ箱を開く",
                        isEnabled: true,
                        isDestructive: false,
                        onHoverChange: { viewModel.setOwlGuide("Finder でゴミ箱を開くよ。戻したいファイルはここから戻せるよ", active: $0) },
                        action: viewModel.openTrash
                    )
                    .frame(width: 84, height: 24)
                }

                if viewModel.canPurgeLedger {
                    AppKitActionButton(
                        title: "ゴミ箱の \(ByteFormat.string(from: viewModel.ledgerBytes)) を完全削除",
                        isEnabled: !viewModel.isAIInteractionLocked,
                        isDestructive: true,
                        onHoverChange: { viewModel.setOwlGuide("Fukuro がゴミ箱に入れた分だけを完全に消すよ。自分で捨てたファイルには触らないよ", active: $0) },
                        action: viewModel.requestPurgeLedger
                    )
                    .frame(width: 168, height: 24)
                }

                Spacer()

                Text(activeScanStatusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if viewModel.selectedTab == .storage, viewModel.skippedItemCount > 0, !viewModel.isScanning {
                Text("\(viewModel.skippedItemCount) 項目をスキップしました（除外・読み取り不可など）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            owlGuideBar

            Divider()

            HStack {
                AppKitActionButton(
                    title: "設定…",
                    isEnabled: true,
                    isDestructive: false,
                    onHoverChange: { viewModel.setOwlGuide("定期チェックや通知、自動クリーン、プロジェクトフォルダを設定できるよ", active: $0) },
                    action: viewModel.openSettings
                )
                .frame(width: 64, height: 24)

                Spacer()

                AppKitActionButton(
                    title: "終了",
                    isEnabled: true,
                    isDestructive: false,
                    onHoverChange: { viewModel.setOwlGuide("Fukuro をメニューバーから終了するよ", active: $0) },
                    action: viewModel.quit
                )
                .frame(width: 56, height: 24)
            }
        }
        .padding(12)
        .frame(width: popoverWidth)
    }

    private var owlGuideBar: some View {
        let isActive = viewModel.owlGuideText != nil
        let message = viewModel.owlGuideText ?? defaultOwlMessage
        return HStack(spacing: 6) {
            Image(nsImage: StatusBarIcon.make(hasAlert: false))
                .renderingMode(.template)
                .resizable()
                .frame(width: 14, height: 14)
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
            Text(message)
                .font(.system(size: 10.5))
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.09) : Color.secondary.opacity(0.06))
        )
    }

    private var defaultOwlMessage: String {
        if viewModel.selectedTab == .storage, viewModel.isScanning {
            return "ホー、ホームフォルダのすきまを調べているよ…"
        }
        if viewModel.selectedTab == .aiCache, viewModel.isScanningAI {
            return "ホー、AI ツールのキャッシュを探しているよ…"
        }
        return "気になる項目にカーソルを合わせると、ここで説明するよ"
    }

    private var activeScanStatusText: String {
        if viewModel.selectedTab == .aiCache {
            return viewModel.isScanningAI ? "スキャン中…（途中結果）" : "最終: \(viewModel.aiLastScanDateText)"
        }
        return viewModel.isScanning ? "スキャン中…（途中結果）" : "最終: \(viewModel.lastScanDateText)"
    }

    private var scanProgressText: String {
        let folderName = viewModel.currentTopLevelName ?? "—"
        return "スキャン済み: \(viewModel.scannedItemCount) 項目 / スキャン中: \(folderName)"
    }
}
