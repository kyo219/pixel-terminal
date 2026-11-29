# Pixel Terminal

macOS 用の軽量ターミナルです。ターミナル（libghostty）の横に小さなピクセルアートのオフィスがあり、このアプリのタブで動いている Claude Code のセッションがキャラクターとして働く様子（作業中・調査中・承認待ち・完了など）を表示します。オフィスの表示には [Pixel Agents](https://github.com/pixel-agents-hq/pixel-agents) の Web UI をそのまま（無改変で）埋め込んでいます。

- エージェントを使わなければ、ただのターミナルです（オフィスは隠れたまま、WebKit も起動しません）。
- 表示される状態はすべて Claude Code のフックから受け取った事実だけです。ターミナルの文字列から推測はしません。

## ビルドと起動

必要なもの: macOS 13 以降、Xcode 26 以降（Swift 6.2）。Node は不要です（オフィス UI はビルド済みのものを `Vendor/` に同梱）。

```sh
scripts/build-app.sh            # build/PixelTerminal.app を作成（ad-hoc 署名）
open build/PixelTerminal.app
```

スクリプトは `DEVELOPER_DIR=/Applications/Xcode-26.3.0.app/Contents/Developer` を既定で使います（別の Xcode を使うときは `DEVELOPER_DIR` を指定）。開発中は `swift build` / `swift test` も使えます。

## 画面構成

`[ツリー | タブ領域 | オフィス]`（オフィスを左に置く設定では `[ツリー | オフィス | タブ領域]`）。

- **タブ**: ターミナル、サブエージェントのアクティビティ、サブエージェントの並べて表示、の 3 種類。タブには Claude Code の状態マーク（● 作業中 / ! 承認待ち / ? 入力待ち / ✓ 完了 / × エラー / ○ 終了）が付き、承認待ちのタブはオレンジ色で目立ちます。
- **ツリー**（左）: 「ターミナル」（エージェントが動いていないタブ）と「エージェント」（セッションとそのサブエージェント）。
  - ターミナル行・セッション行をクリック → そのタブへ移動してフォーカス。
  - サブエージェント行をクリック → そのサブエージェントのアクティビティタブを開く（フックで受け取ったツール呼び出し・承認待ち・開始/終了だけを時系列で表示。読み取り専用）。
  - セッション行の ▦ ボタン（右クリックメニューにもあり）→ そのセッションのサブエージェントを並べて表示（1→全面、2→左右、3〜4→2×2、それ以上→グリッド）。
- **オフィス**（右）: キャラクターをクリックするとそのセッションのタブへ移動します。サブエージェント（親の近くに立つ小さな助手）をクリックするとアクティビティタブを開きます。カメラは固定で、部屋全体が常に収まるよう自動で拡大縮小します（ズーム・パンはありません）。背景はターミナルの背景色に合わせます。
- 最初の Claude Code セッションが始まるとオフィスとツリーが自動で開きます。ただし自分で閉じた場合は、自分で開き直すまで自動では開きません（閉じている間にエージェントが動いていると、オフィスボタンにオレンジの点が付きます）。
- 幅・表示/非表示・オフィスの左右は保存されます。終了したセッションのキャラクターは 20 秒ほど待機姿勢で残ってから退場し、ツリーには「終了」として 30 分残ります。

## ショートカット

| 操作 | キー |
| --- | --- |
| 新規タブ / タブを閉じる | ⌘T / ⌘W |
| タブ切り替え | ⌘1〜⌘9、⇧⌘] / ⇧⌘[ |
| ツリーの表示/非表示 | ⌘B |
| オフィスの表示/非表示 | ⇧⌘O（タブバー右端のボタンも可） |
| オフィスを左側に | メニュー「表示」 |
| コピー / ペースト / すべて選択 | ⌘C / ⌘V / ⌘A |

## Claude Code 連携のしくみ

1. 各ターミナルタブのシェルには `PIXELTERM_PANE`（タブ ID）と `PIXELTERM_SOCK`（アプリのソケット）が設定されます。
2. Claude Code のフックが小さなヘルパー `pixel-hook`（C 製、`~/Library/Application Support/PixelTerminal/bin/pixel-hook` にアプリ起動時にコピー）を呼びます。ヘルパーは上の 2 つの環境変数が無ければ何もせず即終了するので、**このアプリの外で動く Claude Code には影響しません**。ある場合だけ、フックの JSON を 1 行にしてアプリの Unix ソケット（`~/Library/Application Support/PixelTerminal/run/<pid>.sock`）へ送ります。標準出力/エラーには何も書かず、常に終了コード 0、全体で 1 秒以内に終わります。
3. アプリはセッション（`session_id`）ごとに状態を管理します。終了は SessionEnd フック、Claude プロセスの終了監視（kqueue）、タブを閉じたこと、のいずれかで検出します。ポーリングはしません。

### インストール / アンインストール

メニュー「Claude Code 連携」から行います（初回起動時に一度だけ確認ダイアログが出ます。勝手にインストールはしません）。

- 対象: `$CLAUDE_CONFIG_DIR/settings.json`（未設定なら `~/.claude/settings.json`）。
- 既存の設定とフックはすべて残し、Pixel Terminal のエントリ（ヘルパーのパスで識別）だけを追加・削除します。変更前に `settings.json.pixelterminal-backup-<日時>` を作り、書き込みはアトミックです。何度実行しても結果は同じです。
- `settings.json` が正しい JSON でない場合は変更せず、その旨を表示します。
- 対象イベント: SessionStart, SessionEnd, UserPromptSubmit, PreToolUse, PostToolUse, PostToolUseFailure, PermissionRequest, Notification, Stop, StopFailure, SubagentStart, SubagentStop。SessionEnd 以外は `async`（Claude を待たせない）、SessionEnd は同期・タイムアウト 1 秒です。
- 設定ファイルを変えずに試すには: `build/PixelTerminal.app/Contents/MacOS/PixelTerminal --print-hooks-settings > /tmp/pt-hooks.json` を作り、アプリのタブで `claude --settings /tmp/pt-hooks.json` と起動します。

### モックイベント（デモ用・Claude 不要）

アプリのタブの中で実行します（そのタブの `PIXELTERM_*` を使います）。

```sh
scripts/mock-events.sh demo            # 1 セッションで全状態を順に再生
scripts/mock-events.sh subagents       # サブエージェント 2 体
scripts/mock-events.sh bash mysession  # 単発イベント（start/prompt/bash/read/edit/approve/input/done/error/end）
```

## 既知の制限

- 承認ダイアログで「許可」した後、ツールの PostToolUse が届くまでは「承認待ち」の表示のままです（許可そのものを知らせるフックがないため）。
- Pixel Agents の UI は、ツール実行の合間（考え中）のラベルを「Idle」と表示します。入力待ちのラベル/吹き出しは数秒で消えます（UI 側の仕様）。
- サブエージェントと親の Agent ツール呼び出しの対応付けは、SubagentStart を未対応の Agent 呼び出しへ古い順に割り当てて推定しています（フックに直接の対応情報がないため）。並列起動では入れ違う可能性があります。
- 非同期フックは別プロセスで送られるため、ごく近い時刻のイベントの到着順が前後することがあります。
- `kill -9` などで SessionEnd が来ない場合も、プロセス終了監視で「終了」になります。アプリより先に Claude が動いていた場合は、次のフックから表示されます。
- `settings.json` の書き戻し時、キーの並び順と整形は JSON の標準形式（キー順ソート・インデント 2）になります。内容は保持されます。
- タブの分割、オフィスの編集、自動アップデート、公証（notarization）はありません。オフィスのレイアウトは同梱の 1 種類のみです。
- Claude Code 以外のエージェントには未対応です（Claude 固有の処理は `Sources/PixelCore/ClaudeCode/` にまとめてあります）。

## 開発メモ

- `swift test`: フック → 状態遷移、セッション管理、settings.json のマージ/削除、オフィス用メッセージ変換、ツリー/タイル/ログ整形のテスト。
- `scripts/build-office-ui.sh`: Pixel Agents の UI を固定コミットから再ビルドして `Vendor/pixel-agents-webview/` を更新（Node が必要。通常は不要）。
- `scripts/gen-office-layout.py`: 同梱オフィスレイアウト（`Resources/office-layout.json`、Pixel Agents のレイアウト形式）を生成。
- オフィスのカスタマイズ（通信、アセット読み込み、10fps 制限と非表示時の停止、不要 UI の非表示、カメラ固定、配色）はすべて `Resources/office-bridge.js` の注入 JS/CSS で行い、Pixel Agents のソースには手を入れていません。
- 検証用の環境変数（通常は不要）: `PIXELTERM_SKIP_HOOK_PROMPT`、`PIXELTERM_LOG_EVENTS=<file>`（受信フックの記録）、`PIXELTERM_SNAPSHOT_DIR`（`kill -USR1` でスナップショット）、`PIXELTERM_DEV_INPUT`（`kill -USR2` でファイルの各行を現在のタブへ入力）、`PIXELTERM_APPEARANCE=light|dark`、`PIXELTERM_OFFICE_LAYOUT=<file>`。

## サードパーティライセンス

- [libghostty-spm](https://github.com/Lakr233/libghostty-spm) — MIT License（Copyright (c) Lakr233）。同梱の terminfo とシェル統合も MIT。
- [Ghostty](https://ghostty.org) — MIT License（Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors）。libghostty-spm 経由でバイナリとして利用。
- [Pixel Agents](https://github.com/pixel-agents-hq/pixel-agents) — MIT License（Copyright (c) 2026 Pablo De Lucca）。ビルド済み Web UI を無改変で `Vendor/pixel-agents-webview/` に同梱（コミット・ビルド手順は同ディレクトリの `NOTICE`、ライセンス全文は `LICENSE`）。ピクセルアートは [JIK-A-4 の Metro City](https://jik-a-4.itch.io/metrocity-free-topdown-character-pack) をもとにしています（Pixel Agents の表記に従う）。UI が使うフォント FS Pixel Sans（`fonts/FSPixelSansUnicode-Regular.ttf`）は Pixel Agents が同梱しているものですが、同リポジトリにフォント個別のライセンス表記はなく、再配布条件は未確認です。
