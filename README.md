# ame-browser

ターミナルで動くブラウザ。2 つのモードがあり、タブ・アドレスバー・マウスは共通です。

- **読むモード**: 自前の Zig/Odin エンジン。軽く、文字は本物の端末文字。記事や検索向け。
- **本物モード**: 裏で Chromium を動かし、その画面を端末に流す。YouTube やログインが要るサイト向け。

- `core/render.zig` (Zig): HTML → テキスト変換、リンク抽出。ネイティブ静的ライブラリと wasm32 の両方にビルドできる。
- `app/` (Odin): 取得・ナビゲーション・TUI。Zig と Rust のライブラリを C ABI 経由で呼ぶ。
- `media/src/lib.rs` (Rust): 画像・動画の表示。`media/src/chrome.rs`: Chromium との通信（CDP）と画面の転送。`media/src/sys.rs`: OS ごとの違い（端末入力、起動、共有メモリ）。

## ビルド・実行

```sh
make test        # Zig / Rust / Odin のユニットテスト
make wasm        # lib/ame_core.wasm を生成
make             # bin/ame を生成（Zig / Odin / Rust / cargo が必要）
make smoke       # 端末の中で ame を実際に操作するテスト（ブラウザと python3 が必要）
./bin/ame https://example.com/
```

### 対応 OS

| OS | ビルド | 備考 |
|----|--------|------|
| Linux（Arch、Chimera など） | `make` | Zig 0.17、Odin dev-2026-11、Rust 1.89 以降 |
| macOS | `make` | 画像は共有メモリを使わず端末へ直接送るため、本物モードは Linux より重くなる |
| FreeBSD | `gmake` | `pkg install zig rust gmake curl chromium`。Odin は `pkg` にない時期があり、その場合はソースからビルドする（手順は `.github/workflows/ci.yml`） |
| Windows 10 / 11 | `build.bat` | Visual Studio の C++ ビルドツールが必要。`bin\ame.exe` ができる。本物モードは Chrome か標準の Edge を使う |

OpenBSD と NetBSD はコードの型検査だけで、動作は未確認です。
ビルドに入るのはその OS 用のコードとライブラリだけです（分岐は `media/src/sys.rs` と `media/Cargo.toml`）。
Windows Terminal は kitty graphics に対応していないため、画像と本物モードは粗いブロック表示になります。

## インストールと起動

Arch Linux では AUR から入れられます。

```sh
yay -S ame-browser-git
```

ソースから入れる場合:

```sh
make install PREFIX=$HOME/.local     # ユーザー領域（ランチャー登録まで）
# システム全体なら: sudo make install PREFIX=/usr/local
```

- 端末から: `ame` または `ame https://example.com/`
- アプリランチャー: 「ame」（Terminal Web Browser）を選ぶ。端末ウィンドウ内で起動する。
- 削除: `make uninstall PREFIX=$HOME/.local`

## 操作

### マウス

- リンクの文字か `[n]` をクリック: 開く（画像は全画面、動画は再生）
- 左の縦タブ: クリックで切り替え、`×` で閉じる、`+ 新しいタブ` で追加、ホイールで順に切り替え（端末の幅が 80 桁未満のときは番号だけの表示）
- `‹` `›` `⟳`: 戻る、進む、再読み込み
- アドレスバーをクリック: 入力開始（最初の入力で全体を置き換え）
- ホイール: スクロール
- 文字の選択・コピー: 多くの端末では Shift を押しながらドラッグ

### キー

| キー | 動作 |
|------|------|
| `Ctrl-L` / `o` / `/` | アドレスバー（検索語か URL） |
| `Ctrl-T` / `t`、`Ctrl-W` / `w` | 新しいタブ、タブを閉じる |
| `Alt-1`〜`9` / `Tab` / `]` `[` | タブ切り替え |
| `Ctrl-R` / `r` | 再読み込み |
| `Ctrl-F` / `f`、`n` | ページ内検索、次の一致 |
| `Ctrl-E` | 読むモード / 本物モード |
| `Alt-←` `Alt-→` / `b` / `Backspace` | 戻る・進む／戻る |
| 数字 → `Enter` | 番号の項目を開く |
| `j` `k` / 矢印 / `Space` / `PgUp` `PgDn` / `Home` `End` | スクロール |
| `B` / `H` | ブックマーク／履歴 |
| `q` / `Ctrl-Q` / `Ctrl-C` | 終了（動画の再生中は `q` で停止） |

検索先は環境変数 `AME_SEARCH` で変えられます（`%s` に検索語が入る URL。既定は JavaScript 不要の DuckDuckGo Lite）。
続きは結果の末尾の「次のページ」で開けます。DuckDuckGo がボット確認を出したときは、案内を表示します（ame では回答できません）。

## 本物モード

- **切り替え**: `Ctrl-E`、または右上の「読む / 本物」。選んだモードはサイトごとに `~/.local/share/ame/sites` に記憶します。
- **自動判定**: スクリプトがあるのに本文がほとんどないページ（HTML の 1% 未満かつ 1500 文字未満）は、自動で本物モードになります。
- **必要なもの**: `chromium`、Google Chrome、Brave のどれか（Linux は Flatpak 版も可、macOS と Windows は Edge も可）。場所は `AME_CHROMIUM` で指定できます。
- **キー**: 次のもの以外はすべてページに届きます。`Ctrl-L` `Ctrl-T` `Ctrl-W` `Ctrl-R` `Ctrl-F` `Ctrl-E`、`Ctrl-C`（選択をコピー）、`Alt-←` `Alt-→`（戻る・進む）、`Alt-1`〜`9`（タブ）、`Ctrl-Q`（終了）。
- **ページからの確認**（「続けますか」など）: 最下行に出ます。`Enter` / `y` か `Esc` / `n` で答えます。
- **ログイン**: `ame login [URL]` で、ame 専用プロファイルの Chromium が普通の窓で開きます。そこでログインすると本物モードでも使えます。ame と同時には使えません。
- **拡張機能**: `ame login https://chromewebstore.google.com/` で開いた窓で追加・設定・削除すると、本物モードでも働きます（広告ブロックなど）。本物モードには拡張のボタンが出ないので、設定もこの窓で変えます。普段の Chrome に入れた拡張は引き継ぎません。
- **プロファイル**: `~/.local/share/ame/chromium`（本人だけが読める）。Windows では `%LOCALAPPDATA%\ame\chromium`。普段の Chrome のデータには触れません。Cookie は OS の鍵束を使わずに保存する（Linux・BSD・macOS）ので、このフォルダーは人に渡さないでください。
- **表示**: kitty graphics protocol に対応した端末（kuraokami、ghostty、kitty など）では実画素、それ以外は粗いブロック表示です。対応は起動時に端末へ問い合わせて判定します。
- **省電力・省メモリ**: 画面の更新は最大 30 fps。別のタブを見ている間、Chromium はページの描画を休みます（音は続きます）。本物モードのタブがなくなると 20 秒後に Chromium を終了し、次に使うときに起動し直します。ページのキャッシュは 64 MB まで、Chrome の同期は使いません。
- **制限**: ダウンロード、ファイルの添付、カメラ・マイクは使えません。サイトには自動操作のブラウザ（HeadlessChrome）として見えるため、拒否されることがあります。

## Firefox アカウントのデータ

Firefox でアカウントにサインインし、同期を有効にしておくと、`bm` と `hist` でそのブックマーク・履歴を読めます。
ame は `signedInUser.json` があるプロファイルを選び、DB をコピーして読むので、Firefox を起動したままでも使えます。
サインイン自体は Firefox 側で行います（ame では FxA のログインは行いません）。

## 画像・動画

- 画像は、端末が kitty graphics protocol に対応していれば本物の画像、それ以外は half-block（Linux では `terminal-pixel-animation`）で表示します。
- 動画は ffmpeg でフレームを取り出し、half-block で 60 秒まで再生します。音声は `ffplay` があれば同時に流します。

## 制限

- ページ取得は `curl` の呼び出しで行う（https を含む。`curl` が必要。macOS と Windows には標準で入っている）。
- Firefox の取り込みには `sqlite3` コマンドが必要。
- 画像・動画の再生には `ffmpeg`（音声は任意で `ffplay`）が必要。
- 以下は読むモードの制限。
- JavaScript は実行しない。`<script>` / `<style>` / `<head>` は読み飛ばす。
- wasm はコンパイラ（Zig）で生成したもの。手書きの WAT は含まれない。
- フォーム・CSS レイアウトは非対応（`Ctrl-E` で本物モードへ）。

## ライセンス

GPL-3.0-or-later。詳しくは `LICENSE` を参照してください。
