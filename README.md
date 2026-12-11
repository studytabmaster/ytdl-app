# YouTube ダウンローダー（Flask + yt-dlp）

YouTube の URL を入力すると、サーバー側で `yt-dlp` を使ってダウンロードし、`ffmpeg` で処理して MP4（動画）または MP3（音声のみ）として保存・ダウンロードできる Web アプリです。

## 機能

- YouTube URL から MP4 をダウンロード（画質 360p / 720p / 1080p を選択）
- 音声のみ（MP3）ダウンロードに対応（128 / 192 / 320kbps を選択）
- 日本語字幕を優先して取得し、MP4 にソフト字幕として埋め込み（再エンコードなし）
- MP3 にタイトル・投稿者・カバー画像のメタデータを自動埋め込み
- プレビューでその場再生（YouTube 埋め込みプレイヤー）と高画質サムネイル保存
- URL 正規化（`youtu.be` / `shorts` / `watch?v=` などを整理）と YouTube ドメイン制限
- 事前プレビュー（タイトル・長さ・サムネイル・推定サイズ・最大解像度・字幕の有無）
- プレビュー結果をキャッシュし、ダウンロード開始時の再取得を省略（開始が高速）
- ジョブ ID を発行して非同期処理（ポーリングで進捗表示）
- `yt-dlp` の `progress_hooks` から進捗率（0-100）を取得
- キャンセル対応
- 同時実行数を `MAX_JOBS`（既定: 2）で制御（超過時は 429）
- IP 単位の簡易レート制限（既定: 10回/時間）
- 長すぎる動画を拒否（既定: 2時間超）
- ダウンロードファイルは `downloads/<job_id>/` に保存
- 1時間以上経過したジョブ/ファイルをバックグラウンドで自動削除
- Cookie 対応（`COOKIES_PATH` にファイルがある場合のみ `cookiefile` として渡す）

## Windows でかんたん起動（同梱ランタイム・1080p 対応）

このフォルダには、Python と ffmpeg を同梱したローカル実行用のランタイム（`local/`）が含まれています。Python のインストールは不要です。

1. `cookies.txt` がこのフォルダにあることを確認します。
2. **`start-local.bat` をダブルクリック**します。
3. ブラウザが自動で開きます（`http://127.0.0.1:8000`）。
4. ダウンロードが終わったら、黒いウィンドウを閉じると停止します。

- 自宅の回線（住宅 IP）を使うため、Render で発生する BOT 判定を回避でき、**1080p / 高音質 MP3** が利用できます。
- `ffmpeg` は `imageio-ffmpeg` 同梱のものを使うため、別途インストールは不要です。
- `local/` フォルダはサイズが大きいため、GitHub にはアップロードしないでください（`.gitignore` / `.dockerignore` で除外済み）。

## 必要要件（手動セットアップの場合）

- Python 3.12 以上（推奨）
- `ffmpeg`（PATH が通っていること）

## ローカル起動手順

1. 依存関係をインストールします。

```bash
pip install -r requirements.txt
```

2. アプリを起動します。同梱の `cookies.txt` を使う場合は `COOKIES_PATH` を設定してください（任意）。

```bash
export COOKIES_PATH="$(pwd)/cookies.txt"
python app.py
```

Windows PowerShell:

```powershell
$env:COOKIES_PATH="$PWD\cookies.txt"
python app.py
```

3. ブラウザで以下にアクセスします。

- http://localhost:8000

### 環境変数（任意）

- `PORT`：待ち受けポート（既定: `8000`）
- `HOST`：待ち受けアドレス（既定: `0.0.0.0`。ローカル起動時は `127.0.0.1`）
- `OPEN_BROWSER`：`1` にすると起動後にブラウザを自動で開く
- `FFMPEG_LOCATION`：ffmpeg のパス（`imageio-ffmpeg` が無い環境で使用）
- `YTDLP_PROXY`：yt-dlp が使うプロキシ URL（例: `http://user:pass@host:port`）
- `MAX_JOBS`：同時実行ジョブ数の上限（既定: `2`）
- `COOKIES_PATH`：Cookie ファイルのパス（ファイルが存在する場合のみ使用）
- `MAX_DURATION_SECONDS`：許可する最大動画長（秒、既定: `7200`）
- `RATE_LIMIT_MAX_REQUESTS`：IPごとの許可リクエスト数（既定: `10`）
- `RATE_LIMIT_WINDOW_SECONDS`：レート制限の時間窓（秒、既定: `3600`）
- `YTDLP_CONCURRENT_FRAGMENTS`：分割配信の並列ダウンロード数（既定: `4`）
- `PREVIEW_CACHE_TTL_SECONDS`：プレビュー情報の再利用時間（秒、既定: `600`。`0` で無効）
- `YTDLP_EXTERNAL_DOWNLOADER`：`aria2` にすると aria2c を外部ダウンローダーとして使用（既定: `off`）
- `YTDLP_ARIA2_CONNECTIONS`：aria2c の 1 ファイルあたりの接続数（既定: `8`）
- `YTDLP_PLAYER_CLIENT`：優先するプレイヤークライアント（カンマ区切り可。通常は未設定）
- `YTDLP_FALLBACK_CLIENTS`：BOT 判定時に自動で試すクライアント（既定: `web_embedded,mweb,web_safari`）
- `YTDLP_MAX_CLIENT_ATTEMPTS`：クライアント試行の最大数（既定: `4`）
- `DIAGNOSTICS_TOKEN`：設定すると `/api/diagnostics` に `?token=...` が必要になります
- `YTDLP_POT_PROVIDER`：PO Token プロバイダ（既定: `auto`。`off` で無効化）
- `BGUTIL_SERVER_HOME`：bgutil 生成スクリプトのフォルダ（既定: `/opt/bgutil-ytdlp-pot-provider/server`、Docker イメージ同梱済み）
- `BGUTIL_HTTP_URL`：bgutil HTTP サーバーの URL（任意。通常は未設定）

例（Linux/macOS）:

```bash
export PORT=8000
export MAX_JOBS=2
python app.py
```

例（Windows PowerShell）:

```powershell
$env:PORT="8000"
$env:MAX_JOBS="2"
python app.py
```

## ダウンロードを速くする

1. **先に「プレビュー」を押してから開始**してください。取得済みの動画情報をダウンロードに再利用するため、開始までの待ち時間が短くなります（既定で 10 分間キャッシュ）。
2. 分割配信動画では `YTDLP_CONCURRENT_FRAGMENTS`（既定: `4`）で並列数を増やせます。
3. 単一接続が著しく制限されている環境では、aria2c を試せます。

```text
YTDLP_EXTERNAL_DOWNLOADER=aria2
YTDLP_ARIA2_CONNECTIONS=8
```

> aria2c は接続オーバーヘッドが大きいため、小さいファイルでは内部ダウンローダーより遅くなることがあります。通常は `off`（既定）のままで問題ありません。Docker イメージには aria2c を同梱済みです。

Render の無料プランは CPU 0.1 / メモリ 512 MB です。同時ダウンロードを増やすより、`MAX_JOBS=1` にして 1 本ずつ処理する方が安定して速い場合があります。

## 画質・音質・字幕

画面上部で保存形式を選ぶと、選べるオプションが切り替わります。

- **MP4**：360p / 720p / 1080p から選択（既定: 1080p）。動画に無い解像度は自動的に下げられます。
- **MP3**：128 / 192 / 320kbps から選択（既定: 192kbps）。
- **日本語字幕を埋め込む**（MP4 のみ）：`ja` → `ja-orig` → `en` の順で字幕を探し、MP4 にソフト字幕として埋め込みます。焼き込み（再エンコード）は行わないため、無料プランでも数秒で完了します。字幕が無い動画では「字幕は見つかりませんでした」と表示されます。
- **MP3 のメタデータ**：タイトル・投稿者・サムネイル（カバー画像）を自動で書き込みます。

字幕の埋め込みは MP4 のコンテナに直接格納するため、対応プレイヤー（VLC / mpv / 一部のスマホアプリ）で字幕を切り替えられます。ブラウザ標準プレイヤーでは表示されない場合があります。

## Docker での起動手順

1. イメージをビルドします。

```bash
docker build -t ytdl-app .
```

2. コンテナを起動します（Cookie を使う場合はマウント）。

```bash
docker run --rm -p 8000:8000 \
  -e PORT=8000 \
  -e MAX_JOBS=2 \
  -e COOKIES_PATH=/app/cookies.txt \
  -v /absolute/path/to/cookies.txt:/app/cookies.txt:ro \
  ytdl-app
```

Cookie を使わない場合:

```bash
docker run --rm -p 8000:8000 -e PORT=8000 -e MAX_JOBS=2 ytdl-app
```

3. ブラウザで以下にアクセスします。

- http://localhost:8000

## Render へかんたんデプロイ（推奨）

このプロジェクトは `render.yaml` 対応の Blueprint です。GitHub に置けば、あとは Render 側で「Apply」を押すだけで Docker サービスが作成されます。

### いちばん簡単な方法（スクリプト）

Windows PowerShell で、このフォルダを開いて実行します。

```powershell
.\deploy-render.ps1 -RepoUrl https://github.com/USER/REPO.git
```

このスクリプトが以下を自動で行います。

1. `git init` / コミット（未コミット分がある場合）
2. `origin` の設定と `git push`
3. Render の Blueprint 画面（`https://render.com/deploy?repo=...`）をブラウザで開く

GitHub の空リポジトリを先に1つ作っておき、その URL を `-RepoUrl` に渡してください。Cookie は `.gitignore` 済みなので push されません。

### 手動で行う場合

1. このプロジェクトを GitHub に push します。
2. 次の URL の `USER/REPO` を自分のリポジトリに置き換えて開きます。

```text
https://render.com/deploy?repo=https://github.com/USER/REPO
```

3. Render にサインインし、`render.yaml` の内容を確認して「Apply」を押します。
4. デプロイ完了後、Render が割り当てた URL にアクセスします。

### 自動作成される設定（`render.yaml`）

- `runtime: docker`
- `plan: free`
- `healthCheckPath: /health`
- `autoDeploy: true`（GitHub へ push すると自動再デプロイ）
- `COOKIES_PATH=/etc/secrets/cookies.txt`
- `MAX_JOBS=2`、`MAX_DURATION_SECONDS=7200`、`RATE_LIMIT_MAX_REQUESTS=10`

### デプロイ後の Cookie 設定（任意）

1. Render ダッシュボードで該当サービスを開きます。
2. 「Environment」→「Secret Files」を開きます。
3. ファイル名 `cookies.txt`、マウント先 `/etc/secrets/cookies.txt` でアップロードします（`render.yaml` の `COOKIES_PATH` と一致）。
4. サービスを再デプロイします。

Secret File を置かなければ Cookie なしで動作します。`app.py` はパスにファイルが存在する場合だけ `cookiefile` を渡します。

※ Free プランではメモリやCPUが限られ、長時間・高負荷の動画では失敗する場合があります。また、Free プランは一定時間アクセスがないとスリープします。


## Cookie を後から追加する手順（任意）

このアプリは Cookie を必須にしていませんが、ログイン確認や年齢制限などで失敗する場合に備えて、後から Cookie ファイルを追加できるようになっています。

### 仕組み

- 環境変数 `COOKIES_PATH` に指定されたパスにファイルが存在する場合のみ、`yt-dlp` の `cookiefile` オプションに渡します。
- ファイルが存在しない場合は Cookie なしで動作します。
- Render の Secret File は**読み取り専用**のため、アプリがジョブディレクトリ（または一時ディレクトリ）へコピーしてから `yt-dlp` に渡します。`yt-dlp` が Cookie を書き戻しても `Read-only file system` エラーになりません。

### 手順（例）

1. ブラウザから YouTube 用の `cookies.txt` をエクスポートします（Netscape 形式）。
2. サーバー上の任意の場所に配置します（例: `/etc/secrets/cookies.txt`）。
3. 環境変数 `COOKIES_PATH` をそのパスに設定します。

例（ローカル）:

```bash
export COOKIES_PATH=/path/to/cookies.txt
python app.py
```

例（Docker）:

```bash
docker run --rm -p 8000:8000 \
  -e PORT=8000 \
  -e COOKIES_PATH=/app/cookies.txt \
  -v /absolute/path/to/cookies.txt:/app/cookies.txt:ro \
  ytdl-app
```

例（Render）:

- `render.yaml` では `COOKIES_PATH=/etc/secrets/cookies.txt` を設定済みです。
- Render の Secret Files 機能で `cookies.txt` を `/etc/secrets/cookies.txt` として配置してください。

### BOT 確認（Sign in to confirm you're not a bot）が続く場合

Render の Logs で Cookie の状態を確認します。

```text
[cookies] using cookie file: /etc/secrets/cookies.txt (login cookies: yes)
[cookies] using cookie file: /etc/secrets/cookies.txt (login cookies: NO)
[cookies] cookie file not found (COOKIES_PATH=...)
```

- `login cookies: yes`：ログイン済み Cookie が入っています
- `login cookies: NO`：**ゲスト用 Cookie しか入っていません。これでは BOT を回避できません**
- `not found`：Secret Files のファイル名と `COOKIES_PATH` を確認して再デプロイします

#### `login cookies: NO` の場合（重要）

YouTube に**ログインした状態**で `cookies.txt` を再エクスポートしてください。

1. ブラウザのプライベートウィンドウで YouTube にログインします
2. 動画を 1 本再生してから、Cookie エクスポート拡張機能で `youtube.com` の Cookie を保存します
3. 保存したファイルをメモ帳で開き、`LOGIN_INFO` と `SAPISID` が含まれていることを確認します
4. Render の **Secret Files → cookies.txt** を新しい内容に差し替えます
5. 環境変数 `YTDLP_PLAYER_CLIENT` は**削除**してください（ログイン Cookie がある場合、yt-dlp が認証用クライアントを自動選択します）

> `VISITOR_INFO1_LIVE` / `YSC` / `PREF` などだけのファイルは「未ログイン」の Cookie です。BOT 回避には使えません。

#### `login cookies: yes` でも BOT になる場合

Render の IP が YouTube に BOT 扱いされています。Dockerfile には JS チャレンジ用の **Deno**、`requirements.txt` には **yt-dlp-ejs** を同梱済みです。

アプリは BOT 判定・403・形式取得失敗を検知すると、次の順でクライアントを自動的に切り替えます（`YTDLP_FALLBACK_CLIENTS` で変更可能）。

```text
設定した YTDLP_PLAYER_CLIENT（あれば）
→ yt-dlp の既定
→ web_embedded → mweb → web_safari
```

まず Render の **Environment** から `YTDLP_PLAYER_CLIENT` を削除して再デプロイしてください。それでも改善しない場合は、`YTDLP_PLAYER_CLIENT=web_embedded` を設定して試します。

現在の設定・Cookie 状態は次の API で確認できます（秘密情報は返しません）。

```text
https://あなたのサービス.onrender.com/api/diagnostics
```

`DIAGNOSTICS_TOKEN` を設定した場合は `?token=...` を付けます。

> `android_vr` / `visionos` は Cookie 非対応のため、ログイン Cookie があると yt-dlp が自動的にスキップします。`web_safari` / `web_embedded` / `mweb` は環境によって再生可能なフォーマットが返らないことがあります。

それでも解決しない場合は、住宅用プロキシ（`YTDLP_PROXY`）またはローカル実行が必要です。

> **PO Token プロバイダについて**: データセンター IP からは、PO Token が無いと形式が返らない／403 になることがあります。本アプリは `bgutil-ytdlp-pot-provider`（プラグイン）と生成スクリプト（Dockerfile で `/opt/bgutil-ytdlp-pot-provider` に同梱）を同梱し、Deno 経由でオンデマンドにトークンを生成します（常駐サーバーは起動しません）。`/api/diagnostics` の `pot_provider` でプラグインとスクリプトの有無を確認できます。無効化する場合は `YTDLP_POT_PROVIDER=off`、スクリプトの場所を変える場合は `BGUTIL_SERVER_HOME`、別途 HTTP サーバーを立てる場合は `BGUTIL_HTTP_URL` を設定してください。ローカル実行でも、スクリプトを `~/bgutil-ytdlp-pot-provider/server` に置けば自動で使われます（無い場合は従来どおり動作します）。

### 「The page needs to be reloaded.」と出る場合

`YTDLP_PLAYER_CLIENT=tv` など、TVHTML5 系のクライアントで起こる既知の問題です。`tv` は YouTube の JS 署名検証に失敗し、このエラーになります。

- 環境変数 `YTDLP_PLAYER_CLIENT` を**削除**して再デプロイしてください。
- アプリはこのエラーを検知すると、自動的にデフォルトのクライアント（`tv_samsung` など）で再試行します。
- JS チャレンジは Dockerfile の **Deno** と `requirements.txt` の **yt-dlp-ejs** が処理します。

### 「Failed to extract any player response」と出る場合

このエラーは「プレイヤー応答が 1 つも取得できなかった」ことを意味します。原因は主に 2 つです。

#### 原因 1: Cookie 非対応のクライアントを指定している

`android_vr` / `visionos` / `android` / `ios` / `ios_producer` / `tv_simply` は Cookie 非対応です。ログイン Cookie があると yt-dlp がこれらを除外するため、クライアントが 0 個になり、このエラーになります。

- 環境変数 `YTDLP_PLAYER_CLIENT` を**削除**して再デプロイしてください。
- アプリ側でも、ログイン Cookie がある場合はこれらのクライアント指定を自動的に無視します。

#### 原因 2: Render の IP が YouTube にブロックされている

原因 1 を解消しても同じエラーになる場合は、YouTube がすべてのプレイヤー API リクエストを拒否しています（403 など）。Cookie の問題ではなく、**Render の IP がブロック**されています。

- 環境変数 `YTDLP_PROXY` に住宅用プロキシを設定して再デプロイします。

```text
Key:   YTDLP_PROXY
Value: http://ユーザー名:パスワード@プロキシのホスト:ポート
```

プロキシは動画の通信量を消費するため、従量課金の住宅用プロキシでは費用に注意してください。プロキシを用意できない場合は、自宅 PC でのローカル実行が確実です。

### 「指定された形式が利用できませんでした」と出る場合

- 環境変数 `YTDLP_PLAYER_CLIENT` が設定されている場合は削除して再デプロイしてください（アプリ側でも、形式が取れない場合はデフォルトで自動再試行します）。
- アプリは PO Token が無くても取得できる形式を `missing_pot` として一覧に含めます。PO Token プロバイダ（bgutil）も同梱済みで、必要なクライアントには自動でトークンを供給します。それでも 403 になる場合は、プロキシが必要です。
- 時間をおいて再試行するか、別の動画でお試しください。

それでも解決しない場合は、Render のデータセンター IP が原因のため、ローカル実行・プロキシなどの代替が必要です。

## API

- `POST /api/preview`
  - リクエスト: `{"url":"https://..."}`
  - レスポンス例: `{"ok":true,"title":"...","duration_text":"12:34","thumbnail":"...","video_id":"...","max_height":1080,"subtitles_available":true,"warning":null}`

- `POST /api/download`
  - リクエスト: `{"url":"https://...","mode":"mp4","height":"1080","audio_bitrate":"192","subtitles":false}`
  - `mode` は `mp4` / `mp3`。MP4 は `height`（`360` / `720` / `1080`）、MP3 は `audio_bitrate`（`128` / `192` / `320`）を指定します。`subtitles` は MP4 のときのみ有効です。
  - レスポンス: `{"job_id":"..."}`
  - 同時実行数超過時やレート制限時: `429`

- `GET /api/status/<job_id>`
  - レスポンス例: `{"status":"running","percent":42.3,"stage":"downloading","title":"...","msg":"...","mode":"mp4","height":"1080","audio_bitrate":"192","subtitles":false,"duration_text":"12:34","thumbnail":"..."}`

- `POST /api/cancel/<job_id>`
  - 実行中ジョブのキャンセルを要求します

- `GET /api/file/<job_id>`
  - 完了時にファイル（MP4/MP3）を返します

- `GET /api/thumbnail?url=https://i.ytimg.com/...&v=<video_id>`
  - サムネイル画像をサーバー経由でダウンロードします（`*.ytimg.com` / `*.ggpht.com` / `*.googleusercontent.com` の HTTPS のみ許可）

- `GET /health`
  - 死活監視用。`{"ok":true}` を返します

- `GET /api/diagnostics`
  - yt-dlp / yt-dlp-ejs のバージョン、Deno の有無、Cookie のログイン状態、クライアント試行順、プロキシ設定（マスク済み）を返します。`DIAGNOSTICS_TOKEN` を設定した場合は `?token=...` が必要です

## 注意事項

- YouTube の利用規約・著作権法・関連法令を守って利用してください。
- 私的利用の範囲や権利者の許諾など、必要な条件を確認してください。
- 本アプリはエラー時にジョブ状態を `error` にしてメッセージを返します（詳細は画面と API レスポンスを確認してください）。
- `cookies.txt` にはログイン情報や端末識別情報が含まれるため、リポジトリにコミットしないでください（`.gitignore` 済み）。
