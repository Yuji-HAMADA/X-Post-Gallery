#!/usr/bin/env python3
"""
[JA] 複数アカウント処理間で単一の Chromium インスタンスを CDP 経由で共有するためのヘルパー。
     N3060 などの省電力 CPU でアカウントごとの Chromium コールド起動・JS 再パース負荷を削減する。
[EN] Helper to share a single Chromium instance across multiple accounts via CDP,
     eliminating repeated Chromium cold-start and JS re-parse overhead on low-power CPUs.
"""

import argparse
import glob
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

DEFAULT_X_USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"
)

DEFAULT_BROWSER_RESTART_EVERY = 50

LIGHTWEIGHT_CHROMIUM_ARGS = [
    "--disable-blink-features=AutomationControlled",
    "--no-sandbox",
    "--disable-setuid-sandbox",
    "--disable-gpu",
    "--disable-dev-shm-usage",
    "--blink-settings=imagesEnabled=false",
    "--disable-background-networking",
    "--disable-extensions",
    "--disable-sync",
    "--disable-default-apps",
    "--metrics-recording-only",
    "--no-first-run",
]


NATIVE_BLOCKED_URL_PATTERNS = [
    "*://pbs.twimg.com/*",
    "*://video.twimg.com/*",
    "*://abs.twimg.com/emoji/*",
    "*://abs.twimg.com/fonts/*",
    "*://ton.twimg.com/*",
    "*.png",
    "*.png?*",
    "*.jpg",
    "*.jpg?*",
    "*.jpeg",
    "*.jpeg?*",
    "*.webp",
    "*.webp?*",
    "*.gif",
    "*.gif?*",
    "*.mp4",
    "*.mp4?*",
    "*.m4s",
    "*.m4s?*",
    "*.woff",
    "*.woff?*",
    "*.woff2",
    "*.woff2?*",
    "*.ttf",
    "*.ttf?*",
    "*://www.google-analytics.com/*",
    "*://www.googletagmanager.com/*",
]


def resolve_headless_shell_executable(chromium_executable_path):
    """
    Playwright の chromium 実行ファイルから同一リビジョンの軽量 chrome-headless-shell
    (または旧 headless_shell) バイナリを解決する。見つからなければ None。
    """
    if not chromium_executable_path:
        return None
    base_name = os.path.basename(chromium_executable_path).lower()
    if "headless_shell" in base_name or "headless-shell" in base_name:
        return chromium_executable_path if os.path.exists(chromium_executable_path) else None

    try:
        # 例: .../ms-playwright/chromium-1255/chrome-linux/chrome -> cache_root = .../ms-playwright
        cache_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(chromium_executable_path))))
        rev_dir = os.path.basename(os.path.dirname(os.path.dirname(os.path.abspath(chromium_executable_path))))
        rev_suffix = rev_dir.split("-", 1)[1] if "-" in rev_dir else ""
    except Exception:
        return None

    candidate_names = (
        "chrome-headless-shell",
        "chrome-headless-shell.exe",
        "headless_shell",
        "headless_shell.exe",
    )
    search_patterns = []
    if rev_suffix:
        search_patterns.append(os.path.join(cache_root, f"chromium_headless_shell-{rev_suffix}", "*", "*"))
    search_patterns.append(os.path.join(cache_root, "chromium_headless_shell-*", "*", "*"))

    for pat in search_patterns:
        matches = sorted(glob.glob(pat), reverse=True)
        for path in matches:
            if os.path.basename(path) in candidate_names and os.path.isfile(path):
                return path
    return None


async def enable_native_cdp_resource_blocking(context, page, extra_patterns=None):
    """
    Chromium の CDP Network.setBlockedURLs で画像・動画・フォント等を C++ 側ネイティブ遮断する。
    page.route("**/*") のように全リクエストを Python 側へ IPC 往復させないため低スペック CPU で高速。
    """
    patterns = list(NATIVE_BLOCKED_URL_PATTERNS)
    if extra_patterns:
        patterns.extend(extra_patterns)
    try:
        cdp = await context.new_cdp_session(page)
        await cdp.send("Network.enable")
        await cdp.send("Network.setBlockedURLs", {"urls": patterns})
        return cdp
    except Exception:
        return None


def ensure_local_no_proxy():
    """127.0.0.1 / localhost への CDP 接続が HTTP_PROXY に吸われないよう NO_PROXY を補完する"""
    for key in ("NO_PROXY", "no_proxy"):
        cur = os.environ.get(key, "")
        parts = [p.strip() for p in cur.split(",") if p.strip()]
        changed = False
        for host in ("127.0.0.1", "localhost"):
            if host not in parts:
                parts.append(host)
                changed = True
        if changed:
            os.environ[key] = ",".join(parts)


def find_free_local_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def fetch_cdp_ws_url(port, timeout_sec=15.0):
    """http://127.0.0.1:{port}/json/version から webSocketDebuggerUrl を取得する（プロキシ非経由）"""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    url = f"http://127.0.0.1:{port}/json/version"
    deadline = time.monotonic() + timeout_sec
    last_err = None
    while time.monotonic() < deadline:
        try:
            with opener.open(url, timeout=1.5) as resp:
                if resp.status == 200:
                    payload = json.loads(resp.read().decode("utf-8"))
                    ws_url = payload.get("webSocketDebuggerUrl")
                    if ws_url:
                        return ws_url
        except Exception as e:
            last_err = e
        time.sleep(0.1)
    raise RuntimeError(f"Timed out waiting for Chromium CDP on {url} ({last_err})")


class SharedChromiumServer:
    """単一 Chromium プロセスを CDP サーバーとして起動・管理する"""

    def __init__(
        self,
        executable_path,
        *,
        headless=True,
        user_agent=DEFAULT_X_USER_AGENT,
        window_size=(1280, 900),
        extra_args=None,
    ):
        self.executable_path = executable_path
        self.headless = headless
        self.user_agent = user_agent
        self.window_size = window_size
        self.extra_args = list(extra_args or [])
        self.port = None
        self.user_data_dir = None
        self.proc = None
        self.ws_url = None
        self.http_url = None

    def start(self, timeout_sec=20.0):
        if not self.executable_path or not os.path.exists(self.executable_path):
            raise FileNotFoundError(f"Chromium executable not found: {self.executable_path}")

        self.port = find_free_local_port()
        self.user_data_dir = tempfile.mkdtemp(prefix="xpg_shared_chromium_")

        launch_exe = self.executable_path
        using_headless_shell = False
        if self.headless:
            shell_exe = resolve_headless_shell_executable(self.executable_path)
            if shell_exe:
                launch_exe = shell_exe
                using_headless_shell = True
        self.launched_executable = launch_exe
        self.using_headless_shell = using_headless_shell

        cmd = [launch_exe]
        if self.headless and not using_headless_shell:
            cmd.append("--headless=new")
        cmd.extend([
            f"--remote-debugging-port={self.port}",
            "--remote-debugging-address=127.0.0.1",
            f"--user-data-dir={self.user_data_dir}",
            f"--window-size={self.window_size[0]},{self.window_size[1]}",
        ])
        if self.user_agent:
            cmd.append(f"--user-agent={self.user_agent}")
        cmd.extend(LIGHTWEIGHT_CHROMIUM_ARGS)
        cmd.extend(self.extra_args)
        cmd.append("about:blank")

        popen_kwargs = {
            "stdout": subprocess.DEVNULL,
            "stderr": subprocess.DEVNULL,
        }
        if os.name != "nt":
            # 親の Ctrl-C で即死せず finally 側で安全終了できるよう別プロセスグループ化
            popen_kwargs["start_new_session"] = True

        self.proc = subprocess.Popen(cmd, **popen_kwargs)
        try:
            self.ws_url = fetch_cdp_ws_url(self.port, timeout_sec=timeout_sec)
            self.http_url = f"http://127.0.0.1:{self.port}"
            return self.ws_url
        except Exception:
            self.close()
            raise

    def close(self):
        proc = self.proc
        self.proc = None
        if proc is not None:
            try:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=3)
            except Exception:
                pass
        tmp_dir = self.user_data_dir
        self.user_data_dir = None
        if tmp_dir and os.path.isdir(tmp_dir):
            shutil.rmtree(tmp_dir, ignore_errors=True)


async def load_auth_cookies_into_context(context, auth_path):
    """Playwright storage_state JSON (data/auth.json) から Cookie を既存 BrowserContext へ投入する"""
    if not auth_path or not os.path.exists(auth_path):
        return 0
    try:
        with open(auth_path, "r", encoding="utf-8") as f:
            state = json.load(f)
    except Exception:
        return 0
    cookies = state.get("cookies") if isinstance(state, dict) else None
    if not isinstance(cookies, list) or not cookies:
        return 0

    cleaned = []
    for c in cookies:
        if not isinstance(c, dict):
            continue
        name = c.get("name")
        value = c.get("value")
        domain = c.get("domain")
        if not name or value is None or not domain:
            continue
        entry = {
            "name": str(name),
            "value": str(value),
            "domain": str(domain),
            "path": str(c.get("path") or "/"),
        }
        if isinstance(c.get("expires"), (int, float)) and c["expires"] > 0:
            entry["expires"] = c["expires"]
        if isinstance(c.get("httpOnly"), bool):
            entry["httpOnly"] = c["httpOnly"]
        if isinstance(c.get("secure"), bool):
            entry["secure"] = c["secure"]
        if c.get("sameSite") in ("Strict", "Lax", "None"):
            entry["sameSite"] = c["sameSite"]
        cleaned.append(entry)

    if cleaned:
        await context.add_cookies(cleaned)
    return len(cleaned)


async def connect_shared_cdp_context(playwright, cdp_url, auth_path=None):
    """既存の共有 Chromium CDP サーバーへ接続し、認証済み BrowserContext を返す"""
    ensure_local_no_proxy()
    browser = await playwright.chromium.connect_over_cdp(cdp_url)
    context = browser.contexts[0] if browser.contexts else await browser.new_context()
    if auth_path:
        try:
            existing_cookies = await context.cookies(["https://x.com", "https://twitter.com"])
        except Exception:
            existing_cookies = []
        has_auth_token = any(c.get("name") == "auth_token" for c in existing_cookies)
        if not has_auth_token:
            await load_auth_cookies_into_context(context, auth_path)
    return browser, context


def _cli_start(state_file, headless=True):
    from playwright.sync_api import sync_playwright

    with sync_playwright() as p:
        exe = p.chromium.executable_path

    server = SharedChromiumServer(exe, headless=headless)
    ws_url = server.start()
    state = {
        "pid": server.proc.pid,
        "port": server.port,
        "ws_url": ws_url,
        "http_url": server.http_url,
        "user_data_dir": server.user_data_dir,
    }
    os.makedirs(os.path.dirname(os.path.abspath(state_file)), exist_ok=True)
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    print(ws_url)


def _cli_stop(state_file):
    if not state_file or not os.path.exists(state_file):
        return
    try:
        with open(state_file, "r", encoding="utf-8") as f:
            state = json.load(f)
    except Exception:
        state = {}
    pid = state.get("pid")
    if isinstance(pid, int) and pid > 0:
        try:
            os.kill(pid, signal.SIGTERM)
            for _ in range(30):
                try:
                    os.kill(pid, 0)
                except OSError:
                    break
                time.sleep(0.1)
            else:
                if hasattr(signal, "SIGKILL"):
                    os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    tmp_dir = state.get("user_data_dir")
    if isinstance(tmp_dir, str) and tmp_dir and os.path.isdir(tmp_dir):
        shutil.rmtree(tmp_dir, ignore_errors=True)
    try:
        os.unlink(state_file)
    except OSError:
        pass


def main():
    parser = argparse.ArgumentParser(description="Manage shared Chromium CDP server")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_start = sub.add_parser("start", help="Start shared Chromium server and print CDP ws_url")
    p_start.add_argument("--state-file", required=True, help="JSON file storing PID/ws_url/user_data_dir")
    p_start.add_argument("--no-headless", action="store_true", help="Run with visible window")

    p_stop = sub.add_parser("stop", help="Stop shared Chromium server recorded in state-file")
    p_stop.add_argument("--state-file", required=True, help="JSON file created by start")

    args = parser.parse_args()
    if args.cmd == "start":
        _cli_start(args.state_file, headless=not args.no_headless)
    elif args.cmd == "stop":
        _cli_stop(args.state_file)


if __name__ == "__main__":
    main()
