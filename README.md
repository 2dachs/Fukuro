# Sukima（すきま）

macOS メニューバー常駐のディスク容量チェッカーです。ホームディレクトリ配下をスキャンし、大きいフォルダ・ファイルを表示します。

## 要件

- macOS 14.0 以降
- Xcode（`xcodebuild`）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)

## ビルド

```bash
make gen
make build
make run
```

## インストール

ログイン時起動（`SMAppService`）を検証する場合は `/Applications` への配置が必要です。

```bash
make install
```

## Gatekeeper / quarantine について

ローカルで `make build` した成果物をその場で `make run` する場合、Gatekeeper の警告は原則出ません。

配布物として他の Mac に渡す場合、ダウンロードやコピーにより `com.apple.quarantine` 属性が付与されると、初回起動時に Gatekeeper の警告が表示されることがあります。その場合は、システム設定から許可するか、受け取った側で quarantine 属性を解除してから起動してください。

## AI・開発ツールのキャッシュ整理

「AIキャッシュ」タブでは、Claude / Codex / Cursor などの AI ツール、Ollama / Hugging Face のモデル、npm / uv / Homebrew / Xcode / Docker などのキャッシュを検出します。

- **安全性ランク**: 安全（自動で再生成）/ 再DL可（モデル等）/ 履歴注意（会話履歴など）。初期状態で選択されるのは「安全」のみです。
- **整理方法**: 公式コマンドがあるもの（`npm cache clean --force`、`brew cleanup` など）はコマンドで整理し、空き容量がすぐに増えます。それ以外はゴミ箱へ移動します。Docker のディスクイメージはゴミ箱へ移動できません。
- **ゴミ箱の容量**: Sukima がゴミ箱へ入れた分は容量バーに別色で表示されます。設定で「完全削除を許可」（既定はオフ）をオンにすると、その分だけを完全に削除できます。あなたがゴミ箱に入れたファイルには触れません。
- **おすすめカード**: 孤立した作業データ、放置された worktree、古いリビジョン、依存フォルダなどを理由ごとにまとめ、解放量の大きい順に最大 4 枚表示します。カードを押すと、そのグループを選択した確認シートが開きます。
- **無駄な部分だけを見つける**:
  - Ollama: モデル単位で、他と共有していない分だけを数えます（同じデータを指すタグは 1 件にまとめます）。削除は `ollama rm` です。どのモデルからも参照されていないデータも検出します。
  - Hugging Face: どの ref からも参照されていない古いリビジョンを検出します。
  - Cursor / VS Code / Windsurf / Claude Code: 元のフォルダが削除済みの作業データを「安全」として検出します。
  - エージェントが作った git worktree: 一定期間更新がなく、ブランチ上で未コミットの変更がないものだけを `git worktree remove` で整理します。
  - 依存フォルダ（`node_modules` など）: 設定で承認したプロジェクトフォルダ内の、更新が止まっていて lockfile から再作成できるものだけを検出します。
- **プロジェクトフォルダ**: 設定画面に、AI ツール（Claude Code / Codex / Cursor など）の作業履歴から見つけた候補が並びます。初期状態はすべて未選択で、チェックしたフォルダの中だけを調べます。`~/Desktop` などを調べるとき、macOS のアクセス許可が求められることがあります。
- **ルールの追加・上書き**: `~/Library/Application Support/Sukima/rules.json`（`schemaVersion: 1`、同梱の `Resources/RulePacks/builtin.json` と同じ形式）で `id` 単位に上書きでき、`"disabled": true` で無効にできます。

## テスト

```bash
make test
```

## 使い方

1. メニューバーのドライブアイコンをクリックしてポップオーバーを開く
2. 初回表示時に自動でスキャンが始まる
3. 大きいフォルダ・ファイルの確認、不要な項目のゴミ箱移動、再スキャンが可能
4. 「ログイン時に起動」は `/Applications` にインストール後に利用

## ライセンス

個人用・ローカル配布のみを想定しています。
