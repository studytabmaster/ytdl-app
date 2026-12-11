import glob
import importlib.metadata
import io
import ipaddress
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import traceback
import urllib.request
import uuid
from collections import defaultdict, deque
from urllib.parse import parse_qs, urlparse

from flask import Flask, jsonify, render_template, request, send_file

import yt_dlp
from yt_dlp.utils import DownloadCancelled

app = Flask(__name__)


def env_int(name: str, default: int, minimum: int = 0, maximum: int | None = None) -> int:
    """Read an integer environment variable without crashing on bad input."""
    try:
        value = int((os.environ.get(name) or str(default)).strip())
    except ValueError:
        value = default
    value = max(minimum, value)
    if maximum is not None:
        value = min(maximum, value)
    return value


DOWNLOAD_ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "downloads")
JOB_TTL_SECONDS = 3600
MAX_JOBS = env_int("MAX_JOBS", 2, 1, 8)
MAX_DURATION_SECONDS = env_int("MAX_DURATION_SECONDS", 7200, 60)  # 2 hours
RATE_LIMIT_MAX_REQUESTS = env_int("RATE_LIMIT_MAX_REQUESTS", 10, 1)
RATE_LIMIT_WINDOW_SECONDS = env_int("RATE_LIMIT_WINDOW_SECONDS", 3600, 1)
CONCURRENT_FRAGMENTS = env_int("YTDLP_CONCURRENT_FRAGMENTS", 4, 1, 16)
ARIA2_CONNECTIONS = env_int("YTDLP_ARIA2_CONNECTIONS", 8, 1, 16)
PREVIEW_CACHE_TTL_SECONDS = env_int("PREVIEW_CACHE_TTL_SECONDS", 600, 0)
PREVIEW_CACHE_MAX_ENTRIES = env_int("PREVIEW_CACHE_MAX_ENTRIES", 8, 1, 32)
QUALITY_HEIGHTS = {"360", "720", "1080"}
DEFAULT_HEIGHT = "1080"
AUDIO_BITRATES = {"128", "192", "320"}
DEFAULT_AUDIO_BITRATE = "192"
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
_cookie_logged = False
_cookie_log_lock = threading.Lock()
_proxy_logged = False
_proxy_log_lock = threading.Lock()
_downloader_logged = False
_downloader_log_lock = threading.Lock()
_preview_cache: dict[str, dict] = {}
_preview_cache_lock = threading.Lock()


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

    if "sign in to confirm" in low or ("confirm you" in low and "not a bot" in low):
        exists, logged_in = cookie_file_status()
        if not exists:
            return (
                "Cookieが読み込まれていません。Renderの Secret Files に cookies.txt を追加し、"
                "環境変数 COOKIES_PATH=/etc/secrets/cookies.txt を設定してください。"
            )
        if not logged_in:
            return (
                "Cookieファイルは読み込まれていますが、YouTubeのログインCookie（LOGIN_INFO / SAPISID）が"
                "含まれていません。YouTubeにログインした状態で cookies.txt を再エクスポートし、"
                "Renderの Secret File を更新してください。"
            )
        return (
            "YouTube側のBOT確認でブロックされました。Cookieはログイン済みですが、"
            "データセンター（Render）のIPアドレスが原因の可能性が高いです。"
            "環境変数 YTDLP_PLAYER_CLIENT を削除しても改善しない場合は、"
            "YTDLP_PLAYER_CLIENT=web_embedded を試してください。"
            "それでもだめな場合は、住宅用プロキシ（YTDLP_PROXY）またはローカル実行が必要です。"
            "状態は /api/diagnostics で確認できます。"
        )

    patterns = [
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
        (
            "failed to extract any player response",
            "YouTubeがすべてのプレイヤー応答を拒否しました。RenderのIPアドレスがブロックされている可能性が高いです。"
            "環境変数 YTDLP_PROXY に住宅用プロキシを設定するか、ローカル実行に切り替えてください。",
        ),
        (
            "the page needs to be reloaded",
            "YouTubeのプレイヤー応答を処理できませんでした。使用中のクライアント（tv など）で"
            "JS署名の検証に失敗しています。YTDLP_PLAYER_CLIENT を削除して再デプロイしてください。"
            "改善しない場合は yt-dlp と yt-dlp-ejs を最新版に更新してください。",
        ),
        (
            "http error 403",
            "YouTubeがアクセスを拒否しました（403）。RenderのIPアドレスがブロックされている可能性があります。"
            "環境変数 YTDLP_PROXY に住宅用プロキシを設定してください。",
        ),
        (
            "requested format is not available",
            "指定された形式が利用できませんでした。しばらくしてから再試行するか、別の動画でお試しください。"
            "YTDLP_PLAYER_CLIENT を設定している場合は削除すると改善する場合があります。",
        ),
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


def cookie_file_status() -> tuple[bool, bool]:
    """Return (file_exists, has_login_cookies).

    Login cookies are required for YouTube to treat the request as a signed-in
    session. A cookies.txt exported while signed out only contains guest cookies
    (VISITOR_INFO1_LIVE, YSC, PREF, ...), which do not bypass bot checks.
    """
    cookies_path = os.environ.get("COOKIES_PATH")
    if not cookies_path or not os.path.isfile(cookies_path):
        return False, False

    has_login_info = False
    has_sapisid = False
    try:
        with open(cookies_path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if not line or (line.startswith("#") and not line.startswith("#HttpOnly_")):
                    continue
                parts = line.split("\t")
                if len(parts) < 7:
                    continue
                name = parts[5]
                if name == "LOGIN_INFO":
                    has_login_info = True
                elif name in ("SAPISID", "__Secure-3PAPISID", "__Secure-1PAPISID"):
                    has_sapisid = True
    except OSError:
        return True, False

    return True, has_login_info and has_sapisid


def cookies_configured() -> bool:
    exists, _ = cookie_file_status()
    return exists


def get_cookies_opts(dest_dir: str | None = None) -> dict:
    """Return yt-dlp cookie options using a writable copy of COOKIES_PATH.

    Render mounts secret files read-only, but yt-dlp writes the cookie jar back
    to the file after a download. Copying to a writable location avoids
    "Read-only file system" errors.
    """
    global _cookie_logged
    cookies_path = os.environ.get("COOKIES_PATH")
    exists, logged_in = cookie_file_status()

    if not _cookie_logged:
        with _cookie_log_lock:
            if not _cookie_logged:
                if exists:
                    state = "login cookies: yes" if logged_in else "login cookies: NO"
                    print(f"[cookies] using cookie file: {cookies_path} ({state})", flush=True)
                    if not logged_in:
                        print(
                            "[cookies] warning: LOGIN_INFO / SAPISID not found. "
                            "Export cookies while signed in to YouTube.",
                            flush=True,
                        )
                else:
                    print(f"[cookies] cookie file not found (COOKIES_PATH={cookies_path!r})", flush=True)
                _cookie_logged = True

    if not exists:
        return {}

    if dest_dir:
        cookie_dir = os.path.join(dest_dir, ".cookies")
        try:
            os.makedirs(cookie_dir, exist_ok=True)
        except OSError as exc:
            print(f"[cookies] could not create cookie directory: {exc}", flush=True)
            return {}
        writable_path = os.path.join(cookie_dir, "cookies.txt")
    else:
        fd, writable_path = tempfile.mkstemp(prefix="ytdl_cookies_", suffix=".txt")
        os.close(fd)

    try:
        shutil.copyfile(cookies_path, writable_path)
        os.chmod(writable_path, 0o600)
    except OSError as exc:
        print(f"[cookies] could not copy cookie file: {exc}", flush=True)
        return {}

    return {"cookiefile": writable_path}


DEFAULT_CLIENT_VALUES = {"", "default", "auto", "none", "-"}
# yt-dlp removes these clients when login cookies are present because they do
# not support cookies. If one of them is the only requested client, extraction
# fails with "Failed to extract any player response".
COOKIE_UNSUPPORTED_CLIENTS = {
    "android",
    "android_vr",
    "ios",
    "ios_producer",
    "tv_simply",
    "visionos",
}

# データセンター IP（Render など）は BOT 判定されやすいため、既定クライアントで
# 失敗したら別系統のクライアントへ自動で切り替える。
# visionos / android_vr は PO Token 不要で、データセンター IP でも形式が
# 返りやすい（Cookie 非対応のため年齢制限などには使えないが、通常動画は可）。
# web_embedded は PO Token 不要の Web 系フォールバック。
# "mweb,tv,web_safari" は yt-dlp 公式 PO Token ガイド推奨の組み合わせ
# （mweb に PO Token を供給しつつ tv/web_safari の HLS 形式も拾う）で、
# 単独クライアントが LOGIN_REQUIRED で弾かれるケースの対策として
# bgutil の Issue #253 でも成功が報告されている。
DEFAULT_FALLBACK_CLIENTS = ["visionos", "android_vr", "web_embedded", "mweb,tv,web_safari", "mweb"]


def env_list(name: str, default: list[str]) -> list[str]:
    raw = os.environ.get(name)
    if raw is None:
        return list(default)
    return [item.strip() for item in raw.split(",") if item.strip()]


FALLBACK_CLIENTS = env_list("YTDLP_FALLBACK_CLIENTS", DEFAULT_FALLBACK_CLIENTS)
MAX_CLIENT_ATTEMPTS = env_int("YTDLP_MAX_CLIENT_ATTEMPTS", 6, 1, 8)


def split_clients(value: str | None) -> list[str]:
    clients = [item.strip() for item in (value or "").split(",")]
    return [item for item in clients if item and item.lower() not in DEFAULT_CLIENT_VALUES]


def get_configured_client() -> str:
    """Return YTDLP_PLAYER_CLIENT (comma-separated values are allowed)."""
    clients = split_clients(os.environ.get("YTDLP_PLAYER_CLIENT"))
    if not clients:
        return ""
    _, logged_in = cookie_file_status()
    if logged_in:
        blocked = [client for client in clients if client.lower() in COOKIE_UNSUPPORTED_CLIENTS]
        if blocked:
            print(
                f"[ytdlp] ignoring player_client={','.join(blocked)!r} "
                "because login cookies are configured and these clients do not support cookies",
                flush=True,
            )
            clients = [client for client in clients if client.lower() not in COOKIE_UNSUPPORTED_CLIENTS]
    return ",".join(clients)


def _pot_provider_enabled() -> bool:
    value = (os.environ.get("YTDLP_POT_PROVIDER") or "auto").strip().lower()
    return value not in ("off", "none", "disable", "disabled", "0", "false")


def _bgutil_plugin_installed() -> bool:
    try:
        return importlib.metadata.version("bgutil-ytdlp-pot-provider") is not None
    except Exception:
        return False


def _bgutil_server_home() -> str | None:
    """Return the bgutil server dir (script provider) when it is present."""
    candidates = []
    configured = (os.environ.get("BGUTIL_SERVER_HOME") or "").strip()
    if configured:
        candidates.append(configured)
    candidates.append("/opt/bgutil-ytdlp-pot-provider/server")
    candidates.append(os.path.expanduser("~/bgutil-ytdlp-pot-provider/server"))
    for candidate in candidates:
        if os.path.isfile(os.path.join(candidate, "src", "generate_once.ts")):
            return candidate
    return None


def get_pot_extractor_args() -> dict:
    """PO Token provider args for datacenter IPs (Render etc.).

    YouTube requires a PO Token for the `web` client from flagged IPs; without
    one every client either fails the bot check or returns formats that 403.
    The bgutil plugin (requirements.txt) generates tokens via the Deno script
    in BGUTIL_SERVER_HOME (installed in the Docker image), or via an optional
    HTTP server at BGUTIL_HTTP_URL.
    """
    if not _pot_provider_enabled() or not _bgutil_plugin_installed():
        return {}
    args: dict = {}
    if server_home := _bgutil_server_home():
        args["youtubepot-bgutilscript"] = {"server_home": [server_home]}
    if http_url := (os.environ.get("BGUTIL_HTTP_URL") or "").strip():
        args["youtubepot-bgutilhttp"] = {"base_url": [http_url]}
    return args


def get_youtube_opts(client: str | None = None) -> dict:
    if client is None:
        client = get_configured_client()
    clients = split_clients(client)
    youtube_args = {"formats": ["missing_pot"]}
    if clients:
        youtube_args["player_client"] = clients
    extractor_args = {"youtube": youtube_args}
    extractor_args.update(get_pot_extractor_args())
    return {"extractor_args": extractor_args}


def get_client_attempts() -> list[str]:
    """Clients to try in order. An empty string means yt-dlp's default."""
    attempts: list[str] = []
    configured = get_configured_client()
    if configured:
        attempts.append(configured)
    attempts.append("")
    for client in FALLBACK_CLIENTS:
        if client not in attempts and client.lower() not in DEFAULT_CLIENT_VALUES:
            attempts.append(client)
    # 設定済みクライアントとデフォルトは必ず試し、総当たりは最大件数で制限する。
    return attempts[:MAX_CLIENT_ATTEMPTS]


def get_js_opts() -> dict:
    """Enable Deno for JS challenges and allow the EJS remote fallback.

    yt-dlp-ejs is installed via requirements.txt, so normally the bundled
    solver is used. Allowing ejs:github lets yt-dlp fetch a newer solver when
    YouTube changes its player JavaScript before the package is updated.
    """
    return {
        # deno is bundled in Docker; node is a harmless fallback for local runs
        # where deno is not installed (yt-dlp uses whichever is available).
        "js_runtimes": {"deno": {}, "node": {}},
        "remote_components": ["ejs:github"],
    }


def is_format_unavailable(exc: Exception) -> bool:
    low = str(exc).lower()
    return "requested format is not available" in low or "no video formats found" in low


def should_retry_with_default(exc: Exception) -> bool:
    low = str(exc).lower()
    return (
        is_format_unavailable(exc)
        or "failed to extract any player response" in low
        or "the page needs to be reloaded" in low
        or "sign in to confirm" in low
        or "http error 403" in low
        # e.g. POT script (deno) timeouts on slow CPUs: try the next client
        # instead of aborting the whole extraction.
        or "timed out" in low
        or "timeoutexpired" in low
        or "timeout" in low
    )


class _QuietLogger:
    """Suppress yt-dlp console output while probing formats."""

    def debug(self, msg):
        pass

    def info(self, msg):
        pass

    def warning(self, msg):
        # Forward warnings (e.g. PO Token provider failures) to the server log
        # so Render logs show why extraction failed; debug/info stay suppressed.
        print(f"[ytdlp] {msg}", flush=True)

    def error(self, msg):
        print(f"[ytdlp] ERROR: {msg}", flush=True)


def get_ffmpeg_opts() -> dict:
    """Use a bundled ffmpeg when the system has none (e.g. local Windows runs)."""
    env_path = (os.environ.get("FFMPEG_LOCATION") or "").strip()
    if env_path:
        return {"ffmpeg_location": env_path}
    try:
        import imageio_ffmpeg

        exe = imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        return {}
    if exe and os.path.isfile(exe):
        return {"ffmpeg_location": exe}
    return {}


def mask_proxy_url(url: str) -> str:
    return re.sub(r"(://[^:/@]+:)[^@]*@", r"\1***@", url)


def get_proxy_opts() -> dict:
    global _proxy_logged
    proxy = (os.environ.get("YTDLP_PROXY") or "").strip()
    if not proxy:
        return {}
    if not _proxy_logged:
        with _proxy_log_lock:
            if not _proxy_logged:
                print(f"[proxy] using proxy: {mask_proxy_url(proxy)}", flush=True)
                _proxy_logged = True
    return {"proxy": proxy}


def get_downloader_opts() -> dict:
    """Optionally use aria2c with multiple connections.

    yt-dlp's internal downloader is faster for normal YouTube DASH files in
    most environments, so aria2c is opt-in. It can help when a single
    connection is throttled: set YTDLP_EXTERNAL_DOWNLOADER=aria2.
    """
    global _downloader_logged
    mode = (os.environ.get("YTDLP_EXTERNAL_DOWNLOADER") or "off").strip().lower()
    if mode not in {"1", "true", "yes", "on", "aria2", "aria2c", "auto"}:
        return {}

    exe = shutil.which("aria2c")
    if not exe:
        if not _downloader_logged:
            print("[downloader] aria2c was requested but was not found on PATH", flush=True)
            _downloader_logged = True
        return {}

    if not _downloader_logged:
        with _downloader_log_lock:
            if not _downloader_logged:
                print(
                    f"[downloader] aria2c enabled ({ARIA2_CONNECTIONS} connections per file)",
                    flush=True,
                )
                _downloader_logged = True

    return {
        "external_downloader": {"default": "aria2c"},
        "external_downloader_args": {
            "aria2c": [
                f"--max-connection-per-server={ARIA2_CONNECTIONS}",
                f"--split={ARIA2_CONNECTIONS}",
                "--min-split-size=1M",
            ]
        },
    }


def get_cached_preview(url: str) -> dict | None:
    """Return a cached preview entry, or None when it is missing/expired."""
    if PREVIEW_CACHE_TTL_SECONDS <= 0:
        return None
    with _preview_cache_lock:
        entry = _preview_cache.get(url)
        if not entry:
            return None
        if now_ts() - entry["ts"] > PREVIEW_CACHE_TTL_SECONDS:
            _preview_cache.pop(url, None)
            return None
        return entry


def store_preview_cache(url: str, info: dict, client_used: str, data: dict) -> None:
    """Cache the extracted info so the download can start without re-extracting."""
    if PREVIEW_CACHE_TTL_SECONDS <= 0:
        return
    entry = {
        "ts": now_ts(),
        "info": info,
        "client_used": client_used,
        "data": dict(data),
    }
    with _preview_cache_lock:
        _preview_cache[url] = entry
        while len(_preview_cache) > PREVIEW_CACHE_MAX_ENTRIES:
            oldest = min(_preview_cache, key=lambda key: _preview_cache[key]["ts"])
            _preview_cache.pop(oldest, None)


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

    # 字幕やサムネイルなどの副産物を配信対象にしない（メディアのみ）
    media_exts = {".mp4", ".mkv", ".webm", ".mp3", ".m4a", ".opus", ".ogg", ".wav"}
    media_files = [path for path in files if os.path.splitext(path)[1].lower() in media_exts]
    if not media_files:
        return None

    preferred = [path for path in media_files if path.lower().endswith("." + preferred_ext.lower())]
    if preferred:
        return max(preferred, key=os.path.getsize)

    return max(media_files, key=os.path.getsize)


def build_ydl_opts(
    job_id: str,
    mode: str,
    job_dir: str,
    client: str | None = None,
    height: str = DEFAULT_HEIGHT,
    audio_bitrate: str = DEFAULT_AUDIO_BITRATE,
    subtitles: bool = False,
) -> dict:
    if height not in QUALITY_HEIGHTS:
        height = DEFAULT_HEIGHT
    if audio_bitrate not in AUDIO_BITRATES:
        audio_bitrate = DEFAULT_AUDIO_BITRATE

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
        "concurrent_fragment_downloads": CONCURRENT_FRAGMENTS,
        "retries": 10,
        "fragment_retries": 10,
        "socket_timeout": 30,
    }

    if mode == "mp3":
        opts.update(
            {
                "format": "bestaudio/best",
                "final_ext": "mp3",
                "writethumbnail": True,
                "postprocessors": [
                    {
                        "key": "FFmpegExtractAudio",
                        "preferredcodec": "mp3",
                        "preferredquality": audio_bitrate,
                    },
                    {
                        "key": "FFmpegMetadata",
                        "add_metadata": True,
                    },
                    {
                        "key": "EmbedThumbnail",
                        "already_have_thumbnail": False,
                    },
                ],
            }
        )
    else:
        opts.update(
            {
                "format": f"bv*[height<={height}]+ba/b[height<={height}]/bv*+ba/b/best",
                "merge_output_format": "mp4",
                "final_ext": "mp4",
            }
        )
        if subtitles:
            # 再エンコードせず、ソフト字幕として MP4 に埋め込む
            opts.update(
                {
                    "writesubtitles": True,
                    "writeautomaticsub": True,
                    "subtitleslangs": ["ja", "ja-orig", "en"],
                    "subtitlesformat": "srt/best",
                    "postprocessors": [
                        {
                            "key": "FFmpegEmbedSubtitle",
                            "already_have_subtitle": False,
                        }
                    ],
                }
            )

    opts.update(get_cookies_opts(job_dir))
    opts.update(get_youtube_opts(client))
    opts.update(get_js_opts())
    opts.update(get_ffmpeg_opts())
    opts.update(get_proxy_opts())
    opts.update(get_downloader_opts())
    return opts


def _set_job_msg(job_id: str | None, msg: str) -> None:
    if not job_id:
        return
    with jobs_lock:
        job = jobs.get(job_id)
        if job and job.get("status") in ("queued", "running"):
            job["msg"] = msg


def fetch_preview_info(
    url: str,
    cookie_dir: str | None = None,
    client: str | None = None,
    use_cache: bool = True,
    job_id: str | None = None,
) -> dict:
    if use_cache:
        cached = get_cached_preview(url)
        if cached:
            return dict(cached["data"])

    if client is None:
        attempts = get_client_attempts()
    else:
        attempts = split_clients(client)
        for candidate in get_client_attempts():
            if candidate not in attempts:
                attempts.append(candidate)
        attempts = attempts[:MAX_CLIENT_ATTEMPTS]

    cookie_opts = get_cookies_opts(cookie_dir)
    proxy_opts = get_proxy_opts()

    info = None
    client_used = attempts[0] if attempts else ""
    try:
        for index, current in enumerate(attempts):
            label = current or "default"
            _set_job_msg(
                job_id,
                f"動画情報を確認しています...（{label} / {index + 1}/{len(attempts)}）",
            )
            ydl_opts = {
                "quiet": True,
                "no_warnings": True,
                "noplaylist": True,
                "skip_download": True,
                "logger": _QuietLogger(),
            }
            ydl_opts.update(cookie_opts)
            ydl_opts.update(proxy_opts)
            ydl_opts.update(get_youtube_opts(current))
            ydl_opts.update(get_js_opts())
            try:
                with yt_dlp.YoutubeDL(ydl_opts) as ydl:
                    info = ydl.extract_info(url, download=False)
                client_used = current
                break
            except Exception as exc:
                is_last = index >= len(attempts) - 1
                if not is_last and should_retry_with_default(exc):
                    label = current or "default"
                    next_label = attempts[index + 1] or "default"
                    print(
                        f"[ytdlp] player_client={label!r} failed; trying {next_label!r}: {exc}",
                        flush=True,
                    )
                    continue
                raise
    finally:
        if not cookie_dir:
            cookie_path = cookie_opts.get("cookiefile")
            if cookie_path:
                try:
                    os.remove(cookie_path)
                except OSError:
                    pass
    if not info:
        raise RuntimeError("動画情報を取得できませんでした。")

    duration = info.get("duration")
    heights = []
    for fmt in info.get("formats") or []:
        try:
            fmt_height = int(fmt.get("height") or 0)
        except (TypeError, ValueError, AttributeError):
            continue
        if fmt_height > 0:
            heights.append(fmt_height)

    subtitle_langs = set((info.get("subtitles") or {}).keys()) | set(
        (info.get("automatic_captions") or {}).keys()
    )
    data = {
        "title": info.get("title") or "",
        "duration": duration,
        "duration_text": format_duration(duration),
        "thumbnail": info.get("thumbnail") or "",
        "webpage_url": info.get("webpage_url") or url,
        "uploader": info.get("uploader") or info.get("channel") or "",
        "filesize_approx": info.get("filesize_approx"),
        "is_live": bool(info.get("is_live")),
        "client_used": client_used,
        "video_id": info.get("id") or "",
        "max_height": max(heights) if heights else None,
        "subtitles_available": any(lang in subtitle_langs for lang in ("ja", "ja-orig", "en")),
    }
    store_preview_cache(url, info, client_used, data)
    return data


def run_download(
    job_id: str,
    url: str,
    mode: str,
    height: str = DEFAULT_HEIGHT,
    audio_bitrate: str = DEFAULT_AUDIO_BITRATE,
    subtitles: bool = False,
) -> None:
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

        # 事前に情報取得して、尺制限や基本情報を確認する。
        # プレビュー済みならキャッシュを使い、抽出を丸ごと省略する。
        cached_entry = get_cached_preview(url)
        if cached_entry:
            preview = dict(cached_entry["data"])
            print("[preview] cache hit; skipping metadata extraction", flush=True)
        else:
            preview = fetch_preview_info(url, job_dir, job_id=job_id)
            cached_entry = get_cached_preview(url)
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
            job["client_used"] = preview.get("client_used") or ""
            job["msg"] = "ダウンロードを開始しています..."

        ydl_opts = build_ydl_opts(
            job_id,
            mode,
            job_dir,
            client=preview.get("client_used", ""),
            height=height,
            audio_bitrate=audio_bitrate,
            subtitles=subtitles,
        )
        cached_info = (cached_entry or {}).get("info")
        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            with jobs_lock:
                job = jobs.get(job_id)
                if job and job.get("cancel_requested"):
                    raise DownloadCancelled("ユーザーによりキャンセルされました。")
            if cached_info:
                # プレビューで取得済みの情報を再利用して、開始までの待ち時間を短縮する。
                # URL が失効していた場合などは、通常の抽出へフォールバックする。
                try:
                    info = ydl.process_ie_result(ydl.sanitize_info(cached_info, True), download=True)
                    print("[ytdlp] download started from cached video info", flush=True)
                except Exception as cache_exc:
                    print(
                        f"[ytdlp] cached video info failed; re-extracting from URL: {cache_exc}",
                        flush=True,
                    )
                    info = ydl.extract_info(url, download=True)
            else:
                info = ydl.extract_info(url, download=True)
            if not info:
                raise RuntimeError("動画情報を取得できませんでした。")

            title = info.get("title") or preview.get("title") or ""
            prepared_filename = ydl.prepare_filename(info)
            preferred_ext = "mp3" if mode == "mp3" else "mp4"
            final_path = find_downloaded_file(job_dir, prepared_filename, preferred_ext)

        if not final_path or not os.path.exists(final_path):
            raise RuntimeError("ダウンロード後のファイルが見つかりませんでした。")

        # 字幕サイドカーが存在したか確認する。EmbedSubtitle は埋め込み後に
        # サイドカーを削除するため、抽出結果の requested_subtitles も見る。
        subtitle_exts = (".srt", ".vtt", ".ass", ".ttml", ".json3")
        had_subtitle = bool(info.get("requested_subtitles")) or any(
            path.lower().endswith(subtitle_exts)
            for path in glob.glob(os.path.join(job_dir, "*"))
            if os.path.isfile(path)
        )
        # 字幕・サムネイルなどの副産物は配信対象にしない（埋め込み後に削除）
        for pattern in ("*.srt", "*.vtt", "*.ass", "*.ttml", "*.json3", "*.jpg", "*.jpeg", "*.png", "*.webp"):
            for path in glob.glob(os.path.join(job_dir, pattern)):
                if path == final_path:
                    continue
                try:
                    os.remove(path)
                except OSError:
                    pass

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
                if subtitles and not had_subtitle:
                    job["msg"] = "完了しました（字幕は見つかりませんでした）。"
                else:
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


@app.before_request
def ensure_workers_started() -> None:
    # Start the cleanup thread lazily so the HTTP server can bind its port
    # immediately on platforms such as Render.
    start_background_workers()


@app.get("/")
def index():
    return render_template("index.html")


@app.get("/health")
def health():
    return jsonify({"ok": True})


def package_version(name: str) -> str | None:
    try:
        return importlib.metadata.version(name)
    except Exception:
        return None


def run_pot_self_test() -> dict:
    """Run the bgutil generation script once and report only non-secret results.

    The token itself is never returned; only presence/length and a truncated
    stderr tail (errors) are reported, for Render troubleshooting.
    """
    deno = shutil.which("deno")
    if not deno:
        return {"ok": False, "error": "deno not found"}
    server_home = _bgutil_server_home()
    if not server_home:
        return {"ok": False, "error": "bgutil script not found", "script_server_home": None}

    node_modules = os.path.join(server_home, "node_modules")
    xdg_cache = os.environ.get("XDG_CACHE_HOME")
    home_dir = os.environ.get("HOME") or os.environ.get("USERPROFILE")
    if xdg_cache:
        cache_dir = os.path.join(xdg_cache, "bgutil-ytdlp-pot-provider")
    elif home_dir:
        cache_dir = os.path.join(home_dir, ".cache", "bgutil-ytdlp-pot-provider")
    else:
        cache_dir = server_home

    env = os.environ.copy()
    env.update({"DENO_NO_PROMPT": "1", "DENO_NO_UPDATE_CHECK": "1", "FORCE_COLOR": "false"})
    cmd = [
        deno,
        "run",
        "--allow-env",
        "--allow-net",
        f"--allow-ffi={node_modules}",
        f"--allow-write={cache_dir}",
        f"--allow-read={cache_dir},{node_modules}",
        os.path.join(server_home, "src", "generate_once.ts"),
        "-c",
        "diagnostics-test",
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=90, env=env)
    except subprocess.TimeoutExpired as exc:
        stderr_tail = (exc.stderr or b"").decode("utf-8", "replace")[-1500:] if isinstance(exc.stderr, bytes) else str(exc.stderr or "")[-1500:]
        return {"ok": False, "error": "timeout after 90s", "stderr_tail": stderr_tail}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}

    token_length = 0
    has_token = False
    lines = [line for line in (proc.stdout or "").strip().splitlines() if line.strip()]
    if lines:
        try:
            data = json.loads(lines[-1])
            token = data.get("poToken") or ""
            has_token = bool(token)
            token_length = len(token)
        except Exception:
            pass
    return {
        "ok": bool(proc.returncode == 0 and has_token),
        "exit_code": proc.returncode,
        "has_token": has_token,
        "token_length": token_length,
        "script_server_home": server_home,
        "stderr_tail": (proc.stderr or "")[-1500:],
    }


@app.get("/api/diagnostics")
def api_diagnostics():
    """Expose non-secret environment details for BOT / format troubleshooting."""
    token = (os.environ.get("DIAGNOSTICS_TOKEN") or "").strip()
    if token and request.args.get("token") != token:
        return jsonify({"error": "token が違います。"}), 401

    exists, logged_in = cookie_file_status()
    proxy = (os.environ.get("YTDLP_PROXY") or "").strip()
    deno_path = shutil.which("deno")
    response = jsonify(
        {
            "ok": True,
            "ytdlp_version": getattr(yt_dlp.version, "__version__", None),
            "ejs_version": package_version("yt-dlp-ejs"),
            "pot_provider_version": package_version("bgutil-ytdlp-pot-provider"),
            "pot_provider": {
                "enabled": _pot_provider_enabled(),
                "plugin_installed": _bgutil_plugin_installed(),
                "script_server_home": _bgutil_server_home(),
                "http_url_configured": bool((os.environ.get("BGUTIL_HTTP_URL") or "").strip()),
            },
            "deno": deno_path,
            "js_runtimes": {"deno": bool(deno_path)},
            "cookies": {
                "configured_path": bool(os.environ.get("COOKIES_PATH")),
                "present": exists,
                "login_cookies": logged_in,
            },
            "player_client": get_configured_client(),
            "client_attempts": [client or "default" for client in get_client_attempts()],
            "proxy": {
                "configured": bool(proxy),
                "url": mask_proxy_url(proxy) if proxy else "",
            },
            "external_downloader": (os.environ.get("YTDLP_EXTERNAL_DOWNLOADER") or "off").strip().lower(),
            "max_jobs": MAX_JOBS,
            "preview_cache": {
                "ttl_seconds": PREVIEW_CACHE_TTL_SECONDS,
                "entries": len(_preview_cache),
                "max_entries": PREVIEW_CACHE_MAX_ENTRIES,
            },
        }
    )
    if request.args.get("test_pot") in ("1", "true", "yes"):
        payload = response.get_json() or {}
        payload["pot_test"] = run_pot_self_test()
        response.set_data(json.dumps(payload))
        response.mimetype = "application/json"
    return response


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
                "video_id": info.get("video_id") or "",
                "max_height": info.get("max_height"),
                "subtitles_available": bool(info.get("subtitles_available")),
                "client_used": info.get("client_used") or "",
                "warning": warning,
            }
        )
    except Exception as exc:
        traceback.print_exc()
        return jsonify({"error": friendly_error_message(exc)}), 400


@app.get("/api/thumbnail")
def api_thumbnail():
    raw_url = (request.args.get("url") or "").strip()
    parsed = urlparse(raw_url)
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https" or not (
        host == "ytimg.com"
        or host.endswith(".ytimg.com")
        or host.endswith(".ggpht.com")
        or host.endswith(".googleusercontent.com")
    ):
        return jsonify({"error": "サムネイルURLが不正です。"}), 400

    safe_v = ""
    match = re.fullmatch(r"[A-Za-z0-9_-]{6,20}", (request.args.get("v") or "").strip())
    if match:
        safe_v = match.group(0)

    max_bytes = 15 * 1024 * 1024
    req = urllib.request.Request(raw_url, headers={"User-Agent": "Mozilla/5.0"})
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            content_type = (resp.headers.get("Content-Type") or "").split(";")[0].strip().lower()
            if not content_type.startswith("image/"):
                return jsonify({"error": "サムネイル画像を取得できませんでした。"}), 502
            payload = resp.read(max_bytes + 1)
    except Exception as exc:
        print(f"[thumbnail] fetch failed: {exc}", flush=True)
        return jsonify({"error": "サムネイル画像を取得できませんでした。"}), 502

    if not payload:
        return jsonify({"error": "サムネイル画像を取得できませんでした。"}), 502
    if len(payload) > max_bytes:
        return jsonify({"error": "サムネイル画像が大きすぎます。"}), 502

    response = send_file(
        io.BytesIO(payload),
        mimetype=content_type,
        as_attachment=True,
        download_name=f"{safe_v or 'thumbnail'}.jpg",
    )
    response.headers["Cache-Control"] = "public, max-age=86400"
    return response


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

    height = str(data.get("height") or "").strip()
    audio_bitrate = str(data.get("audio_bitrate") or "").strip()
    subtitles = bool(data.get("subtitles"))
    if mode == "mp4":
        if height and height not in QUALITY_HEIGHTS:
            return jsonify({"error": "画質は 360 / 720 / 1080 のいずれかを指定してください。"}), 400
        if not height:
            height = DEFAULT_HEIGHT
        audio_bitrate = DEFAULT_AUDIO_BITRATE
    else:
        if audio_bitrate and audio_bitrate not in AUDIO_BITRATES:
            return jsonify({"error": "音質は 128 / 192 / 320 のいずれかを指定してください。"}), 400
        if not audio_bitrate:
            audio_bitrate = DEFAULT_AUDIO_BITRATE
        height = DEFAULT_HEIGHT
        subtitles = False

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
            "height": height,
            "audio_bitrate": audio_bitrate,
            "subtitles": subtitles,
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
            "client_used": "",
        }

    thread = threading.Thread(
        target=run_download,
        args=(job_id, url, mode, height, audio_bitrate, subtitles),
        daemon=True,
    )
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
                "height": job.get("height", DEFAULT_HEIGHT),
                "audio_bitrate": job.get("audio_bitrate", DEFAULT_AUDIO_BITRATE),
                "subtitles": bool(job.get("subtitles")),
                "client_used": job.get("client_used", ""),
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
    host = os.environ.get("HOST", "0.0.0.0")
    if os.environ.get("OPEN_BROWSER") == "1":
        import webbrowser

        threading.Timer(1.5, lambda: webbrowser.open(f"http://127.0.0.1:{port}")).start()
    app.run(host=host, port=port, threaded=True)
