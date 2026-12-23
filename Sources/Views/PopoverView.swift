import SwiftUI

struct PopoverView: View {
    @ObservedObject var viewModel: PopoverViewModel

    private let popoverWidth: CGFloat = 540
    private let listHeight: CGFloat = 330

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CapacityBarView(
                volumeInfo: viewModel.volumeInfo,
                aiCacheBytes: viewModel.aiTotalBytes,
                trashBytes: viewModel.ledgerBytes
            )

            // Active alerts are shown above the tabs so they are visible from either tab.
            if !viewModel.activeAlerts.isEmpty || viewModel.userRulesWarning != nil {
                alertsBanner
            }

            Picker("", selection: $viewModel.selectedTab) {
                Text("AIキャッシュ").tag(PopoverTab.aiCache)
                Text("ストレージ").tag(PopoverTab.storage)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if viewModel.selectedTab == .aiCache {
                ScrollView {
                    AICacheListView(viewModel: viewModel)
                        .padding(.trailing, 4)
                }
                .frame(height: listHeight)
            } else {
                storageTabContent
            }

            Divider()

            statusFeedbackBar

            footerBar
        }
        .padding(14)
        .frame(width: popoverWidth)
    }

    private var alertsBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let warning = viewModel.userRulesWarning {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text("\(warning)。ユーザールールと自動クリーンは停止しています")
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(viewModel.activeAlerts) { alert in
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(alert.message)
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.13))
        )
    }

    private var storageTabContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.isScanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(scanProgressText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if case .failed(let message) = viewModel.scanState {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if viewModel.displayedFolders.isEmpty && viewModel.displayedFiles.isEmpty {
                HStack(spacing: 8) {
                    Text("ホームフォルダのスキャンは手動実行です")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("今すぐスキャン", action: viewModel.startScan)
                        .buttonStyle(FukuroButtonStyle(role: .primary))
                        .disabled(viewModel.isInteractionLocked)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.secondary.opacity(0.08))
                )
            }

            ScrollView {
                HStack(alignment: .top, spacing: 12) {
                    TopItemsSection(
                        title: "大きいフォルダ（ホーム直下）",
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
                .padding(.trailing, 4)
            }
            .frame(maxHeight: listHeight)
        }
        .frame(height: listHeight, alignment: .top)
    }

    /// Fixed-slot bottom status/feedback line so messages never shift the list vertically.
    private var statusFeedbackBar: some View {
        HStack(spacing: 6) {
            if let feedback = viewModel.deleteFeedback {
                Image(systemName: feedback.isFailure ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(feedback.isFailure ? .red : .green)
                Text(feedback.message)
                    .font(.system(size: 11))
                    .foregroundStyle(feedback.isFailure ? .red : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(feedback.message)
                Spacer(minLength: 4)
                Button {
                    viewModel.dismissDeleteFeedback()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("メッセージを閉じる")
            } else {
                Image(nsImage: StatusBarIcon.make(hasAlert: false))
                    .renderingMode(.template)
                    .resizable()
                    .frame(width: 13, height: 13)
                    .foregroundStyle(.secondary)
                Text(owlStatusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .frame(minHeight: 18)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Text(activeScanStatusText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Button("再スキャン", action: viewModel.rescanActiveTab)
                .buttonStyle(FukuroButtonStyle())
                .disabled(
                    viewModel.selectedTab == .aiCache
                        ? viewModel.isAIInteractionLocked
                        : viewModel.isInteractionLocked
                )
                .keyboardShortcut("r", modifiers: .command)

            Spacer(minLength: 4)

            if viewModel.ledgerBytes > 0 {
                Button("ゴミ箱", action: viewModel.openTrash)
                    .buttonStyle(FukuroButtonStyle())
                    .help("Finder でゴミ箱を開く")
            }

            if viewModel.canPurgeLedger {
                Button("完全削除…", action: viewModel.requestPurgeLedger)
                    .buttonStyle(FukuroButtonStyle(role: .destructive))
                    .disabled(viewModel.isAIInteractionLocked)
                    .help("Fukuro がゴミ箱に入れた \(ByteFormat.string(from: viewModel.ledgerBytes)) のみ完全に削除")
            }

            Button("設定", action: viewModel.openSettings)
                .buttonStyle(FukuroButtonStyle())
                .keyboardShortcut(",", modifiers: .command)

            Menu {
                Button("Fukuro を終了", action: viewModel.quit)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)
            .accessibilityLabel("その他の操作")
        }
    }

    private var owlStatusMessage: String {
        if viewModel.selectedTab == .storage {
            if viewModel.isScanning {
                return "ホームフォルダのすきまを調べているよ…"
            }
            if viewModel.skippedItemCount > 0 {
                return "\(viewModel.skippedItemCount) 項目をスキップしました（除外・読み取り不可など）"
            }
            if viewModel.displayedFolders.isEmpty && viewModel.displayedFiles.isEmpty {
                return "必要なときだけホームフォルダをスキャンするよ"
            }
            return "行をクリックすると Finder で開けるよ"
        }
        if viewModel.isScanningAI {
            return viewModel.candidates.isEmpty
                ? "AI ツールのキャッシュを探しているよ…"
                : "前回の結果を表示しながら更新しているよ…"
        }
        if viewModel.candidates.isEmpty {
            return "目立つキャッシュは見つからなかったよ"
        }
        return "整理は必ず確認画面のあとに実行するよ"
    }

    private var activeScanStatusText: String {
        if viewModel.selectedTab == .aiCache {
            return viewModel.isScanningAI ? "更新中…" : "最終更新 \(viewModel.aiLastScanDateText)"
        }
        return viewModel.isScanning ? "スキャン中…" : "最終更新 \(viewModel.lastScanDateText)"
    }

    private var scanProgressText: String {
        let folderName = viewModel.currentTopLevelName ?? "—"
        return "スキャン済み: \(viewModel.scannedItemCount) 項目（\(folderName)）"
    }
}
