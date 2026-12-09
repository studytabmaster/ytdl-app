$ErrorActionPreference = "Stop"

# Writes the project files and creates ytdl.zip in the current directory.
# Run from an empty directory.

New-Item -ItemType Directory -Force -Path "templates" | Out-Null

function Write-Utf8NoBom([string]$Path, [string]$Content) {
  $dir = Split-Path -Parent $Path
  if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $utf8 = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($Path, $Content, $utf8)
}

$appPy = @'
import glob
import ipaddress
import os
import re
import shutil
import threading
import time
import traceback
import uuid
from collections import defaultdict, deque
from urllib.parse import parse_qs, urlparse

from flask import Flask, jsonify, render_template, request, send_file

import yt_dlp
from yt_dlp.utils import DownloadCancelled

app = Flask(__name__)

DOWNLOAD_ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "downloads")
JOB_TTL_SECONDS = 3600
MAX_JOBS = int(os.environ.get("MAX_JOBS", "2"))
MAX_DURATION_SECONDS = int(os.environ.get("MAX_DURATION_SECONDS", "7200"))  # 2 hours
RATE_LIMIT_MAX_REQUESTS = int(os.environ.get("RATE_LIMIT_MAX_REQUESTS", "10"))
RATE_LIMIT_WINDOW_SECONDS = int(os.environ.get("RATE_LIMIT_WINDOW_SECONDS", "3600"))
JOB_ID_RE = re.compile(r"^[a-f0-9]{32}$")
ALLOWED_HOSTS = {
    "youtube.com",
    "www.youtube.com",
    "m.youtube.com",
    "music.youtube.com",
    "youtu.be",
    "www.youtu.be",
}

jobs = {}
jobs_lock = threading.Lock()
rate_limit_hits = defaultdict(deque)
rate_limit_lock = threading.Lock()
_cleanup_started = False
_cleanup_lock = threading.Lock()


def now_ts() -> float:
    return time.time()


def is_valid_job_id(job_id: str) -> bool:
    return bool(JOB_ID_RE.fullmatch(job_id or ""))


def get_client_ip() -> str:
    forwarded = (request.headers.get("X-Forwarded-For") or "").strip()
    if forwarded:
        # Use the first IP in X-Forwarded-For
        candidate = forwarded.split(",")[0].strip()
    else:
        candidate = (request.remote_addr or "unknown").strip()

    # Basic sanitation; fall back to raw value if parsing fails
    try:
        ipaddress.ip_address(candidate)
        return candidate
    except ValueError:
        return candidate or "unknown"


def check_rate_limit(ip: str) -> tuple[bool, int]:
    """Returns (allowed, retry_after_seconds)."""
    window = RATE_LIMIT_WINDOW_SECONDS
    limit = RATE_LIMIT_MAX_REQUESTS
    now = now_ts()
    with rate_limit_lock:
        q = rate_limit_hits[ip]
        cutoff = now - window
        while q and q[0] < cutoff:
            q.popleft()
        if len(q) >= limit:
            retry_after = max(1, int(window - (now - q[0])))
            return False, retry_after
        q.append(now)
        return True, 0


def normalize_youtube_url(url: str) -> str:
    """Normalize YouTube URLs to https://www.youtube.com/watch?v=ID when possible.
    Also restricts host to YouTube domains as an SSRF mitigation.
    Raises ValueError for invalid/unsupported URLs.
    """
    raw = (url or "").strip()
    if not raw:
        raise ValueError("URL を入力してください。")

    parsed = urlparse(raw)
    if parsed.scheme not in ("http", "https"):
        raise ValueError("URL は http:// または https:// で始めてください。")

    host = (parsed.hostname or "").lower()
    if host not in ALLOWED_HOSTS:
        raise ValueError("YouTube の URL（youtube.com / youtu.be）のみ対応しています。")

    path = parsed.path or ""
    query = parse_qs(parsed.query)

    video_id = None

    # youtu.be/<id>
    if host in ("youtu.be", "www.youtu.be"):
        parts = [p for p in path.split("/") if p]
        if parts:
            video_id = parts[0]

    # /watch?v=<id>
    if video_id is None and path == "/watch":
        video_id = (query.get("v") or [None])[0]

    # /shorts/<id>, /embed/<id>, /live/<id>
    if video_id is None:
        m = re.match(r"^/(shorts|embed|live)/([^/?#]+)", path)
        if m:
            video_id = m.group(2)

    if video_id:
        video_id = video_id.strip()
        if not re.fullmatch(r"[A-Za-z0-9_-]{6,20}", video_id):
            raise ValueError("動画IDをURLから解析できませんでした。YouTubeの動画URLを確認してください。")
        return f"https://www.youtube.com/watch?v={video_id}"

    # Fallback: allow other YouTube URLs but keep them on YouTube host only.
    # (This is conservative; most cases are normalized above.)
    return raw


def friendly_error_message(exc: Exception) -> str:
    msg = str(exc).strip() or exc.__class__.__name__
    low = msg.lower()

    if isinstance(exc, DownloadCancelled) or "cancelled" in low or "キャンセル" in msg:
        return "キャンセルされました。"

    patterns = [
        ("sign in to confirm", "YouTube側の確認が必要です。Cookie（cookies.txt）を更新すると解決する場合があります。"),
        ("confirm you’re not a bot", "YouTube側のボット確認が必要です。Cookie（cookies.txt）を更新すると解決する場合があります。"),
        ("private video", "この動画は非公開です。"),
        ("video unavailable", "動画が見つからないか、利用できません。"),
        ("this video is unavailable", "動画が見つからないか、利用できません。"),
        ("members-only", "メンバー限定動画のためダウンロードできません。"),
        ("join this channel", "メンバー限定動画のためダウンロードできません。"),
        ("premium", "プレミアム限定コンテンツのためダウンロードできません。"),
        ("age-restricted", "年齢制限付き動画のためダウンロードできません。Cookie の設定が必要な場合があります。"),
        ("copyright", "著作権上の理由により利用できない動画です。"),
        ("removed by the uploader", "投稿者により削除された動画です。"),
        ("account associated with this video has been terminated", "この動画のアカウントは停止されています。"),
        ("requested format is not available", "指定された形式が利用できませんでした。別の動画でお試しください。"),
        ("http error 429", "YouTube から制限されています（429）。時間をおいて再試行してください。"),
        ("too many requests", "リクエストが多すぎます。時間をおいて再試行してください。"),
        ("network is unreachable", "ネットワークエラーが発生しました。"),
        ("timed out", "通信がタイムアウトしました。時間をおいて再試行してください。"),
        ("unable to download webpage", "動画ページを取得できませんでした。URL を確認してください。"),
        ("unsupported url", "対応していないURLです。YouTubeの動画URLを入力してください。"),
        ("no video formats found", "利用可能な動画形式が見つかりませんでした。"),
    ]

    for needle, friendly in patterns:
        if needle in low:
            return friendly

    # 長すぎる内部エラーは少し抑える
    if len(msg) > 500:
        msg = msg[:500] + "..."
    return f"ダウンロードに失敗しました: {msg}"


def format_duration(seconds: int | float | None) -> str:
    if seconds is None:
        return "-"
    try:
        total = int(seconds)
    except (TypeError, ValueError):
        return "-"
    if total < 0:
        return "-"
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    if h > 0:
        return f"{h}:{m:02d}:{s:02d}"
    return f"{m}:{s:02d}"


def get_cookies_opts() -> dict:
    cookies_path = os.environ.get("COOKIES_PATH")
    if cookies_path and os.path.isfile(cookies_path):
        return {"cookiefile": cookies_path}
    return {}


def get_active_job_count() -> int:
    with jobs_lock:
        return sum(1 for job in jobs.values() if job["status"] in ("queued", "running"))


def make_progress_hook(job_id: str):
    def hook(data: dict) -> None:
        with jobs_lock:
            job = jobs.get(job_id)
            if not job:
                return
            if job.get("cancel_requested"):
                raise DownloadCancelled("ユーザーによりキャンセルされました。")

            info = data.get("info_dict") or {}
            title = info.get("title")
            if title and not job.get("title"):
                job["title"] = title

            status = data.get("status")
            if status == "downloading":
                total = data.get("total_bytes") or data.get("total_bytes_estimate") or 0
                downloaded = data.get("downloaded_bytes") or 0
                percent = 0.0
                if total:
                    percent = (downloaded / total) * 100
                percent = max(0.0, min(100.0, percent))
                job["percent"] = round(percent, 1)
                job["stage"] = "downloading"

                speed = (data.get("_speed_str") or "").strip()
                eta = (data.get("_eta_str") or "").strip()
                parts = []
                if speed:
                    parts.append(f"速度 {speed}")
                if eta:
                    parts.append(f"残り {eta}")
                job["msg"] = " / ".join(parts) if parts else "ダウンロード中..."

            elif status == "finished":
                job["percent"] = 100.0
                job["stage"] = "processing"
                job["msg"] = "ダウンロード完了。ffmpeg で処理中..."

    return hook


def make_postprocessor_hook(job_id: str):
    def hook(data: dict) -> None:
        with jobs_lock:
            job = jobs.get(job_id)
            if not job:
                return
            if job.get("cancel_requested"):
                raise DownloadCancelled("ユーザーによりキャンセルされました。")

            status = data.get("status")
            postprocessor = data.get("postprocessor") or "postprocessor"
            if status == "started":
                job["stage"] = "processing"
                job["msg"] = f"後処理中: {postprocessor}"
            elif status == "finished":
                job["stage"] = "processing"
                job["msg"] = f"後処理完了: {postprocessor}"

    return hook


def find_downloaded_file(job_dir: str, prepared_filename: str | None, preferred_ext: str) -> str | None:
    candidates = []

    if prepared_filename:
        candidates.append(prepared_filename)
        base, _ = os.path.splitext(prepared_filename)
        candidates.append(base + "." + preferred_ext)
        if preferred_ext == "mp4":
            candidates.extend([base + ".mkv", base + ".webm"])
        if preferred_ext == "mp3":
            candidates.extend([base + ".m4a", base + ".webm", base + ".opus"])

    for path in candidates:
        if path and os.path.isfile(path):
            return path

    files = [path for path in glob.glob(os.path.join(job_dir, "*")) if os.path.isfile(path)]
    if not files:
        return None

    preferred = [path for path in files if path.lower().endswith("." + preferred_ext.lower())]
    if preferred:
        return max(preferred, key=os.path.getsize)

    return max(files, key=os.path.getsize)


def build_ydl_opts(job_id: str, mode: str, job_dir: str) -> dict:
    # restrictfilenames を有効化し、タイトルは 120 文字で切る
    outtmpl = os.path.join(job_dir, "%(title).120s [%(id)s].%(ext)s")
    opts = {
        "outtmpl": outtmpl,
        "restrictfilenames": True,
        "noplaylist": True,
        "windowsfilenames": True,
        "quiet": True,
        "no_warnings": True,
        "progress_hooks": [make_progress_hook(job_id)],
        "postprocessor_hooks": [make_postprocessor_hook(job_id)],
        "concurrent_fragment_downloads": 1,
    }

    if mode == "mp3":
        opts.update(
            {
                "format": "bestaudio/best",
                "final_ext": "mp3",
                "postprocessors": [
                    {
                        "key": "FFmpegExtractAudio",
                        "preferredcodec": "mp3",
                        "preferredquality": "192",
                    }
                ],
            }
        )
    else:
        opts.update(
            {
                "format": "bv*[height<=1080]+ba/b[height<=1080]",
                "merge_output_format": "mp4",
                "final_ext": "mp4",
            }
        )

    opts.update(get_cookies_opts())
    return opts


def fetch_preview_info(url: str) -> dict:
    ydl_opts = {
        "quiet": True,
        "no_warnings": True,
        "noplaylist": True,
        "skip_download": True,
    }
    ydl_opts.update(get_cookies_opts())
    with yt_dlp.YoutubeDL(ydl_opts) as ydl:
        info = ydl.extract_info(url, download=False)
    if not info:
        raise RuntimeError("動画情報を取得できませんでした。")

    duration = info.get("duration")
    return {
        "title": info.get("title") or "",
        "duration": duration,
        "duration_text": format_duration(duration),
        "thumbnail": info.get("thumbnail") or "",
        "webpage_url": info.get("webpage_url") or url,
        "uploader": info.get("uploader") or info.get("channel") or "",
        "filesize_approx": info.get("filesize_approx"),
        "is_live": bool(info.get("is_live")),
    }


def run_download(job_id: str, url: str, mode: str) -> None:
    job_dir = os.path.join(DOWNLOAD_ROOT, job_id)
    os.makedirs(job_dir, exist_ok=True)

    with jobs_lock:
        job = jobs.get(job_id)
        if not job:
            return
        job["status"] = "running"
        job["stage"] = "preparing"
        job["msg"] = "動画情報を確認しています..."

    try:
        with jobs_lock:
            job = jobs.get(job_id)
            if job and job.get("cancel_requested"):
                raise DownloadCancelled("ユーザーによりキャンセルされました。")

        # 事前に情報取得して、尺制限や基本情報を確認する
        preview = fetch_preview_info(url)
        duration = preview.get("duration")
        if duration and duration > MAX_DURATION_SECONDS:
            limit_min = MAX_DURATION_SECONDS // 60
            actual = format_duration(duration)
            raise ValueError(f"動画が長すぎます（{actual}）。このサーバーでは {limit_min} 分以内の動画のみ対応しています。")

        if preview.get("is_live"):
            raise ValueError("ライブ配信中の動画はダウンロードできません。")

        with jobs_lock:
            job = jobs.get(job_id)
            if not job:
                return
            if job.get("cancel_requested"):
                raise DownloadCancelled("ユーザーによりキャンセルされました。")
            if preview.get("title"):
                job["title"] = preview["title"]
            job["duration_text"] = preview.get("duration_text") or "-"
            job["thumbnail"] = preview.get("thumbnail") or ""
            job["msg"] = "ダウンロードを開始しています..."

        ydl_opts = build_ydl_opts(job_id, mode, job_dir)
        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            with jobs_lock:
                job = jobs.get(job_id)
                if job and job.get("cancel_requested"):
                    raise DownloadCancelled("ユーザーによりキャンセルされました。")
            info = ydl.extract_info(url, download=True)
            if not info:
                raise RuntimeError("動画情報を取得できませんでした。")

            title = info.get("title") or preview.get("title") or ""
            prepared_filename = ydl.prepare_filename(info)
            preferred_ext = "mp3" if mode == "mp3" else "mp4"
            final_path = find_downloaded_file(job_dir, prepared_filename, preferred_ext)

        if not final_path or not os.path.exists(final_path):
            raise RuntimeError("ダウンロード後のファイルが見つかりませんでした。")

        with jobs_lock:
            job = jobs.get(job_id)
            if not job:
                return
            if job.get("cancel_requested"):
                # キャンセルが後から立った場合は成果物を残さない
                job["status"] = "cancelled"
                job["stage"] = "cancelled"
                job["msg"] = "キャンセルされました。"
                job["filepath"] = None
                job["filename"] = None
            else:
                job["status"] = "done"
                job["percent"] = 100.0
                job["stage"] = "done"
                job["title"] = title or os.path.splitext(os.path.basename(final_path))[0]
                job["msg"] = "完了しました。"
                job["filename"] = os.path.basename(final_path)
                job["filepath"] = final_path

        # キャンセル済みならファイルを掃除
        with jobs_lock:
            job = jobs.get(job_id)
            cancelled = bool(job and job.get("status") == "cancelled")
        if cancelled and os.path.isdir(job_dir):
            shutil.rmtree(job_dir, ignore_errors=True)

    except Exception as exc:
        traceback.print_exc()
        is_cancel = isinstance(exc, DownloadCancelled) or "キャンセル" in str(exc)
        message = "キャンセルされました。" if is_cancel else friendly_error_message(exc)
        with jobs_lock:
            job = jobs.get(job_id)
            if not job:
                return
            job["status"] = "cancelled" if is_cancel else "error"
            job["stage"] = "cancelled" if is_cancel else "error"
            job["msg"] = message
            if job.get("percent") is None:
                job["percent"] = 0
            job["filepath"] = None
            job["filename"] = None
        # 失敗/キャンセル時は作業ディレクトリを掃除
        if os.path.isdir(job_dir):
            shutil.rmtree(job_dir, ignore_errors=True)


def cleanup_worker() -> None:
    while True:
        try:
            cutoff = now_ts() - JOB_TTL_SECONDS

            with jobs_lock:
                expired_ids = [
                    job_id
                    for job_id, job in jobs.items()
                    if job.get("created_at", 0) < cutoff
                ]

            for job_id in expired_ids:
                job_dir = os.path.join(DOWNLOAD_ROOT, job_id)
                if os.path.isdir(job_dir):
                    shutil.rmtree(job_dir, ignore_errors=True)
                with jobs_lock:
                    jobs.pop(job_id, None)

            if os.path.isdir(DOWNLOAD_ROOT):
                for name in os.listdir(DOWNLOAD_ROOT):
                    path = os.path.join(DOWNLOAD_ROOT, name)
                    if not os.path.isdir(path):
                        continue
                    try:
                        mtime = os.path.getmtime(path)
                    except OSError:
                        continue
                    if mtime < cutoff:
                        shutil.rmtree(path, ignore_errors=True)
                        # 対応するジョブが残っていれば削除
                        if is_valid_job_id(name):
                            with jobs_lock:
                                jobs.pop(name, None)
        except Exception:
            traceback.print_exc()

        time.sleep(300)


def start_background_workers() -> None:
    global _cleanup_started
    with _cleanup_lock:
        if _cleanup_started:
            return
        _cleanup_started = True

    os.makedirs(DOWNLOAD_ROOT, exist_ok=True)
    thread = threading.Thread(target=cleanup_worker, daemon=True, name="cleanup-worker")
    thread.start()


@app.get("/")
def index():
    return render_template("index.html")


@app.post("/api/preview")
def api_preview():
    ip = get_client_ip()
    allowed, retry_after = check_rate_limit(ip)
    if not allowed:
        return jsonify({"error": f"リクエストが多すぎます。{retry_after}秒ほど待ってから再試行してください。"}), 429

    data = request.get_json(silent=True) or {}
    raw_url = (data.get("url") or "").strip()
    try:
        url = normalize_youtube_url(raw_url)
    except ValueError as e:
        return jsonify({"error": str(e)}), 400

    try:
        info = fetch_preview_info(url)
        duration = info.get("duration")
        warning = None
        if duration and duration > MAX_DURATION_SECONDS:
            warning = f"動画が長いためダウンロードできません（上限 {MAX_DURATION_SECONDS // 60} 分）。"
        elif duration and duration > 1800:
            warning = "30分を超える動画です。時間がかかる場合があります。"
        if info.get("is_live"):
            warning = "ライブ配信中の動画はダウンロードできません。"

        return jsonify(
            {
                "ok": True,
                "normalized_url": url,
                "title": info.get("title") or "",
                "duration": duration,
                "duration_text": info.get("duration_text") or "-",
                "thumbnail": info.get("thumbnail") or "",
                "uploader": info.get("uploader") or "",
                "filesize_approx": info.get("filesize_approx"),
                "warning": warning,
            }
        )
    except Exception as exc:
        traceback.print_exc()
        return jsonify({"error": friendly_error_message(exc)}), 400


@app.post("/api/download")
def api_download():
    ip = get_client_ip()
    allowed, retry_after = check_rate_limit(ip)
    if not allowed:
        return jsonify({"error": f"リクエストが多すぎます。{retry_after}秒ほど待ってから再試行してください。"}), 429

    data = request.get_json(silent=True) or {}
    raw_url = (data.get("url") or "").strip()
    mode = (data.get("mode") or "mp4").strip().lower()
    if mode not in ("mp4", "mp3"):
        return jsonify({"error": "mode は mp4 または mp3 を指定してください。"}), 400

    try:
        url = normalize_youtube_url(raw_url)
    except ValueError as e:
        return jsonify({"error": str(e)}), 400

    with jobs_lock:
        active = sum(1 for job in jobs.values() if job["status"] in ("queued", "running"))
        if active >= MAX_JOBS:
            return jsonify({"error": "同時実行数の上限に達しました。しばらくしてから再試行してください。"}), 429

        job_id = uuid.uuid4().hex
        jobs[job_id] = {
            "id": job_id,
            "url": url,
            "mode": mode,
            "status": "queued",
            "percent": 0,
            "stage": "queued",
            "title": "",
            "msg": "キューに追加しました。",
            "filename": None,
            "filepath": None,
            "created_at": now_ts(),
            "cancel_requested": False,
            "duration_text": "-",
            "thumbnail": "",
        }

    thread = threading.Thread(target=run_download, args=(job_id, url, mode), daemon=True)
    thread.start()
    return jsonify({"job_id": job_id})


@app.post("/api/cancel/<job_id>")
def api_cancel(job_id: str):
    if not is_valid_job_id(job_id):
        return jsonify({"error": "ジョブが見つかりません。"}), 404

    with jobs_lock:
        job = jobs.get(job_id)
        if not job:
            return jsonify({"error": "ジョブが見つかりません。"}), 404
        if job["status"] in ("done", "error", "cancelled"):
            return jsonify({"ok": True, "status": job["status"], "msg": "すでに終了しています。"})
        job["cancel_requested"] = True
        job["msg"] = "キャンセル要求を受け付けました。停止中..."
        # queued の場合はすぐ cancelled にする
        if job["status"] == "queued":
            job["status"] = "cancelled"
            job["stage"] = "cancelled"
            job["msg"] = "キャンセルされました。"

    return jsonify({"ok": True, "status": "cancelling"})


@app.get("/api/status/<job_id>")
def api_status(job_id: str):
    if not is_valid_job_id(job_id):
        return jsonify({"error": "ジョブが見つかりません。"}), 404

    with jobs_lock:
        job = jobs.get(job_id)
        if not job:
            return jsonify({"error": "ジョブが見つかりません。"}), 404

        return jsonify(
            {
                "status": job["status"],
                "percent": job["percent"],
                "stage": job["stage"],
                "title": job["title"],
                "msg": job["msg"],
                "mode": job.get("mode", "mp4"),
                "duration_text": job.get("duration_text", "-"),
                "thumbnail": job.get("thumbnail", ""),
            }
        )


@app.get("/api/file/<job_id>")
def api_file(job_id: str):
    if not is_valid_job_id(job_id):
        return jsonify({"error": "ジョブが見つかりません。"}), 404

    with jobs_lock:
        job = jobs.get(job_id)
        if not job:
            return jsonify({"error": "ジョブが見つかりません。"}), 404
        if job["status"] != "done" or not job.get("filepath"):
            return jsonify({"error": "ファイルはまだ準備できていません。"}), 400
        filepath = job["filepath"]
        filename = job.get("filename") or "download"

    if not os.path.isfile(filepath):
        return jsonify({"error": "ファイルが見つかりません。"}), 404

    return send_file(filepath, as_attachment=True, download_name=filename)


start_background_workers()


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8000"))
    app.run(host="0.0.0.0", port=port, threaded=True)
'@
Write-Utf8NoBom "app.py" $appPy

$indexHtml = @'
<!doctype html>
<html lang="ja">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>YouTube ダウンローダー</title>
  <style>
    :root {
      --bg: #0f172a;
      --bg2: #111827;
      --card: #1e293b;
      --card-border: #334155;
      --text: #e5e7eb;
      --muted: #94a3b8;
      --accent: #38bdf8;
      --accent-hover: #0ea5e9;
      --danger: #f87171;
      --success: #4ade80;
      --warn: #fbbf24;
      --bar-bg: #0b1220;
      --bar-fill: linear-gradient(90deg, #38bdf8, #22c55e);
      --input-bg: #0b1220;
      --shadow: rgba(0, 0, 0, 0.35);
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      min-height: 100vh;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Hiragino Sans", "Noto Sans JP", "Yu Gothic", sans-serif;
      color: var(--text);
      background:
        radial-gradient(circle at top, #1e3a5f 0%, transparent 35%),
        linear-gradient(180deg, var(--bg) 0%, #0b1020 100%);
      display: flex;
      align-items: center;
      justify-content: center;
      padding: 24px;
    }
    .container { width: 100%; max-width: 820px; }
    .card {
      background: rgba(30, 41, 59, 0.95);
      border: 1px solid var(--card-border);
      border-radius: 18px;
      padding: 28px;
      box-shadow: 0 20px 50px var(--shadow);
      backdrop-filter: blur(4px);
    }
    h1 { margin: 0 0 10px; font-size: 2rem; line-height: 1.2; text-align: center; }
    .subtitle { margin: 0 0 24px; color: var(--muted); text-align: center; line-height: 1.6; }
    .form-row { display: flex; gap: 12px; align-items: stretch; }
    .url-input {
      flex: 1; min-width: 0; padding: 14px 16px; border-radius: 10px;
      border: 1px solid #475569; background: var(--input-bg); color: var(--text);
      font-size: 1rem; outline: none; transition: border-color 0.2s, box-shadow 0.2s;
    }
    .url-input:focus { border-color: var(--accent); box-shadow: 0 0 0 3px rgba(56, 189, 248, 0.15); }
    .url-input::placeholder { color: #64748b; }
    .btn {
      padding: 14px 20px; border: none; border-radius: 10px; background: var(--accent);
      color: #082f49; font-size: 1rem; font-weight: 700; cursor: pointer;
      transition: background-color 0.2s, transform 0.05s, opacity 0.2s; white-space: nowrap;
    }
    .btn:hover:not(:disabled) { background: var(--accent-hover); }
    .btn:active:not(:disabled) { transform: translateY(1px); }
    .btn:disabled { opacity: 0.6; cursor: not-allowed; }
    .btn-secondary {
      background: transparent; color: var(--text); border: 1px solid #475569;
    }
    .btn-secondary:hover:not(:disabled) { background: rgba(255,255,255,0.06); }
    .btn-danger {
      background: #7f1d1d; color: #fecaca; border: 1px solid #991b1b;
    }
    .btn-danger:hover:not(:disabled) { background: #991b1b; }
    .options-row {
      margin-top: 14px; display: flex; gap: 16px; align-items: center; flex-wrap: wrap;
      color: var(--muted); font-size: 0.95rem;
    }
    .toggle {
      display: inline-flex; align-items: center; gap: 10px; cursor: pointer; user-select: none;
    }
    .toggle input { width: 18px; height: 18px; accent-color: var(--accent); cursor: pointer; }
    .help { margin-top: 10px; color: var(--muted); font-size: 0.9rem; line-height: 1.6; }
    .preview-panel {
      margin-top: 18px; padding: 14px; border-radius: 12px; background: rgba(15, 23, 42, 0.55);
      border: 1px solid #334155; display: none;
    }
    .preview-inner { display: flex; gap: 14px; align-items: flex-start; }
    .preview-thumb {
      width: 180px; max-width: 40%; border-radius: 8px; border: 1px solid #334155; background: #0b1220;
      aspect-ratio: 16 / 9; object-fit: cover; display: none;
    }
    .preview-meta { flex: 1; min-width: 0; }
    .preview-title { font-weight: 700; line-height: 1.5; margin-bottom: 6px; word-break: break-word; }
    .preview-sub { color: var(--muted); font-size: 0.92rem; line-height: 1.6; }
    .preview-warning { margin-top: 8px; color: #fde68a; font-size: 0.92rem; line-height: 1.5; }
    .status-panel {
      margin-top: 20px; padding: 18px; border-radius: 12px;
      background: rgba(15, 23, 42, 0.7); border: 1px solid #334155;
    }
    .status-header { display: flex; justify-content: space-between; align-items: center; gap: 12px; margin-bottom: 10px; }
    .status-label { font-weight: 700; font-size: 0.98rem; }
    .percent-label { color: var(--accent); font-weight: 700; font-variant-numeric: tabular-nums; }
    .progress-track { width: 100%; height: 16px; background: var(--bar-bg); border: 1px solid #334155; border-radius: 999px; overflow: hidden; }
    .progress-bar { width: 0%; height: 100%; background: var(--bar-fill); border-radius: 999px; transition: width 0.25s ease; }
    .meta { margin-top: 14px; display: grid; gap: 8px; }
    .meta-row { display: flex; gap: 10px; line-height: 1.5; word-break: break-word; }
    .meta-key { width: 92px; flex: 0 0 92px; color: var(--muted); }
    .meta-value { flex: 1; min-width: 0; }
    .message {
      margin-top: 14px; padding: 12px 14px; border-radius: 10px; background: #0b1220;
      border: 1px solid #334155; line-height: 1.6; white-space: pre-wrap; word-break: break-word;
    }
    .message.error { border-color: rgba(248, 113, 113, 0.5); color: #fecaca; background: rgba(127, 29, 29, 0.2); }
    .message.success { border-color: rgba(74, 222, 128, 0.4); color: #dcfce7; background: rgba(20, 83, 45, 0.2); }
    .message.warn { border-color: rgba(251, 191, 36, 0.4); color: #fef3c7; background: rgba(120, 53, 15, 0.2); }
    .actions { margin-top: 16px; display: flex; gap: 10px; flex-wrap: wrap; align-items: center; }
    .download-area { display: none; }
    .download-link {
      display: inline-block; padding: 12px 18px; border-radius: 10px; background: #22c55e;
      color: #052e16; text-decoration: none; font-weight: 700; transition: background-color 0.2s;
    }
    .download-link:hover { background: #16a34a; }
    .footer { margin-top: 18px; color: var(--muted); font-size: 0.85rem; text-align: center; line-height: 1.6; }
    @media (max-width: 700px) {
      .card { padding: 20px; }
      h1 { font-size: 1.6rem; }
      .form-row { flex-direction: column; }
      .btn { width: 100%; }
      .preview-inner { flex-direction: column; }
      .preview-thumb { width: 100%; max-width: 100%; }
      .meta-row { flex-direction: column; gap: 2px; }
      .meta-key { width: auto; flex: none; }
    }
  </style>
</head>
<body>
  <div class="container">
    <div class="card">
      <h1>YouTube ダウンローダー</h1>
      <p class="subtitle">YouTube の URL を入力すると、MP4（動画）または MP3（音声のみ）でダウンロードできます。</p>

      <form id="download-form">
        <div class="form-row">
          <input id="url-input" class="url-input" type="url" name="url" placeholder="https://www.youtube.com/watch?v=..." autocomplete="off" required>
          <button id="preview-btn" class="btn btn-secondary" type="button">情報取得</button>
          <button id="submit-btn" class="btn" type="submit">ダウンロード開始</button>
        </div>
        <div class="options-row">
          <label class="toggle">
            <input id="mp3-toggle" type="checkbox">
            <span>音声のみ (MP3) で保存する</span>
          </label>
        </div>
      </form>

      <div class="help">
        ※ MP4 は 1080p 以下に制限しています。長時間動画はサーバー負荷のため制限される場合があります。
      </div>

      <div id="preview-panel" class="preview-panel">
        <div class="preview-inner">
          <img id="preview-thumb" class="preview-thumb" alt="thumbnail">
          <div class="preview-meta">
            <div id="preview-title" class="preview-title"></div>
            <div id="preview-sub" class="preview-sub"></div>
            <div id="preview-warning" class="preview-warning"></div>
          </div>
        </div>
      </div>

      <div class="status-panel">
        <div class="status-header">
          <div class="status-label">進捗状況</div>
          <div id="percent-label" class="percent-label">0%</div>
        </div>

        <div class="progress-track" aria-hidden="true">
          <div id="progress-bar" class="progress-bar"></div>
        </div>

        <div class="meta">
          <div class="meta-row">
            <div class="meta-key">状態</div>
            <div id="status-text" class="meta-value">待機中</div>
          </div>
          <div class="meta-row">
            <div class="meta-key">タイトル</div>
            <div id="title-text" class="meta-value">-</div>
          </div>
          <div class="meta-row">
            <div class="meta-key">形式 / 長さ</div>
            <div id="mode-text" class="meta-value">MP4 / -</div>
          </div>
          <div class="meta-row">
            <div class="meta-key">ジョブID</div>
            <div id="job-id-text" class="meta-value">-</div>
          </div>
        </div>

        <div id="message-box" class="message">URL を入力して開始してください。</div>

        <div class="actions">
          <div id="download-area" class="download-area">
            <a id="download-link" class="download-link" href="#" download>ファイルをダウンロード</a>
          </div>
          <button id="cancel-btn" class="btn btn-danger" type="button" style="display:none;">キャンセル</button>
        </div>
      </div>

      <div class="footer">
        完了後にダウンロードリンクが表示されます。処理中はキャンセルできます。
      </div>
    </div>
  </div>

  <script>
    (function () {
      const form = document.getElementById('download-form');
      const urlInput = document.getElementById('url-input');
      const submitBtn = document.getElementById('submit-btn');
      const previewBtn = document.getElementById('preview-btn');
      const cancelBtn = document.getElementById('cancel-btn');
      const mp3Toggle = document.getElementById('mp3-toggle');
      const progressBar = document.getElementById('progress-bar');
      const percentLabel = document.getElementById('percent-label');
      const statusText = document.getElementById('status-text');
      const titleText = document.getElementById('title-text');
      const modeText = document.getElementById('mode-text');
      const jobIdText = document.getElementById('job-id-text');
      const messageBox = document.getElementById('message-box');
      const downloadArea = document.getElementById('download-area');
      const downloadLink = document.getElementById('download-link');

      const previewPanel = document.getElementById('preview-panel');
      const previewThumb = document.getElementById('preview-thumb');
      const previewTitle = document.getElementById('preview-title');
      const previewSub = document.getElementById('preview-sub');
      const previewWarning = document.getElementById('preview-warning');

      let currentJobId = null;
      let pollTimer = null;
      let polling = false;
      let isBusy = false;

      function setBusy(busy) {
        isBusy = busy;
        submitBtn.disabled = busy;
        urlInput.disabled = busy;
        mp3Toggle.disabled = busy;
        previewBtn.disabled = busy;
        submitBtn.textContent = busy ? '処理中...' : 'ダウンロード開始';
        cancelBtn.style.display = busy ? 'inline-block' : 'none';
      }

      function setMessage(text, type) {
        messageBox.textContent = text || '';
        messageBox.className = 'message' + (type ? ' ' + type : '');
      }

      function setProgress(percent) {
        const safe = Math.max(0, Math.min(100, Number(percent) || 0));
        progressBar.style.width = safe + '%';
        percentLabel.textContent = safe.toFixed(1).replace(/\.0$/, '') + '%';
      }

      function resetDownloadLink() {
        downloadArea.style.display = 'none';
        downloadLink.href = '#';
      }

      function stopPolling() {
        if (pollTimer) {
          clearTimeout(pollTimer);
          pollTimer = null;
        }
        polling = false;
      }

      function statusLabel(status) {
        switch (status) {
          case 'queued': return '待機中';
          case 'running': return '実行中';
          case 'done': return '完了';
          case 'error': return 'エラー';
          case 'cancelled': return 'キャンセル';
          case 'cancelling': return 'キャンセル中';
          default: return status || '-';
        }
      }

      function currentMode() {
        return mp3Toggle.checked ? 'mp3' : 'mp4';
      }

      function updateModeLabel(durationText) {
        const modeLabel = currentMode() === 'mp3' ? 'MP3（音声のみ）' : 'MP4（動画）';
        modeText.textContent = modeLabel + ' / ' + (durationText || '-');
      }

      function showPreview(data) {
        previewPanel.style.display = 'block';
        previewTitle.textContent = data.title || 'タイトル不明';
        const parts = [];
        if (data.uploader) parts.push('投稿者: ' + data.uploader);
        if (data.duration_text) parts.push('長さ: ' + data.duration_text);
        if (data.filesize_approx) {
          const mb = data.filesize_approx / (1024 * 1024);
          if (mb >= 1024) {
            parts.push('推定サイズ: ' + (mb / 1024).toFixed(2) + ' GB');
          } else {
            parts.push('推定サイズ: ' + mb.toFixed(1) + ' MB');
          }
        }
        previewSub.textContent = parts.join(' / ') || '情報を取得しました。';
        previewWarning.textContent = data.warning || '';

        if (data.thumbnail) {
          previewThumb.src = data.thumbnail;
          previewThumb.style.display = 'block';
        } else {
          previewThumb.removeAttribute('src');
          previewThumb.style.display = 'none';
        }
      }

      function clearPreview() {
        previewPanel.style.display = 'none';
        previewTitle.textContent = '';
        previewSub.textContent = '';
        previewWarning.textContent = '';
        previewThumb.removeAttribute('src');
        previewThumb.style.display = 'none';
      }

      async function fetchPreview() {
        const url = urlInput.value.trim();
        if (!url) {
          setMessage('URL を入力してください。', 'error');
          return;
        }
        previewBtn.disabled = true;
        previewBtn.textContent = '取得中...';
        setMessage('動画情報を取得しています...', '');
        try {
          const response = await fetch('/api/preview', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'Accept': 'application/json' },
            body: JSON.stringify({ url: url })
          });
          const data = await response.json().catch(function () { return {}; });
          if (!response.ok) {
            throw new Error((data && data.error) || '動画情報の取得に失敗しました。');
          }
          showPreview(data);
          if (data.normalized_url && data.normalized_url !== url) {
            urlInput.value = data.normalized_url;
          }
          if (data.warning) {
            setMessage(data.warning, 'warn');
          } else {
            setMessage('動画情報を取得しました。ダウンロードを開始できます。', '');
          }
        } catch (err) {
          clearPreview();
          setMessage(err.message || '動画情報の取得に失敗しました。', 'error');
        } finally {
          previewBtn.disabled = false;
          previewBtn.textContent = '情報取得';
        }
      }

      async function pollStatus() {
        if (!currentJobId || polling) return;
        polling = true;

        try {
          const response = await fetch('/api/status/' + encodeURIComponent(currentJobId), {
            method: 'GET',
            headers: { 'Accept': 'application/json' }
          });
          const data = await response.json().catch(function () { return {}; });
          if (!response.ok) {
            throw new Error((data && data.error) || 'ステータスの取得に失敗しました。');
          }

          const status = data.status || '';
          const percent = typeof data.percent === 'number' ? data.percent : 0;
          const stage = data.stage || '';
          const title = data.title || '';
          const msg = data.msg || '';
          const mode = data.mode || currentMode();
          const durationText = data.duration_text || '-';

          setProgress(percent);
          statusText.textContent = statusLabel(status) + (stage ? '（' + stage + '）' : '');
          titleText.textContent = title || '-';
          jobIdText.textContent = currentJobId || '-';
          const modeLabel = mode === 'mp3' ? 'MP3（音声のみ）' : 'MP4（動画）';
          modeText.textContent = modeLabel + ' / ' + durationText;

          if (status === 'done') {
            setMessage(msg || '完了しました。', 'success');
            downloadLink.href = '/api/file/' + encodeURIComponent(currentJobId);
            downloadLink.textContent = mode === 'mp3' ? 'MP3 をダウンロード' : 'MP4 をダウンロード';
            downloadArea.style.display = 'block';
            setBusy(false);
            stopPolling();
            return;
          }

          if (status === 'error') {
            setMessage(msg || 'エラーが発生しました。', 'error');
            resetDownloadLink();
            setBusy(false);
            stopPolling();
            return;
          }

          if (status === 'cancelled') {
            setMessage(msg || 'キャンセルされました。', 'warn');
            resetDownloadLink();
            setBusy(false);
            stopPolling();
            return;
          }

          setMessage(msg || '処理中です...', '');
          pollTimer = setTimeout(function () {
            polling = false;
            pollStatus();
          }, 1500);

        } catch (error) {
          setMessage(error.message || 'エラーが発生しました。', 'error');
          setBusy(false);
          stopPolling();
        } finally {
          if (pollTimer === null) {
            polling = false;
          }
        }
      }

      async function cancelJob() {
        if (!currentJobId) return;
        cancelBtn.disabled = true;
        try {
          const response = await fetch('/api/cancel/' + encodeURIComponent(currentJobId), {
            method: 'POST',
            headers: { 'Accept': 'application/json' }
          });
          const data = await response.json().catch(function () { return {}; });
          if (!response.ok) {
            throw new Error((data && data.error) || 'キャンセルに失敗しました。');
          }
          setMessage('キャンセル要求を送信しました。停止まで少し時間がかかる場合があります。', 'warn');
        } catch (err) {
          setMessage(err.message || 'キャンセルに失敗しました。', 'error');
        } finally {
          cancelBtn.disabled = false;
        }
      }

      form.addEventListener('submit', async function (event) {
        event.preventDefault();
        stopPolling();
        resetDownloadLink();

        const url = urlInput.value.trim();
        if (!url) {
          setMessage('URL を入力してください。', 'error');
          return;
        }

        setBusy(true);
        cancelBtn.disabled = false;
        setProgress(0);
        statusText.textContent = 'リクエスト送信中';
        titleText.textContent = '-';
        jobIdText.textContent = '-';
        updateModeLabel('-');
        setMessage('ジョブを作成しています...', '');

        try {
          const response = await fetch('/api/download', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'Accept': 'application/json' },
            body: JSON.stringify({ url: url, mode: currentMode() })
          });
          const data = await response.json().catch(function () { return {}; });
          if (!response.ok) {
            throw new Error((data && data.error) || 'ジョブの作成に失敗しました。');
          }

          currentJobId = data.job_id;
          if (!currentJobId) {
            throw new Error('job_id を取得できませんでした。');
          }

          jobIdText.textContent = currentJobId;
          statusText.textContent = '待機中';
          setMessage('ジョブを開始しました。進捗を取得しています...', '');
          polling = false;
          pollStatus();
        } catch (error) {
          setBusy(false);
          statusText.textContent = 'エラー';
          setMessage(error.message || 'エラーが発生しました。', 'error');
        }
      });

      previewBtn.addEventListener('click', fetchPreview);
      cancelBtn.addEventListener('click', cancelJob);
      mp3Toggle.addEventListener('change', function () {
        if (!isBusy) {
          const current = modeText.textContent.split(' / ').slice(1).join(' / ') || '-';
          updateModeLabel(current);
        }
      });

      urlInput.addEventListener('change', function () {
        // URL変更時は古いプレビューを消す
        clearPreview();
      });
    })();
  </script>
</body>
</html>
'@
Write-Utf8NoBom "templates/index.html" $indexHtml

$requirements = @'
Flask>=3.0,<4
yt-dlp
'@
Write-Utf8NoBom "requirements.txt" $requirements

$dockerfile = @'
FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1

WORKDIR /app

RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY . .

RUN mkdir -p downloads

EXPOSE 8000

CMD ["python", "app.py"]
'@
Write-Utf8NoBom "Dockerfile" $dockerfile

$dockerignore = @'
__pycache__/
*.pyc
*.pyo
*.pyd
*.log
.env
.env.*
.venv/
venv/
ENV/
downloads/
.git/
.gitignore
.DS_Store
Thumbs.db
*.zip
setup.sh
setup.ps1
cookies.txt
'@
Write-Utf8NoBom ".dockerignore" $dockerignore

$renderYaml = @'
services:
  - type: web
    name: ytdl-app
    runtime: docker
    plan: free
    autoDeploy: true
    healthCheckPath: /
    dockerfilePath: ./Dockerfile
    envVars:
      - key: COOKIES_PATH
        value: /etc/secrets/cookies.txt
      - key: MAX_JOBS
        value: "2"
      - key: MAX_DURATION_SECONDS
        value: "7200"
      - key: RATE_LIMIT_MAX_REQUESTS
        value: "10"
'@
Write-Utf8NoBom "render.yaml" $renderYaml

$readme = @'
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
'@
Write-Utf8NoBom "README.md" $readme

$gitignore = @'
__pycache__/
*.py[cod]
*.pyo
*.pyd
*.so
*.egg-info/
.eggs/
.env
.env.*
.venv/
venv/
ENV/
env/
downloads/
*.zip
.DS_Store
Thumbs.db
cookies.txt
'@
Write-Utf8NoBom ".gitignore" $gitignore

$deployRenderPs = @'
param(
    [string]$RepoUrl = "",
    [string]$Branch = "main"
)

$ErrorActionPreference = "Continue"

function Fail([string]$Message) {
    Write-Host ""
    Write-Host $Message -ForegroundColor Yellow
    exit 1
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Fail "git is required. Install Git for Windows and try again."
}

if (-not (Test-Path ".git")) {
    git init -b $Branch 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        git init 2>$null | Out-Null
        git checkout -b $Branch 2>$null | Out-Null
    }
    Write-Host "Initialized git repository."
}

$currentBranch = (git symbolic-ref --short HEAD 2>$null)
if (-not $currentBranch) {
    git checkout -b $Branch 2>$null | Out-Null
    $currentBranch = $Branch
}

if (-not (git config user.name 2>$null)) {
    git config user.name "ytdl-app"
}
if (-not (git config user.email 2>$null)) {
    git config user.email "ytdl-app@users.noreply.github.com"
}

git add -A
$pending = git status --porcelain
if ($pending) {
    git commit -m "Deploy to Render" | Out-Null
    Write-Host "Committed changes."
}

if (-not $RepoUrl) {
    $remotes = @(git remote 2>$null)
    if ($remotes -contains "origin") {
        $RepoUrl = (git remote get-url origin 2>$null)
    }
}

if (-not $RepoUrl) {
    Write-Host ""
    Write-Host "GitHub repository URL is required." -ForegroundColor Yellow
    Write-Host "1. Create an empty repository on GitHub (no README, no .gitignore)."
    Write-Host "2. Run this script again with -RepoUrl, for example:"
    Write-Host "   .\deploy-render.ps1 -RepoUrl https://github.com/USER/REPO.git"
    exit 1
}

$RepoUrl = $RepoUrl.Trim()
if ($RepoUrl -match '^git@github\.com:(.+?)(\.git)?$') {
    $RepoUrl = "https://github.com/" + $matches[1]
}
$RepoUrl = $RepoUrl -replace '\.git$', ''

if ($RepoUrl -notmatch '^https://github\.com/[^/]+/[^/]+$') {
    Fail "Please pass a GitHub repository URL like https://github.com/USER/REPO.git"
}

$existingRemotes = @(git remote 2>$null)
if ($existingRemotes -contains "origin") {
    git remote set-url origin "$RepoUrl.git"
} else {
    git remote add origin "$RepoUrl.git"
}

git push -u origin $currentBranch
if ($LASTEXITCODE -ne 0) {
    Fail "git push failed. Check your GitHub credentials and repository URL."
}

$deployUrl = "https://render.com/deploy?repo=$RepoUrl"
Write-Host ""
Write-Host "Render Blueprint URL:" -ForegroundColor Green
Write-Host $deployUrl
Write-Host ""
Write-Host "Opening the browser. Sign in to Render, review render.yaml, then click Apply."
Start-Process $deployUrl
'@
Write-Utf8NoBom "deploy-render.ps1" $deployRenderPs

# Create ytdl.zip
if (Test-Path "ytdl.zip") {
  Remove-Item "ytdl.zip" -Force
}

Add-Type -AssemblyName System.IO.Compression.FileSystem

$filesToZip = @(
  "app.py",
  "templates/index.html",
  "requirements.txt",
  "Dockerfile",
  ".dockerignore",
  "render.yaml",
  "README.md",
  ".gitignore",
  "deploy-render.ps1",
  "setup.sh",
  "setup.ps1"
)

$zipPath = Join-Path (Get-Location) "ytdl.zip"
$zip = [System.IO.Compression.ZipFile]::Open($zipPath, "Create")
try {
  foreach ($name in $filesToZip) {
    if (Test-Path $name) {
      $entryName = $name -replace "\\", "/"
      [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, (Resolve-Path $name), $entryName, "Optimal") | Out-Null
    }
  }
} finally {
  $zip.Dispose()
}

Write-Host "Setup complete. Files written and ytdl.zip created."
