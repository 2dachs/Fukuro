# Fukuro

> **Fukuro** is a lightweight, native macOS (14+) menu bar utility that watches your disk space and AI / developer tool caches so you notice bloat before your drive fills up. Built with Swift and zero external dependencies, it prioritizes cautious cleanup—never deleting anything without your explicit confirmation, categorizing targets into three safety tiers, and keeping all data strictly local with zero telemetry.

macOS メニューバーに常駐し、**AI 時代のディスクの隙間を守る**ディスク容量チェッカー＆キャッシュ整理ツールです。
Claude Code・Codex・Cursor・Ollama・Hugging Face・npm・Homebrew などのキャッシュを監視し、溜まり過ぎる前に知らせ、安全に確認しながら整理できます。

- **対応環境**: macOS 14.0（Sonoma）以降（macOS 専用）
- **外部依存**: ゼロ（Swift / AppKit / SwiftUI のみ・本体 1 プロセス）
- **テレメトリ**: なし（履歴・ログはすべてローカル保存）

---

## スクリーンショット

<!-- 実機で以下の 3 枚を撮影して docs/screenshots/ に配置し、コメントを外して公開:
![ポップオーバー（AI キャッシュタブ）](docs/screenshots/popover.png)
![おすすめカード](docs/screenshots/suggestions.png)
![確認シート（部分整理の期間フィルタ）](docs/screenshots/confirm-sheet.png)
-->

_公開前に実機スクリーンショット 3 枚（ポップオーバー・おすすめカード・確認シート）を `docs/screenshots/` に追加予定です。_

---

## 主な機能

### 1. AI・開発ツールキャッシュの検出と整理（組み込み 45 ルール）

「AI キャッシュ」タブでは、AI ツール・ローカルモデル・パッケージマネージャ・コンテナなどのキャッシュを横断的に検出します。

- **おすすめカード**: 孤立した作業データ、放置された git worktree、古いリビジョン、放置された依存フォルダなどを理由ごとにまとめ、解放量の大きい順に最大 4 枚表示します。
- **古いものだけの部分整理**: 確認シートで対象期間（すべて / 30 日以上前 / 90 日以上前 / 180 日以上前）を選び、古い会話セッションや履歴だけを整理できます。実行直前に各ファイルの最終更新日時を再検証し、スキャン後に更新されたファイルは自動で除外します。
- **無駄な部分だけのピンポイント検出**:
  - **Ollama**: モデル単位で共有していない容量だけを計測し、`ollama rm` でのみ削除します（ゴミ箱フォールバックなし）。どのモデルからも参照されていない未使用 blob は、Ollama 非起動時のみ安全候補として検出します。
  - **Hugging Face**: どの ref からも参照されていない古いリビジョンを検出します。
  - **Claude Code / Codex / Cursor / VS Code / Windsurf**: 元のプロジェクトフォルダが削除済みの孤立データを検出します。Claude Code の `memory/` はいかなる経路でも対象外です。
  - **放置された git worktree**: 一定期間更新がなく、ブランチ上で未コミット変更がない linked worktree のみを `git worktree remove`（`--force` なし）で整理します。未コミット変更がある場合は理由を表示し整理しません。
  - **プロジェクトの依存フォルダ**: 設定で承認したプロジェクトフォルダ内のみを対象に、更新が止まり lockfile / マニフェストから再作成できるフォルダ（`node_modules` / `.venv` / `target` / `.next` / `.build` / `Pods` 等）を検出します。git 追跡中のフォルダは「要確認」とし整理ボタンを出しません。
- **未分類キャッシュ & 重複モデル**: 既存ルール外の大きなキャッシュ（500 MB 以上）の検出や、Ollama / Hugging Face / LM Studio / MLX をまたぐ同一モデルファイルの検出（Finder 表示のみ）に対応しています。

### 2. 増えすぎの見張りと通知

- **定期チェック（バックグラウンド）**: `NSBackgroundActivityScheduler`（utility 優先度）を使い、AI キャッシュのみを定期計測します（設定で「オフ / 毎日 / 毎週」、既定は「毎日」）。起動直後に即スキャンせず、バックグラウンドではプロジェクトフォルダにも触れません。
- **増加の追跡**: スキャン完了ごとにスナップショットを直近 90 日・最大 200 件（6 時間以内の再スキャンは上書き）記録し、AI キャッシュタブ上部に 7 日前からの増減を表示します。
- **ヒステリシス付き警告と通知**:
  - **空き容量不足**: 空き < 20 GB または空き率 < 10% で発火（空き > 25 GB かつ空き率 > 12% で解除）
  - **AI キャッシュ急増**: 7 日前比 +5 GB 以上で発火（+2 GB 未満で解除）
  - **安全に整理できる量**: 安全ティア合計 10 GB 以上で発火（5 GB 未満で解除）
  - 同種アラートの再通知は解除されるまで **7 日間抑制**（再起動しても維持）。一度解除してから再発火した場合はすぐ通知します。
  - 通知は**既定オフ**（設定でオンにしたときだけ macOS の通知許可を要求）。通知オフでもメニューバーのフクロウアイコンの色とバッジで警告が分かります。

### 3. 自動クリーン（既定オフ・完全オプトイン）

- 設定で明示的にオンにし、対象にする「安全」ティアのルールを個別に選んだ場合のみ定期チェック時に実行します。
- **実行下限 100 MB**: 対象ルールの合計が 100 MB 未満の場合は実行を保留します。
- 実行中のツールはスキップし、完全削除は行いません（公式コマンドまたはゴミ箱移動のみ）。
- 実行履歴は日時付きで保存され、同じ項目の繰り返しは設定画面で過去 7 日分を集約表示します。

### 4. ホームディレクトリの容量チェック

「ストレージ」タブでは、ホームディレクトリ配下の手動スキャンにより大きいフォルダ・ファイルを確認し、Finder 表示やゴミ箱移動ができます。

---

## 安全設計

Fukuro は「消し方の慎重さ」を最優先に設計しています。

1. **無断では削除しない**: 手動整理は必ず確認シートでの明示操作を経ます。自動クリーンも既定オフ・安全ティア限定・ルール個別選択・下限 100 MB の範囲内でのみ動作します。
2. **3 段階の安全性ティア**:
   - **安全**: 自動で再生成されるキャッシュ・ログ。一括整理で初期選択されるのはこのティアだけです。
   - **再取得が必要**: モデル・仮想マシン・依存フォルダなど。初期未選択。
   - **履歴が消える**: 会話履歴・ワークスペース状態など。初期未選択。
3. **パス検証ガード（`AICacheSafetyGuard`）**: 削除対象は許可ルート配下かつシンボリックリンクによる脱出がないこと、保護ルート自体でないことを実行直前に検証します。
4. **公式コマンド優先・非安全ティアのフォールバック禁止**: 公式コマンドがあるキャッシュはコマンド優先。安全ティア以外はコマンド失敗時にゴミ箱へフォールバックしません。
5. **ゴミ箱台帳（`TrashLedger`）**: Fukuro がゴミ箱へ入れた項目だけを記録し、容量バーに別色で表示します。設定で「完全削除を許可」（既定オフ）をオンにしても、Fukuro が入れた分だけを削除し、ユーザー自身がゴミ箱に入れたファイルには一切触れません。
6. **ステージングによる安全なバッチ移動**: ファイル単位の部分整理では、一度ローカルのステージング領域に元の相対パスと復元用マニフェスト付きでまとめてからゴミ箱へ送ります（バッチ移動のため Finder の「戻す」は使えません）。途中終了時は次回起動時に検出し、ユーザーに「ゴミ箱へ送る／元の場所へ戻す」を選ばせます。
7. **Claude Code `memory/` の常時保護**: 孤立プロジェクト整理・部分整理のいずれでも、`memory/` 配下は決して対象に含めません。
8. **最小権限・ローカル完結**: アクセシビリティ許可やキー監視は不要。外部通信・テレメトリは一切ありません。

---

## 軽量・ミニマルの予算と実測値

| 項目 | 目標・原則 | 実測値（Apple Silicon / Release ビルド） |
|---|---|---|
| 外部依存 | ゼロ | **0**（Swift / AppKit / SwiftUI のみ） |
| アプリ本体サイズ | 10 MB 未満 | **3.9 MB**（Universal 実行ファイル **2.5 MB**：`arm64` 1.28 MB / `x86_64` 1.32 MB） |
| 常駐メモリ（起動直後） | 軽量を維持 | 物理フットプリント **15 MB**（ピーク 15 MB） |
| 常駐メモリ（AI キャッシュスキャン直後） | 軽量を維持 | 物理フットプリント **20 MB**（ピーク 42 MB） |
| 常駐メモリ（ポップオーバー表示後） | 軽量を維持 | 物理フットプリント **41 MB**（ピーク 42 MB） |
| 常駐メモリ（アイドル時・ポップオーバー閉鎖後） | 50 MB 未満 | 物理フットプリント **37 MB**（ピーク 43 MB） |
| スキャン時間（AI キャッシュ＋未分類探索） | キャンセル可能・結果キャッシュあり | **12.2 秒**（実機データ環境） |
| バックグラウンド I/O | AI キャッシュのみ（最短 1 日 1 回）。ホーム全体スキャンは手動のみ | 達成 |

※ 計測は `make measure`（`footprint -p` による 5 フェーズ計測）で再現できます。環境内のキャッシュ量・ファイル数によってスキャン時間やメモリ使用量は前後します。

```bash
make measure
```

---

## ソースからのビルド

### 要件

- macOS 14.0 以降
- Xcode（`xcodebuild`）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）

### ビルド・起動・インストール

```bash
# Xcode プロジェクト生成
make gen

# Release ビルド
make build

# /Applications/Fukuro.app へインストールして起動
make run

# /Applications/Fukuro.app へのインストールのみ
make install
```

ログイン時起動（`SMAppService`）を利用する場合は `/Applications/Fukuro.app` への配置が必要です。

### テスト

```bash
make test
```

### Gatekeeper / Developer ID 署名・公証について

ローカルで `make build` したアプリをその場で起動する場合、Gatekeeper の警告は原則出ません。

配布用ビルドを Developer ID で署名・Apple 公証し、配布用 ZIP（＋SHA-256）を作成する場合は [scripts/sign_and_notarize.sh](scripts/sign_and_notarize.sh) を使用します。

```bash
# 1. 初回のみ: notarytool 用の Keychain プロファイルを登録
xcrun notarytool store-credentials "fukuro-notary" \
  --apple-id "<APPLE_ID>" \
  --team-id "<TEAM_ID>" \
  --password "<APP_SPECIFIC_PASSWORD>"

# 2. Release ビルド → Developer ID 署名 → 公証 → ステープル → dist/Fukuro-<version>.zip 生成
DEVELOPER_ID_APP="Developer ID Application: <Your Name> (<TEAM_ID>)" \
NOTARY_PROFILE="fukuro-notary" \
  make notarize

# 署名と検証のみ（Apple へ送信しないローカル確認）
DEVELOPER_ID_APP="Developer ID Application: <Your Name> (<TEAM_ID>)" \
  bash scripts/sign_and_notarize.sh --skip-notarize
```

---

## 使い方

1. メニューバーのフクロウアイコンをクリックしてポップオーバーを開く
2. 「AI キャッシュ」タブでおすすめカードやカテゴリごとのキャッシュを確認し、確認シートから安全に整理する
3. 必要に応じて設定画面（歯車アイコン）から定期チェック間隔・通知・自動クリーン・プロジェクトフォルダを調整する
4. ユーザー独自ルールの追加・上書きは `~/Library/Application Support/Fukuro/rules.json`（`schemaVersion: 1`、同梱の [builtin.json](Resources/RulePacks/builtin.json) と同形式）で行えます。旧 `~/Library/Application Support/Sukima/` からの既存データは初回起動時に自動でコピー引き継ぎされます。`"disabled": true` で組み込みルールの無効化も可能です

---

## コントリビューション・セキュリティ報告

- **ルール追加・改善の提案**: [CONTRIBUTING.md](CONTRIBUTING.md) をご覧ください。新しいルールには「パス」「ティアの根拠」「確認日（`verified`）」が必要です。
- **誤削除につながる問題の報告**: [SECURITY.md](SECURITY.md) に沿ってご連絡ください。

---

## ライセンス

公開直前に確定予定です。
