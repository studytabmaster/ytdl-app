# YouTube ダウンローダー（Flask + yt-dlp）

YouTube の URL を入力すると、サーバー側で `yt-dlp` を使ってダウンロードし、`ffmpeg` で処理して MP4（動画）または MP3（音声のみ）として保存・ダウンロードできる Web アプリです。

## 機能

- YouTube URL から MP4 をダウンロード（1080p 以下に制限）
- 音声のみ（MP3）ダウンロードに対応
- URL 正規化（`youtu.be` / `shorts` / `watch?v=` などを整理）と YouTube ドメイン制限
- 事前プレビュー（タイトル・長さ・サムネイル・推定サイズ）
- ジョブ ID を発行して非同期処理（ポーリングで進捗表示）
- `yt-dlp` の `progress_hooks` から進捗率（0-100）を取得
- キャンセル対応
- 同時実行数を `MAX_JOBS`（既定: 2）で制御（超過時は 429）
- IP 単位の簡易レート制限（既定: 10回/時間）
- 長すぎる動画を拒否（既定: 2時間超）
- ダウンロードファイルは `downloads/<job_id>/` に保存
- 1時間以上経過したジョブ/ファイルをバックグラウンドで自動削除
- Cookie は未対応（ただし `COOKIES_PATH` にファイルがある場合のみ `cookiefile` として渡す実装あり）

## 必要要件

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
- `MAX_JOBS`：同時実行ジョブ数の上限（既定: `2`）
- `COOKIES_PATH`：Cookie ファイルのパス（ファイルが存在する場合のみ使用）
- `MAX_DURATION_SECONDS`：許可する最大動画長（秒、既定: `7200`）
- `RATE_LIMIT_MAX_REQUESTS`：IPごとの許可リクエスト数（既定: `10`）
- `RATE_LIMIT_WINDOW_SECONDS`：レート制限の時間窓（秒、既定: `3600`）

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
- `healthCheckPath: /`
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

## API

- `POST /api/preview`
  - リクエスト: `{"url":"https://..."}`
  - レスポンス例: `{"ok":true,"title":"...","duration_text":"12:34","thumbnail":"...","warning":null}`

- `POST /api/download`
  - リクエスト: `{"url":"https://...","mode":"mp4"}`（`mode` は `mp4` または `mp3`）
  - レスポンス: `{"job_id":"..."}`
  - 同時実行数超過時やレート制限時: `429`

- `GET /api/status/<job_id>`
  - レスポンス例: `{"status":"running","percent":42.3,"stage":"downloading","title":"...","msg":"...","mode":"mp4","duration_text":"12:34","thumbnail":"..."}`

- `POST /api/cancel/<job_id>`
  - 実行中ジョブのキャンセルを要求します

- `GET /api/file/<job_id>`
  - 完了時にファイル（MP4/MP3）を返します

## 注意事項

- YouTube の利用規約・著作権法・関連法令を守って利用してください。
- 私的利用の範囲や権利者の許諾など、必要な条件を確認してください。
- 本アプリはエラー時にジョブ状態を `error` にしてメッセージを返します（詳細は画面と API レスポンスを確認してください）。
- `cookies.txt` にはログイン情報や端末識別情報が含まれるため、リポジトリにコミットしないでください（`.gitignore` 済み）。
