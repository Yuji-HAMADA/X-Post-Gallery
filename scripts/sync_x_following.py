#!/usr/bin/env python3
"""
[JA] ログイン中 X アカウントのフォロー中ユーザー一覧を取得し、
     FAVORITE_GIST_ID 内の別ファイル `following.json` へ同期するスクリプト。
     - `favorites.json` や Master Gist とは別ファイルのため書き込み競合なし
     - `--min-interval-hours` によりクローリングループ内での定期自動同期（デフォルト 6 時間ごと）に対応
     - レート制限 (429)・認証切れ・極端な件数減少時は上書きを中止する安全ガード付き
[EN] Syncs the logged-in X account's following list to `following.json` inside FAVORITE_GIST_ID.
"""

import argparse
from datetime import datetime, timedelta, timezone
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qsl, urlencode, urlparse, urlunparse

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from gist_media_utils import load_env_defaults, resolve_platform_gists

JST = timezone(timedelta(hours=9))
DEFAULT_STATE_PATH = os.path.join("data", "x_following_sync_state.json")
DEFAULT_AUTH_PATH = os.path.join("data", "auth.json")
HANDLE_RE = re.compile(r"^[A-Za-z0-9_]{1,15}$")
RESERVED_PATHS = {
    "home",
    "explore",
    "notifications",
    "messages",
    "i",
    "settings",
    "search",
    "compose",
    "login",
    "logout",
    "tos",
    "privacy",
}


def normalize_handle(raw):
    if not raw:
        return None
    s = str(raw).strip().lstrip("@")
    if not s or "/" in s:
        return None
    if s.lower() in RESERVED_PATHS:
        return None
    if not HANDLE_RE.match(s):
        return None
    return s


def extract_following_handles_from_graphql(payload):
    """
    X GraphQL Following レスポンス JSON からフォロー中アカウントの screen_name 集合を抽出する。
    """
    found = {}

    def _add(raw):
        h = normalize_handle(raw)
        if h:
            found.setdefault(h.lower(), h)

    def _walk(obj):
        if isinstance(obj, dict):
            # user_results.result 配下（旧 legacy.screen_name / 新 core.screen_name 両対応）
            if "user_results" in obj and isinstance(obj["user_results"], dict):
                res = obj["user_results"].get("result")
                if isinstance(res, dict):
                    legacy = res.get("legacy")
                    if isinstance(legacy, dict) and legacy.get("screen_name"):
                        _add(legacy["screen_name"])
                    core = res.get("core")
                    if isinstance(core, dict) and core.get("screen_name"):
                        _add(core["screen_name"])
            if obj.get("__typename") == "User":
                legacy = obj.get("legacy")
                if isinstance(legacy, dict) and legacy.get("screen_name"):
                    _add(legacy["screen_name"])
                core = obj.get("core")
                if isinstance(core, dict) and core.get("screen_name"):
                    _add(core["screen_name"])
            for v in obj.values():
                if isinstance(v, (dict, list)):
                    _walk(v)
        elif isinstance(obj, list):
            for item in obj:
                if isinstance(item, (dict, list)):
                    _walk(item)

    _walk(payload)
    return list(found.values())


def extract_bottom_cursor_from_graphql(payload):
    """
    X GraphQL Following レスポンス JSON から次ページ用 Bottom カーソル文字列を抽出する。
    終端カーソル ("0|...") または未存在の場合は None を返す。
    """
    cursor_val = None

    def _walk(obj):
        nonlocal cursor_val
        if cursor_val is not None:
            return
        if isinstance(obj, dict):
            entry_id = str(obj.get("entryId") or "")
            content = obj.get("content")
            if isinstance(content, dict):
                ctype = str(content.get("cursorType") or "")
                val = content.get("value")
                if (entry_id.startswith("cursor-bottom-") or ctype == "Bottom") and isinstance(val, str) and val:
                    cursor_val = val
                    return
            for v in obj.values():
                if isinstance(v, (dict, list)):
                    _walk(v)
        elif isinstance(obj, list):
            for item in obj:
                if isinstance(item, (dict, list)):
                    _walk(item)

    _walk(payload)
    if not cursor_val or cursor_val.startswith("0|"):
        return None
    return cursor_val


def build_following_graphql_url(template_url, cursor, count=50):
    """
    初回キャプチャした X GraphQL Following リクエスト URL の variables に
    次ページ cursor と count を埋め込んだ URL を生成する。
    """
    parsed = urlparse(template_url)
    qs = dict(parse_qsl(parsed.query, keep_blank_values=True))
    vars_dict = json.loads(qs.get("variables") or "{}")
    vars_dict["count"] = int(count)
    if cursor:
        vars_dict["cursor"] = cursor
    else:
        vars_dict.pop("cursor", None)
    qs["variables"] = json.dumps(vars_dict, separators=(",", ":"))
    return urlunparse(parsed._replace(query=urlencode(qs)))


def load_sync_state(state_path):
    if not state_path or not os.path.exists(state_path):
        return {}
    try:
        with open(state_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def save_sync_state(state_path, count, now_ts=None):
    if not state_path:
        return
    ts = float(now_ts if now_ts is not None else time.time())
    os.makedirs(os.path.dirname(state_path) or ".", exist_ok=True)
    payload = {
        "last_synced_at": ts,
        "last_synced_iso": datetime.fromtimestamp(ts, JST).isoformat(timespec="seconds"),
        "count": int(count),
    }
    tmp = f"{state_path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=2)
    os.replace(tmp, state_path)


def should_skip_by_interval(state_path, min_interval_hours, now_ts=None):
    """前回同期からの経過時間が min_interval_hours 未満ならスキップすべきと判定する"""
    if min_interval_hours <= 0:
        return False, None
    state = load_sync_state(state_path)
    last_ts = state.get("last_synced_at")
    if not isinstance(last_ts, (int, float)) or last_ts <= 0:
        return False, None
    now = float(now_ts if now_ts is not None else time.time())
    elapsed_hours = max(0.0, (now - float(last_ts)) / 3600.0)
    return elapsed_hours < float(min_interval_hours), elapsed_hours


def build_following_payload(handles, updated_at=None):
    """following.json に保存する正規化・重複排除済み JSON dict を構築する"""
    dedup = {}
    for raw in handles or []:
        h = normalize_handle(raw)
        if h:
            dedup.setdefault(h.lower(), h)
    sorted_handles = sorted(dedup.values(), key=lambda s: s.lower())
    ts_str = updated_at or datetime.now(JST).isoformat(timespec="seconds")
    return {
        "following_users": sorted_handles,
        "count": len(sorted_handles),
        "updated_at": ts_str,
    }


def upload_following_json_to_gist(fav_gist_id, payload):
    """
    GitHub REST API PATCH で FAVORITE_GIST_ID 内の following.json のみを原子的に作成/更新する。
    favorites.json には一切触れないため競合しない。
    """
    content = json.dumps(payload, ensure_ascii=False, indent=2)
    api_body = {"files": {"following.json": {"content": content}}}
    fd, tmp = tempfile.mkstemp(suffix=".json", prefix="following_patch_")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(api_body, f, ensure_ascii=False)
        res = subprocess.run(
            ["gh", "api", "-X", "PATCH", f"gists/{fav_gist_id}", "--input", tmp],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"gh api PATCH gists/{fav_gist_id} failed: {res.stderr.strip()}")
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def fetch_x_following_handles(
    auth_path=DEFAULT_AUTH_PATH,
    headless=True,
    max_pages=500,
    max_runtime=600,
    request_delay=0.25,
    self_handle=None,
):
    """
    Playwright + data/auth.json を使ってログイン中 X アカウントのフォロー一覧を全件取得する。
    初回リクエストの GraphQL URL・ヘッダーをキャプチャし、Bottom カーソルで直接ページングする
    （50件/req・500 req/15min 枠のため 7,000 件超でも約 1 分で全件取得可能）。
    戻り値: (handles_list, rate_limited: bool)
    """
    if not os.path.exists(auth_path):
        raise FileNotFoundError(f"Auth file not found: {auth_path}")

    from playwright.sync_api import sync_playwright

    collected = {}  # lower -> canonical
    rate_limited = False
    captured_first = {}

    def _add_handles(handles):
        added = 0
        for h in handles:
            nh = normalize_handle(h)
            if nh and nh.lower() not in collected:
                collected[nh.lower()] = nh
                added += 1
        return added

    with sync_playwright() as p:
        browser = p.chromium.launch(
            headless=headless,
            args=[
                "--disable-blink-features=AutomationControlled",
                "--no-sandbox",
                "--disable-setuid-sandbox",
                "--disable-dev-shm-usage",
            ],
        )
        context = browser.new_context(
            storage_state=auth_path,
            viewport={"width": 1280, "height": 900},
            locale="ja-JP",
        )
        # 低スペック環境でのタイムアウト・メモリ消費を防ぐため不要なメディア系リソースを遮断
        context.route(
            "**/*",
            lambda route: route.abort()
            if route.request.resource_type in ("image", "media", "font")
            else route.continue_(),
        )
        page = context.new_page()

        def _on_response(response):
            nonlocal rate_limited
            url = response.url
            if "/i/api/graphql/" not in url or "Following?" not in url:
                return
            if response.status == 429:
                rate_limited = True
                print("⚠️ X API Rate limit (429) hit on initial Following request.", file=sys.stderr)
                return
            if response.status != 200 or "url" in captured_first:
                return
            try:
                body = response.json()
                req_headers = {
                    k: v
                    for k, v in response.request.headers.items()
                    if k.lower()
                    in (
                        "authorization",
                        "x-csrf-token",
                        "x-twitter-active-user",
                        "x-twitter-auth-type",
                        "x-twitter-client-language",
                        "content-type",
                    )
                }
                captured_first["url"] = url
                captured_first["headers"] = req_headers
                captured_first["body"] = body
            except Exception:
                pass

        page.on("response", _on_response)

        try:
            target_handle = normalize_handle(self_handle)
            if not target_handle:
                page.goto("https://x.com/home", wait_until="domcontentloaded", timeout=45000)
                page.wait_for_timeout(3000)
                if "/login" in page.url or "/i/flow/login" in page.url:
                    raise RuntimeError("X session is not authenticated (redirected to login).")
                profile_link = page.locator('a[data-testid="AppTabBar_Profile_Link"]').first
                profile_link.wait_for(state="attached", timeout=30000)
                href = profile_link.get_attribute("href") or ""
                target_handle = normalize_handle(href.strip("/").split("/")[0])
                if not target_handle:
                    raise RuntimeError(f"Could not resolve own handle from profile link: {href!r}")

            following_url = f"https://x.com/{target_handle}/following"
            print("🔎 Opening X Following list and capturing GraphQL cursor...")
            page.goto(following_url, wait_until="domcontentloaded", timeout=45000)

            # 初回 Following GraphQL レスポンス待機（最大30秒）
            for _ in range(60):
                if "url" in captured_first or rate_limited:
                    break
                page.wait_for_timeout(500)

            if rate_limited:
                return [], True
            if "url" not in captured_first:
                raise RuntimeError("Failed to capture initial X GraphQL Following response.")

            template_url = captured_first["url"]
            req_headers = captured_first["headers"]
            first_body = captured_first["body"]
            _add_handles(extract_following_handles_from_graphql(first_body))
            collected.pop(target_handle.lower(), None)

            cursor = extract_bottom_cursor_from_graphql(first_body)
            seen_cursors = set()
            start_t = time.time()
            empty_pages = 0
            print(f"  [page 1] collected {len(collected)} following account(s)...")

            for page_num in range(2, max_pages + 1):
                if not cursor or cursor in seen_cursors:
                    print(f"✅ Reached end of Following list at page {page_num - 1} (total={len(collected)}).")
                    break
                if max_runtime > 0 and (time.time() - start_t) >= max_runtime:
                    print(f"⏱️ Reached max runtime ({max_runtime}s) at page {page_num - 1}.")
                    rate_limited = True  # 部分取得での上書きを防止
                    break

                seen_cursors.add(cursor)
                next_url = build_following_graphql_url(template_url, cursor, count=50)
                res = page.evaluate(
                    """async ({url, headers}) => {
                        const r = await fetch(url, {headers, credentials: 'include'});
                        const remaining = r.headers.get('x-rate-limit-remaining');
                        const body = r.ok ? await r.json() : null;
                        return {status: r.status, remaining, body};
                    }""",
                    {"url": next_url, "headers": req_headers},
                )
                status = res.get("status", 0)
                if status == 429:
                    rate_limited = True
                    print(f"⚠️ X API Rate limit (429) hit at page {page_num}.", file=sys.stderr)
                    break
                if status != 200 or not res.get("body"):
                    print(f"⚠️ Unexpected HTTP {status} at page {page_num}. Aborting safely.", file=sys.stderr)
                    rate_limited = True
                    break

                body = res["body"]
                page_handles = extract_following_handles_from_graphql(body)
                added = _add_handles(page_handles)
                collected.pop(target_handle.lower(), None)

                next_cursor = extract_bottom_cursor_from_graphql(body)
                if len(page_handles) == 0 or added == 0:
                    empty_pages += 1
                    if empty_pages >= 2 or not next_cursor:
                        print(f"✅ Reached end of Following list at page {page_num} (total={len(collected)}).")
                        break
                else:
                    empty_pages = 0

                if page_num % 10 == 0:
                    rem = res.get("remaining")
                    print(f"  [page {page_num}] collected {len(collected)} following account(s) (rate_remaining={rem})...")

                cursor = next_cursor
                if request_delay > 0:
                    page.wait_for_timeout(int(request_delay * 1000))
        finally:
            context.close()
            browser.close()

    return list(collected.values()), rate_limited


def parse_args():
    p = argparse.ArgumentParser(
        description="Sync logged-in X account's following list to following.json in FAVORITE_GIST_ID."
    )
    p.add_argument("--auth", default=DEFAULT_AUTH_PATH, help="Playwright auth JSON path (default: data/auth.json)")
    p.add_argument("--state-file", default=DEFAULT_STATE_PATH, help="Sync interval state JSON path")
    p.add_argument(
        "--min-interval-hours",
        type=float,
        default=6.0,
        help="Skip sync if last sync was within this many hours (0 = always run)",
    )
    p.add_argument("--force", action="store_true", help="Ignore interval and previous-count safety check")
    p.add_argument("--dry-run", action="store_true", help="Fetch from X without updating Gist")
    p.add_argument("--no-headless", action="store_true", help="Show browser window")
    p.add_argument("--max-pages", type=int, default=500, help="Max GraphQL pages (50 accounts/page)")
    p.add_argument("--max-runtime", type=int, default=600)
    p.add_argument("--request-delay", type=float, default=0.25, help="Delay seconds between GraphQL page requests")
    p.add_argument("--self-handle", default=None, help="Optional own X handle (auto-detected if omitted)")
    return p.parse_args()


def main():
    args = parse_args()
    load_env_defaults()

    if not args.force:
        skip, elapsed = should_skip_by_interval(args.state_file, args.min_interval_hours)
        if skip:
            print(
                f"⏭️ X following list synced {elapsed:.1f}h ago "
                f"(< {args.min_interval_hours}h). Skipping."
            )
            return

    _, fav_gist_id = resolve_platform_gists("x")
    if not args.dry_run and not fav_gist_id:
        print("❌ Error: FAVORITE_GIST_ID is required to upload following.json.", file=sys.stderr)
        sys.exit(1)

    handles, rate_limited = fetch_x_following_handles(
        auth_path=args.auth,
        headless=not args.no_headless,
        max_pages=args.max_pages,
        max_runtime=args.max_runtime,
        request_delay=args.request_delay,
        self_handle=args.self_handle,
    )

    if rate_limited:
        print("🚨 Aborting following.json upload due to X API rate limit (429) to avoid partial overwrite.", file=sys.stderr)
        sys.exit(42)

    payload = build_following_payload(handles)
    count = payload["count"]
    print(f"📋 Collected {count} following account(s).")

    if count == 0:
        print("⚠️ Collected 0 following accounts. Refusing to overwrite following.json.", file=sys.stderr)
        sys.exit(1)

    prev_state = load_sync_state(args.state_file)
    prev_count = int(prev_state.get("count") or 0)
    if not args.force and prev_count >= 20 and count < int(prev_count * 0.5):
        print(
            f"🚨 Safety block: following count dropped sharply ({prev_count} -> {count}). "
            "Pass --force if this drop is intentional.",
            file=sys.stderr,
        )
        sys.exit(1)

    if args.dry_run:
        print("🔍 Dry-run mode: following.json was not uploaded.")
        return

    upload_following_json_to_gist(fav_gist_id, payload)
    save_sync_state(args.state_file, count)
    print(f"✅ Updated following.json in FAVORITE_GIST_ID ({count} accounts).")


if __name__ == "__main__":
    main()
