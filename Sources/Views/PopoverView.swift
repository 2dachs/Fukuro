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
                        onRevealInFinder: viewModel.revealInFinder
                    )

                    Divider()

                    TopItemsSection(
                        title: "大きいファイル／アプリ（全階層）",
                        items: viewModel.displayedFiles,
                        isDeletable: viewModel.isDeletable,
                        isInteractionLocked: viewModel.isInteractionLocked,
                        deletingItemID: viewModel.deletingItemID,
                        onRequestDelete: viewModel.requestDelete,
                        onRevealInFinder: viewModel.revealInFinder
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
                    action: viewModel.rescanActiveTab
                )
                .frame(width: 72, height: 24)

                if viewModel.ledgerBytes > 0 {
                    AppKitActionButton(
                        title: "ゴミ箱を開く",
                        isEnabled: true,
                        isDestructive: false,
                        action: viewModel.openTrash
                    )
                    .frame(width: 84, height: 24)
                }

                if viewModel.canPurgeLedger {
                    AppKitActionButton(
                        title: "ゴミ箱の \(ByteFormat.string(from: viewModel.ledgerBytes)) を完全削除",
                        isEnabled: !viewModel.isAIInteractionLocked,
                        isDestructive: true,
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

            Divider()

            HStack {
                AppKitActionButton(
                    title: "設定…",
                    isEnabled: true,
                    isDestructive: false,
                    action: viewModel.openSettings
                )
                .frame(width: 64, height: 24)

                Spacer()

                AppKitActionButton(
                    title: "終了",
                    isEnabled: true,
                    isDestructive: false,
                    action: viewModel.quit
                )
                .frame(width: 56, height: 24)
            }
        }
        .padding(12)
        .frame(width: popoverWidth)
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
