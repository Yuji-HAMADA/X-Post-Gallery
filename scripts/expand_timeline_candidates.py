#!/usr/bin/env python3
"""
タイムライン上のポストからXアカウントを自動収集し、ギャラリーを拡張するスクリプト。

【仕様】
1. タイムライン（https://x.com/home）にアクセスし、10スクロールでアカウントを収集。
2. タイムライン上およびポスト内の広告（Ad）は完全に除外。
3. 10スクロールで収集した各アカウントに対して最新300ポスト分の画像収集を実行:
   - 既存アカウントの場合: --stop-on-existing で読み込み、既存ギャラリー（Favorite/User）を維持。
   - 新規アカウントの場合: --is-candidate で読み込み、「Candidate」ギャラリーに新規登録。
4. 画像収集が完了したらホーム画面をリロードし、再び10スクロールのアカウント収集へ戻ってループを継続。
"""

import re
import asyncio
import json
import os
import random
import signal
import sys
import argparse
import subprocess
import tempfile
import time
from playwright.async_api import async_playwright

sys.path.append(os.path.dirname(os.path.abspath(__file__)))
from append_to_gist import (
    GITHUB_AUTH_EXIT_CODE,
    count_pending_master_updates,
    flush_pending_master_updates,
    is_github_auth_error,
    save_master_cache_file,
)
from shared_browser import (
    DEFAULT_BROWSER_RESTART_EVERY,
    LIGHTWEIGHT_CHROMIUM_ARGS,
    SharedChromiumServer,
    connect_shared_cdp_context,
    enable_native_cdp_resource_blocking,
)
from adaptive_cooldown import (
    compute_adaptive_account_cooldown,
    compute_x_429_wait_seconds,
    normalize_x_endpoint_name,
    update_x_rate_limit_state,
)
from extract_media import AUTH_PATH, DATA_DIR, dismiss_modals, enable_fast_resource_blocking, wait_for_timeline
from extract_instagram_media import AUTH_PATH as IG_AUTH_PATH, extract_posts_from_payload as extract_ig_posts_from_payload
from extract_tiktok_media import (
    AUTH_PATH as TIKTOK_AUTH_PATH,
    OUTPUT_FILE as TIKTOK_OUTPUT_FILE,
    USER_AGENT as TIKTOK_USER_AGENT,
    advance_tiktok_feed,
    extract_items_from_payload as extract_tt_items_from_payload,
    is_allowed_tiktok_api_url,
    jittered_sleep_seconds as tiktok_jittered_sleep,
    enable_fast_resource_blocking as enable_tt_resource_blocking,
    to_archive_tweet_format as tt_to_archive_tweet_format,
    write_tweets_output as tt_write_tweets_output,
)
from master_freshness import extract_master_media_timestamps, is_user_stale

EXTRACT_ACCOUNTS_JS = """() => {
    const articles = document.querySelectorAll('article');
    const accounts = [];
    const adKeywords = ['広告', 'ad', 'sponsored', 'プロモーション', 'promoted'];

    articles.forEach(article => {
        // --- 広告（プロモーションポスト）の除外チェック ---
        // テキストによる判定: ポスト要素内のテキストに「プロモーション」または「Promoted」が含まれる場合
        // ※ [data-testid="placementTracking"] はXの動画プレイヤーラッパー要素にも付与されるため属性単体では除外しない
        const articleText = (article.innerText || '').toLowerCase();
        if (articleText.includes('プロモーション') || articleText.includes('promoted')) return;

        // バッジ、span、svg、テキストから広告判定
        const adBadges = article.querySelectorAll('[data-testid="badge"], span, svg');
        let isAd = false;
        for (const badge of adBadges) {
            const txt = (badge.innerText || badge.getAttribute('aria-label') || '').trim().toLowerCase();
            if (adKeywords.some(kw => txt === kw || txt.startsWith(kw + ' ') || txt.endsWith(' ' + kw))) {
                isAd = true;
                break;
            }
        }
        if (isAd) return;

        // 2. ユーザー名の抽出（タイムスタンプリンクを最優先）
        let username = '';
        const timeEl = article.querySelector('time');
        const timeLink = timeEl ? timeEl.closest('a') : article.querySelector('a:has(time)');
        if (timeLink) {
            const href = timeLink.getAttribute('href') || '';
            const m = href.match(/\\/([^\\/]+)\\/status\\/\\d+/);
            if (m && m[1] !== 'home' && m[1] !== 'explore' && m[1] !== 'i') {
                username = m[1];
            }
        }

        // フォールバック: statusリンク
        if (!username) {
            const statusLinks = article.querySelectorAll('a[href*="/status/"]');
            for (const link of statusLinks) {
                if (link.closest('[data-testid="quotedTweet"]')) continue;
                const href = link.getAttribute('href') || '';
                const m = href.match(/\\/([^\\/]+)\\/status\\/\\d+/);
                if (m && m[1] !== 'home' && m[1] !== 'explore' && m[1] !== 'i') {
                    username = m[1];
                    break;
                }
            }
        }

        if (username) {
            accounts.push(username);
        }
    });

    return accounts;
}"""

def load_master_gist_id():
    """環境変数または.envファイルからMASTER_GIST_IDを取得"""
    gid = os.environ.get("MASTER_GIST_ID")
    if gid:
        return gid.strip()

    env_paths = [".env", os.path.join(os.path.dirname(__file__), "..", ".env")]
    for ep in env_paths:
        if os.path.exists(ep):
            try:
                with open(ep, "r", encoding="utf-8") as f:
                    for line in f:
                        line = line.strip()
                        if line.startswith("MASTER_GIST_ID="):
                            return line.split("=", 1)[1].strip().strip('"').strip("'")
            except Exception:
                pass
    return None

def fetch_master_data(gist_id):
    """マスターGistの生JSONデータを取得して返す"""
    if not gist_id:
        return {}
    candidate_files = ["data.json", "gallary_data.json"]
    data = None

    # 1. GitHub API + raw_url 経由での取得（大容量JSON対応）
    try:
        res = subprocess.run(
            ["gh", "api", f"gists/{gist_id}"],
            capture_output=True, text=True, check=True
        )
        gist_meta = json.loads(res.stdout)
        files = gist_meta.get("files", {})
        for fn in candidate_files:
            if fn not in files:
                continue
            file_info = files[fn] or {}
            if not file_info.get("truncated") and isinstance(file_info.get("content"), str):
                try:
                    data = json.loads(file_info["content"])
                    if data:
                        break
                except Exception:
                    pass
            if file_info.get("raw_url"):
                dl = subprocess.run(
                    ["curl", "-sf", "-L", file_info["raw_url"]],
                    capture_output=True, text=True, check=True
                )
                data = json.loads(dl.stdout.strip())
                if data:
                    break
    except Exception as e:
        err_stderr = (getattr(e, "stderr", None) or "").strip()
        if is_github_auth_error(err_stderr):
            print(
                f"🚨 GitHub API authentication failed (HTTP 401 / Bad credentials) while fetching Master Gist {gist_id}: "
                f"{err_stderr}\n"
                f"   Check GH_TOKEN / GITHUB_TOKEN in .env or shell environment (`gh auth status`).",
                file=sys.stderr,
            )
            sys.exit(GITHUB_AUTH_EXIT_CODE)
        # 2. フォールバック: gh gist view
        for fn in candidate_files:
            try:
                res = subprocess.run(
                    ["gh", "gist", "view", gist_id, "-f", fn],
                    capture_output=True, text=True, check=True
                )
                data = json.loads(res.stdout.strip())
                if data:
                    break
            except Exception as view_err:
                view_stderr = (getattr(view_err, "stderr", None) or "").strip()
                if is_github_auth_error(view_stderr):
                    print(
                        f"🚨 GitHub API authentication failed (HTTP 401 / Bad credentials) while viewing Master Gist {gist_id}: "
                        f"{view_stderr}\n"
                        f"   Check GH_TOKEN / GITHUB_TOKEN in .env or shell environment (`gh auth status`).",
                        file=sys.stderr,
                    )
                    sys.exit(GITHUB_AUTH_EXIT_CODE)
                continue

    return data if isinstance(data, dict) else {}


def extract_user_gists_from_master_data(data):
    """マスターGistの生データから全既存ユーザー一覧（user_gists/tweets/users）を抽出する"""
    if not isinstance(data, dict):
        return {}

    user_map = {}
    if "user_gists" in data and isinstance(data["user_gists"], dict):
        user_map.update(data["user_gists"])
    if "users" in data and isinstance(data["users"], dict):
        for u in data["users"].keys():
            if u not in user_map:
                user_map[u] = {}
    if "tweets" in data and isinstance(data["tweets"], list):
        for t in data["tweets"]:
            u = t.get("username")
            if u and u not in user_map:
                user_map[u] = {}
    return user_map


def fetch_master_user_gists(gist_id):
    """マスターGistから現在の全既存ユーザー一覧（user_gists/tweets/users）を取得して返す"""
    return extract_user_gists_from_master_data(fetch_master_data(gist_id))


def extract_fresh_existing_users(master_data, min_stale_days, now_ms=None):
    """
    Master Gist の最終メディア更新日時（未設定時は代表ポストの最終投稿日時）から
    min_stale_days 日未満の既存アカウント名（小文字）の集合を返す。
    """
    if not min_stale_days or min_stale_days <= 0 or not isinstance(master_data, dict):
        return set()
    ts_map = extract_master_media_timestamps(master_data)
    fresh = set()
    for username_lower in ts_map.keys():
        stale, _, _ = is_user_stale(
            username_lower,
            ts_map,
            min_stale_days,
            now_ms=now_ms,
            require_timestamp=False,
        )
        if not stale:
            fresh.add(username_lower)
    return fresh

def parse_args():
    parser = argparse.ArgumentParser(description="Timeline Candidate Account Collector")
    parser.add_argument("-g", "--gist-id", default=None, help="Master Gist ID (defaults to MASTER_GIST_ID env)")
    parser.add_argument("--platform", choices=["x", "instagram", "tiktok"], default=os.environ.get("PLATFORM", "x").lower(),
                        help="Platform to crawl: x, instagram, or tiktok (default: x)")
    parser.add_argument("-n", "--num", type=int, default=300, help="Number of tweets to fetch for new accounts (default: 300)")
    parser.add_argument("--num-existing", type=int, default=500, help="Number of tweets to fetch for existing accounts (default: 500)")
    parser.add_argument("--timeline-url", default=None, help="Timeline URL to scrape (defaults to x.com/home, instagram.com/, or tiktok.com/foryou)")
    parser.add_argument("--scroll-batch-size", type=int, default=10, help="Number of scrolls per collection batch (default: 10)")
    parser.add_argument("--max-cycles", type=int, default=None, help="Maximum number of reload-and-collect cycles (default: unlimited)")
    parser.add_argument("--max-total-accounts", type=int, default=None, help="Max total accounts to process")
    parser.add_argument("--new-accounts-only", action="store_true",
                        help="Collect and process only brand-new accounts not yet in Master Gist")
    parser.add_argument("--min-stale-days", type=float, default=0.0,
                        help="Skip existing accounts whose Master Gist last post/media update is < DAYS old (default: 0 = disabled)")
    parser.add_argument("--max-new-accounts", type=int, default=None,
                        help="Max new accounts to collect per batch (stops early before scroll-batch-size when reached)")
    parser.add_argument("--rate-limit-wait", type=int, default=int(os.environ.get("RATE_LIMIT_WAIT", 900)),
                        help="Seconds to wait when rate limited (code 42, default: 900s / 15m)")
    parser.add_argument("--account-cooldown", type=int, default=3,
                        help="Cooldown seconds between processing accounts (default: 3s)")
    parser.add_argument("--account-cooldown-jitter", type=int, default=0,
                        help="Max random extra cooldown seconds (0..N) added to --account-cooldown (default: 0s)")
    parser.add_argument("--adaptive-cooldown", action="store_true",
                        help="Dynamically minimize inter-account cooldown using live X rate-limit headers and rolling GitHub Gist edit budget")
    parser.add_argument("--master-flush-every", type=int, default=10,
                        help="Batch Master Gist updates and flush every N accounts, at cycle end, and on Ctrl-C (0 = cycle end/interrupt only, -1 = immediate per-account update, default: 10)")
    parser.add_argument("--classify-and-prune", action="store_true",
                        help="Classify newly fetched posts (real/anime/other) and auto-prune 'other' for existing non-Candidate accounts")
    parser.add_argument("--browser-restart-every", type=int, default=DEFAULT_BROWSER_RESTART_EVERY,
                        help=f"Restart shared Chromium CDP browser every N accounts to prevent memory buildup (0 = disabled, default: {DEFAULT_BROWSER_RESTART_EVERY})")
    parser.add_argument("--no-headless", action="store_true", help="Run browser in headful mode")
    args = parser.parse_args()
    if not args.timeline_url:
        if args.platform == "instagram":
            args.timeline_url = "https://www.instagram.com/"
        elif args.platform == "tiktok":
            args.timeline_url = "https://www.tiktok.com/foryou"
        else:
            args.timeline_url = "https://x.com/home"
    return args

async def restart_shared_cdp_session(
    p,
    *,
    old_server,
    old_page,
    auth_path,
    headless,
    response_handler=None,
):
    """
    共有 Chromium CDP サーバーをクリーンに再起動し、新しい (server, ws_url, browser, context, page) を返す。
    N3060 等の低メモリ環境での長時間巡回による Chromium メモリリーク蓄積を防ぐ。
    """
    if response_handler is not None and old_page is not None:
        try:
            old_page.remove_listener("response", response_handler)
        except Exception:
            pass
    if old_page is not None:
        try:
            await old_page.unroute_all(behavior="ignoreErrors")
        except Exception:
            pass
        try:
            await old_page.close()
        except Exception:
            pass
    if old_server is not None:
        old_server.close()

    new_server = SharedChromiumServer(
        p.chromium.executable_path,
        headless=headless,
    )
    try:
        new_ws_url = new_server.start()
        new_browser, new_context = await connect_shared_cdp_context(
            p,
            new_ws_url,
            auth_path=auth_path,
        )
        new_page = await new_context.new_page()
        try:
            await new_page.set_viewport_size({"width": 1280, "height": 900})
        except Exception:
            pass
        if await enable_native_cdp_resource_blocking(new_context, new_page) is None:
            await enable_fast_resource_blocking(new_page)
        if response_handler is not None:
            new_page.on("response", response_handler)
        try:
            await new_page.goto("about:blank", wait_until="commit", timeout=5000)
        except Exception:
            pass
        return new_server, new_ws_url, new_browser, new_context, new_page
    except Exception:
        new_server.close()
        raise


def is_x_home_rate_limit_url(url):
    """X ホームタイムライン取得に必須の GraphQL エンドポイントか判定する（ViewerBadgeCounts 等の周辺APIを除外）"""
    res_url = (url or "").split("?", 1)[0].lower()
    return "/i/api/graphql/" in res_url and (
        res_url.endswith("/hometimeline") or res_url.endswith("/homelatesttimeline")
    )


async def _log_scroll_stall_diagnostics(page, scroll_idx, scroll_batch_size):
    """スクロール停止時に原因特定用の最小診断ログを1行出力する"""
    try:
        diag = await page.evaluate("""() => ({
            url: window.location.href,
            articles: document.querySelectorAll('article').length,
            scrollY: Math.round(window.scrollY || 0),
            scrollH: Math.round((document.documentElement && document.documentElement.scrollHeight) || 0),
            text: (document.body ? document.body.innerText : '').replace(/\\s+/g, ' ').trim().slice(0, 120)
        })""")
        if isinstance(diag, dict):
            print(
                f"  ℹ️ Stall diagnostics (scroll {scroll_idx}/{scroll_batch_size}): "
                f"url={diag.get('url')} articles={diag.get('articles')} "
                f"scrollY={diag.get('scrollY')}/{diag.get('scrollH')} "
                f"text={diag.get('text')!r}"
            )
    except Exception:
        pass


async def collect_batch_accounts(page, scroll_batch_size=10, excluded_accounts_lower=None, scroll_delay=1.5, max_accounts=None, max_stalls=3):
    """指定スクロール回数分のアカウントを広告除外しながら収集して返す（max_accounts 到達時は早期終了）"""
    excluded = excluded_accounts_lower or set()
    batch_accounts = []
    batch_set = set()

    # 初期表示のアカウント抽出
    await dismiss_modals(page)
    try:
        initial_extracted = await page.evaluate(EXTRACT_ACCOUNTS_JS)
        for acc in initial_extracted:
            acc_clean = acc.strip().lstrip("@")
            acc_lower = acc_clean.lower()
            if acc_clean and acc_lower not in excluded and acc_lower not in batch_set:
                batch_set.add(acc_lower)
                batch_accounts.append(acc_clean)
                print(f"  🎯 Found account from initial view: @{acc_clean} (Batch total: {len(batch_accounts)})")
                if max_accounts and len(batch_accounts) >= max_accounts:
                    print(f"🛑 Reached max accounts limit ({max_accounts}) on initial view.")
                    return batch_accounts[:max_accounts]
    except Exception as e:
        print(f"⚠️ Initial extraction warning: {e}")

    stalls = 0
    for scroll_idx in range(1, scroll_batch_size + 1):
        if max_accounts and len(batch_accounts) >= max_accounts:
            break

        # スクロール実行
        prev_scroll_y = await page.evaluate("window.scrollY")
        await page.mouse.wheel(0, 2000)
        await asyncio.sleep(scroll_delay)
        curr_scroll_y = await page.evaluate("window.scrollY")

        # 広告除外してアカウント抽出
        try:
            extracted_batch = await page.evaluate(EXTRACT_ACCOUNTS_JS)
        except Exception as e:
            print(f"⚠️ Extraction evaluate warning: {e}")
            extracted_batch = []

        new_count = 0
        for acc in extracted_batch:
            acc_clean = acc.strip().lstrip("@")
            acc_lower = acc_clean.lower()
            if acc_clean and acc_lower not in excluded and acc_lower not in batch_set:
                batch_set.add(acc_lower)
                batch_accounts.append(acc_clean)
                new_count += 1
                print(f"  🎯 Found account (scroll {scroll_idx}/{scroll_batch_size}): @{acc_clean} (Batch total: {len(batch_accounts)})")
                if max_accounts and len(batch_accounts) >= max_accounts:
                    print(f"🛑 Reached max accounts limit ({max_accounts}) at scroll {scroll_idx}/{scroll_batch_size}.")
                    return batch_accounts[:max_accounts]

        if curr_scroll_y == prev_scroll_y and new_count == 0:
            # スクロール停止時のみモーダル解除＋window.scrollByフォールバックで再試行
            stalls += 1
            await dismiss_modals(page)
            try:
                await page.evaluate("window.scrollBy(0, 2000)")
            except Exception:
                pass
            await page.mouse.wheel(0, 2000)
            await asyncio.sleep(scroll_delay)
            retry_scroll_y = await page.evaluate("window.scrollY")
            if retry_scroll_y != curr_scroll_y:
                stalls = 0
                continue
            if stalls >= max_stalls:
                print(f"⏳ Cannot scroll down further at scroll {scroll_idx}/{scroll_batch_size} (after {stalls} stalls).")
                await _log_scroll_stall_diagnostics(page, scroll_idx, scroll_batch_size)
                break
        else:
            stalls = 0

    return batch_accounts[:max_accounts] if max_accounts else batch_accounts

def process_account(
    gist_id,
    username,
    num,
    is_existing,
    platform="x",
    pending_master_file=None,
    classify_and_prune=False,
    master_cache_file=None,
    cdp_url=None,
):
    """
    既存/新規アカウントに応じて append_to_gist.py を呼び出す。
    - 既存アカウント: --stop-on-existing (既存ギャラリー所属維持、classify_and_prune 指定時は分類＆other自動削除)
    - 新規アカウント: --is-candidate (Candidateギャラリー登録、分類＆削除は対象外)
    """
    python_bin = sys.executable
    append_script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "append_to_gist.py")

    cmd = [python_bin, append_script, "-g", gist_id, "-u", username, "-n", str(num), "--skip-queue-check"]
    if platform in ("instagram", "tiktok"):
        cmd.extend(["--platform", platform])
    if pending_master_file:
        cmd.extend(["--pending-master-file", pending_master_file])
    if master_cache_file:
        cmd.extend(["--master-cache-file", master_cache_file])
    if cdp_url and platform == "x":
        cmd.extend(["--cdp-url", cdp_url])
    if is_existing:
        print(f"\n📂 Processing EXISTING account: @{username} (Stop on existing: Yes, Keep Gallery: Yes)")
        cmd.append("-s")
        if classify_and_prune:
            cmd.append("--classify-and-prune")
    else:
        print(f"\n✨ Processing NEW account: @{username} (Candidate Gallery: Yes)")
        cmd.append("--is-candidate")

    res = subprocess.run(cmd)
    return res.returncode


async def _collect_instagram_ssr_usernames(page, ig_feed_usernames):
    """初期HTML内の Relay SSR JSON からユーザー名を回収して ig_feed_usernames へ追記する"""
    try:
        ssr_texts = await page.evaluate("""() => {
            const out = [];
            for (const s of document.querySelectorAll('script[type="application/json"]')) {
                const t = s.textContent || '';
                if (t.includes('"image_versions2"') || t.includes('"carousel_media"') || t.includes('"display_uri"')) {
                    out.push(t);
                }
            }
            return out;
        }""")
        for ssr_t in ssr_texts:
            try:
                for post in extract_ig_posts_from_payload(json.loads(ssr_t), source="ssr_json"):
                    if post.get("username"):
                        ig_feed_usernames.append(post["username"])
            except Exception:
                pass
    except Exception:
        pass


AUTH_RECOVERY_HINTS = {
    "instagram": "./.venv/bin/python scripts/poc_extract_instagram.py --save-auth",
    "tiktok": "./.venv/bin/python scripts/poc_extract_tiktok.py --save-auth",
    "x": "Re-generate data/auth.json with a logged-in X session",
}


async def detect_timeline_auth_error(page, platform):
    """タイムライン読み込み直後にセッション切れ・ログイン画面・認証チャレンジを検知して理由文字列を返す"""
    url = (getattr(page, "url", "") or "").lower()
    if platform == "instagram":
        if any(tok in url for tok in ("/accounts/login", "/challenge/", "/checkpoint/")):
            return f"Instagram login/challenge redirect detected ({page.url})"
        try:
            dom = await page.evaluate("""() => {
                const hasPassword = !!document.querySelector('input[type="password"], input[name="password"]');
                const hasLoginInput = !!document.querySelector('input[name="username"], input[name="email"]');
                const articles = document.querySelectorAll('article').length;
                const hasInbox = !!document.querySelector('a[href*="/direct/inbox"]');
                const text = (document.body ? document.body.innerText : '').toLowerCase();
                return { hasPassword, hasLoginInput, articles, hasInbox, text: text.slice(0, 600) };
            }""")
        except Exception:
            dom = {}
        if isinstance(dom, dict):
            text = dom.get("text") or ""
            has_login_copy = any(
                k in text
                for k in ("log into instagram", "instagramにログイン", "forgot password?", "パスワードを忘れた場合")
            )
            if (dom.get("hasPassword") and (dom.get("hasLoginInput") or has_login_copy)) and not dom.get("articles") and not dom.get("hasInbox"):
                return f"Instagram login screen detected on root URL ({page.url}) - session expired"
    elif platform == "tiktok":
        if "/login" in url:
            return f"TikTok login redirect detected ({page.url})"
        try:
            dom = await page.evaluate("""() => {
                const t = (document.body ? document.body.innerText : '').toLowerCase();
                const hasCaptcha = t.includes('verify to continue') || t.includes('drag the slider')
                    || t.includes('認証を完了') || !!document.querySelector('[id*="captcha"], [class*="captcha-verify"]');
                const hasLoginButton = !!document.querySelector('[data-e2e="top-login-button"], [data-e2e="nav-login-button"]')
                    || [...document.querySelectorAll('button, a')].some(el => {
                        const txt = (el.innerText || '').trim().toLowerCase();
                        return txt === 'log in' || txt === 'ログイン';
                    });
                const hasProfileNav = !!document.querySelector('[data-e2e="nav-profile"], [data-e2e="profile-icon"], [data-e2e="inbox-icon"]');
                const hasFeedItems = !!document.querySelector('[data-e2e="recommend-list-item-container"], [data-e2e="feed-video"]');
                return { hasCaptcha, hasLoginButton, hasProfileNav, hasFeedItems };
            }""")
        except Exception:
            dom = {}
        if dom is True or (isinstance(dom, dict) and dom.get("hasCaptcha")):
            return f"TikTok CAPTCHA/verification challenge detected ({page.url})"
        # /following・/friends はログイン必須だが TikTok は /login へリダイレクトせず未ログイン画面のままになる
        if (
            isinstance(dom, dict)
            and any(tok in url for tok in ("/following", "/friends"))
            and dom.get("hasLoginButton")
            and not dom.get("hasProfileNav")
            and not dom.get("hasFeedItems")
        ):
            return f"TikTok logged-out state detected on {page.url} (session expired or invalid)"
    else:
        if "/i/flow/login" in url or url.rstrip("/").endswith("/login"):
            return f"X login redirect detected ({page.url})"
    return None


def _print_auth_error_banner(platform, reason):
    hint = AUTH_RECOVERY_HINTS.get(platform, "Refresh the platform auth JSON file")
    print("\n" + "!" * 60, file=sys.stderr)
    print(f"🚨 AUTH / SESSION EXPIRED ({platform.upper()}): {reason}", file=sys.stderr)
    print(f"🔑 Re-authenticate and update auth session: {hint}", file=sys.stderr)
    print("!" * 60 + "\n", file=sys.stderr)


async def collect_instagram_batch_accounts(page, ig_feed_usernames, scroll_batch_size=10, excluded_accounts_lower=None, max_accounts=None):
    """Instagram ホームフィードの SSR JSON + GraphQL 応答からアカウントを収集する"""
    excluded = excluded_accounts_lower or set()
    batch_accounts = []
    batch_set = set()

    def _drain():
        raw_seen = 0
        added = 0
        while ig_feed_usernames:
            raw_seen += 1
            acc = ig_feed_usernames.pop(0).strip().lstrip("@")
            acc_lower = acc.lower()
            if acc and acc_lower not in excluded and acc_lower not in batch_set:
                batch_set.add(acc_lower)
                batch_accounts.append(acc)
                added += 1
                print(f"  🎯 Found Instagram account: @{acc} (Batch total: {len(batch_accounts)})")
                if max_accounts and len(batch_accounts) >= max_accounts:
                    break
        return raw_seen, added

    # 初期 SSR JSON からもユーザー名を回収
    await _collect_instagram_ssr_usernames(page, ig_feed_usernames)
    init_raw, _ = _drain()

    # ホームフィードが Instagram 側の一時エラー (500 / エラー画面) で空の場合、?variant=following へ自動フォールバック
    if init_raw == 0:
        try:
            body_text = await page.inner_text("body")
        except Exception:
            body_text = ""
        has_feed_error = any(
            msg in body_text
            for msg in ("エラーが発生しました", "ページを読み込めませんでした", "Something went wrong", "Couldn't load")
        )
        if has_feed_error and "variant=following" not in page.url:
            print("⚠️ Instagram home feed returned an error page. Falling back to Following feed (?variant=following)...")
            ig_feed_usernames.clear()
            try:
                await page.goto("https://www.instagram.com/?variant=following", wait_until="domcontentloaded", timeout=45000)
                await page.wait_for_timeout(4000)
                await _collect_instagram_ssr_usernames(page, ig_feed_usernames)
                _drain()
            except Exception as e:
                print(f"⚠️ Following feed fallback warning: {e}")

    stalls = 0
    MAX_STALLS = 3
    for scroll_idx in range(1, scroll_batch_size + 1):
        if max_accounts and len(batch_accounts) >= max_accounts:
            print(f"🛑 Reached max accounts limit ({max_accounts}) before scroll {scroll_idx}/{scroll_batch_size}.")
            break
        prev_scroll_y = await page.evaluate("window.scrollY")
        prev_scroll_h = await page.evaluate("document.body.scrollHeight")
        await page.evaluate("window.scrollTo(0, document.body.scrollHeight)")
        await asyncio.sleep(2.5)
        curr_scroll_y = await page.evaluate("window.scrollY")
        curr_scroll_h = await page.evaluate("document.body.scrollHeight")
        raw_seen, _ = _drain()
        if max_accounts and len(batch_accounts) >= max_accounts:
            print(f"🛑 Reached max accounts limit ({max_accounts}) at scroll {scroll_idx}/{scroll_batch_size}.")
            break

        if curr_scroll_y == prev_scroll_y and curr_scroll_h == prev_scroll_h and raw_seen == 0:
            stalls += 1
            if stalls >= MAX_STALLS:
                print(f"⏳ Cannot scroll Instagram feed further at scroll {scroll_idx}/{scroll_batch_size} (after {MAX_STALLS} stalls).")
                break
        else:
            stalls = 0

    return batch_accounts


async def collect_tiktok_batch_posts(page, tt_feed_posts, scroll_batch_size=10, target_posts=30):
    """
    TikTok For You / Following タイムライン API (/api/recommend/item_list/) から
    動画・フォトモード投稿本体を直接一括収集する。
    ※ヘッドレス環境ではプロフィール一覧API (/api/post/item_list/) が空レスポンス(0 bytes)を返す制限があるため、
      For You ストリームで取得済みのフルメディアデータをそのまま Gist 投入する。
    """
    collected = {}

    def _drain():
        raw_seen = 0
        while tt_feed_posts:
            raw_seen += 1
            post = tt_feed_posts.pop(0)
            pid = str(post.get("id") or "")
            if pid and pid not in collected:
                collected[pid] = post
                print(
                    f"  🎯 Collected TikTok post: {pid} (@{post.get('username', '')}) "
                    f"[{len(collected)}/{target_posts}]"
                )
        return raw_seen

    _drain()

    stalls = 0
    MAX_STALLS = 6
    for scroll_idx in range(1, scroll_batch_size + 1):
        if len(collected) >= target_posts:
            break
        await advance_tiktok_feed(page, steps=5)
        await asyncio.sleep(tiktok_jittered_sleep(2.6, 0.8, 1.5))
        raw_seen = _drain()
        if raw_seen == 0:
            stalls += 1
            if stalls >= MAX_STALLS:
                print(f"⏳ No new TikTok feed items at step {scroll_idx}/{scroll_batch_size} (after {MAX_STALLS} stalls).")
                break
        else:
            stalls = 0

    return list(collected.values())[:target_posts]


def ingest_tiktok_batch_posts(gist_id, posts):
    """収集した TikTok 投稿群を tiktok_tweets.js へ書き出し、append_to_gist.py (--skip-extract) で一括反映する"""
    archive_items = []
    for p in posts:
        item = tt_to_archive_tweet_format(p)
        if item:
            archive_items.append(item)
    if not archive_items:
        return 0

    tt_write_tweets_output(archive_items, TIKTOK_OUTPUT_FILE)
    python_bin = sys.executable
    append_script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "append_to_gist.py")
    cmd = [
        python_bin, append_script,
        "--platform", "tiktok",
        "--skip-extract",
        "--is-candidate",
        "-g", gist_id,
    ]
    print(f"\n📦 Ingesting {len(archive_items)} TikTok For You posts into Gist...")
    res = subprocess.run(cmd)
    return res.returncode


async def run_expansion_loop(args, gist_id):
    platform = getattr(args, "platform", "x") or "x"
    if platform == "instagram":
        auth_path = IG_AUTH_PATH
    elif platform == "tiktok":
        auth_path = TIKTOK_AUTH_PATH
    else:
        auth_path = AUTH_PATH
    if not os.path.exists(auth_path):
        print(f"❌ Error: Auth credentials not found at {auth_path}")
        sys.exit(1)

    print(f"🚀 Launching browser for timeline candidate expansion loop (platform={platform})...")
    master_flush_every = int(getattr(args, "master_flush_every", 10))
    use_deferred_master = (master_flush_every >= 0) and (platform != "tiktok")
    pending_master_file = (
        os.path.join(DATA_DIR, f".pending_master_updates_{platform}.json")
        if use_deferred_master
        else None
    )

    master_cache_file = None

    def _safe_flush_pending(reason_label=""):
        if not pending_master_file:
            return 0
        pending_cnt = count_pending_master_updates(pending_master_file)
        if pending_cnt <= 0:
            return 0
        if reason_label:
            print(f"\n☁️ Flushing {pending_cnt} pending Master Gist update(s) ({reason_label})...")
        try:
            return flush_pending_master_updates(
                pending_master_file,
                master_gist_id=gist_id,
                platform=platform,
                master_cache_file=master_cache_file,
            )
        except Exception as e:
            print(
                f"⚠️ Warning: Failed to flush pending Master Gist updates ({e}). "
                f"Pending file kept at {pending_master_file} for automatic recovery on next run.",
                file=sys.stderr,
            )
            return 0

    # 前回の強制終了・電源断で未反映ファイルが残っていれば起動直後に自動リカバリ
    if pending_master_file and count_pending_master_updates(pending_master_file) > 0:
        _safe_flush_pending("startup recovery")

    master_data = fetch_master_data(gist_id)
    try:
        fd, tmp_cache_path = tempfile.mkstemp(prefix=f"xpg_master_cache_{platform}_", suffix=".json")
        os.close(fd)
        if save_master_cache_file(tmp_cache_path, gist_id, "data.json", master_data):
            master_cache_file = tmp_cache_path
        else:
            os.unlink(tmp_cache_path)
    except Exception:
        master_cache_file = None
    current_user_gists = extract_user_gists_from_master_data(master_data)
    existing_users_lower = {k.lower(): k for k in current_user_gists.keys()}
    candidate_users_lower = {
        k.lower() for k, v in current_user_gists.items()
        if isinstance(v, dict) and v.get("is_candidate") is True
    }
    unavailable_users_lower = {
        k.lower() for k, v in current_user_gists.items()
        if isinstance(v, dict) and v.get("is_unavailable") is True
    }
    processed_accounts_lower = set(candidate_users_lower) | set(unavailable_users_lower)
    if getattr(args, "new_accounts_only", False):
        processed_accounts_lower.update(existing_users_lower.keys())
    else:
        min_stale_days = float(getattr(args, "min_stale_days", 0.0) or 0.0)
        if min_stale_days > 0:
            fresh_users_lower = extract_fresh_existing_users(master_data, min_stale_days) & (
                set(existing_users_lower.keys()) - candidate_users_lower - unavailable_users_lower
            )
            if fresh_users_lower:
                processed_accounts_lower.update(fresh_users_lower)
                print(
                    f"⏭️ [Freshness Filter] Skipping {len(fresh_users_lower)} fresh existing account(s) "
                    f"(< {min_stale_days:g}d since last post/media update)."
                )

    classify_and_prune_enabled = bool(getattr(args, "classify_and_prune", False))
    if classify_and_prune_enabled:
        try:
            import numpy  # noqa: F401
            import onnxruntime  # noqa: F401
            import PIL  # noqa: F401
            import huggingface_hub  # noqa: F401
            import tokenizers  # noqa: F401
        except ImportError as e:
            print(
                f"⚠️ [Classify] Classifier dependency missing ({e}). "
                f"Disabling --classify-and-prune for Step 1 so crawling can continue.",
                file=sys.stderr,
            )
            classify_and_prune_enabled = False

    cycle = 0
    total_processed = 0
    auth_error_reason = None
    github_auth_error = False
    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    installed_signals = []

    def _request_graceful_stop(sig_name):
        if not stop_event.is_set():
            print(f"\n🛑 Received {sig_name}. Finishing current step and flushing pending Master Gist updates...")
            stop_event.set()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, _request_graceful_stop, sig.name)
            installed_signals.append(sig)
        except (NotImplementedError, RuntimeError):
            pass

    async def _interruptible_sleep(seconds):
        if seconds <= 0 or stop_event.is_set():
            return
        try:
            await asyncio.wait_for(stop_event.wait(), timeout=seconds)
        except asyncio.TimeoutError:
            pass

    shared_server = None
    shared_cdp_url = None
    browser_restart_every = max(0, int(getattr(args, "browser_restart_every", DEFAULT_BROWSER_RESTART_EVERY) or 0))
    shared_browser_accounts_used = 0
    async with async_playwright() as p:
        launch_kwargs = {"headless": not args.no_headless}
        ctx_kwargs = {
            "storage_state": auth_path,
            "viewport": {"width": 1280, "height": 900},
        }
        browser = None
        context = None
        if platform == "x":
            try:
                shared_server = SharedChromiumServer(
                    p.chromium.executable_path,
                    headless=not args.no_headless,
                )
                shared_cdp_url = shared_server.start()
                browser, context = await connect_shared_cdp_context(
                    p,
                    shared_cdp_url,
                    auth_path=auth_path,
                )
                shell_label = "chrome-headless-shell" if shared_server.using_headless_shell else "chrome"
                print(
                    f"♻️ Shared Chromium CDP ({shell_label}) started on port {shared_server.port} "
                    f"(reused across all accounts)."
                )
            except Exception as e:
                print(f"⚠️ Could not start shared Chromium CDP ({e}). Falling back to standalone launch...")
                if shared_server is not None:
                    shared_server.close()
                    shared_server = None
                shared_cdp_url = None
                browser = None
                context = None

        if browser is None:
            if platform == "tiktok":
                launch_kwargs["args"] = list(LIGHTWEIGHT_CHROMIUM_ARGS)
                ctx_kwargs["user_agent"] = TIKTOK_USER_AGENT
            elif platform == "x":
                launch_kwargs["args"] = list(LIGHTWEIGHT_CHROMIUM_ARGS)
            browser = await p.chromium.launch(**launch_kwargs)
            context = await browser.new_context(**ctx_kwargs)

        page = await context.new_page()
        if shared_server is not None:
            try:
                await page.set_viewport_size({"width": 1280, "height": 900})
            except Exception:
                pass
            if await enable_native_cdp_resource_blocking(context, page) is None:
                await enable_fast_resource_blocking(page)
        elif platform == "tiktok":
            await enable_tt_resource_blocking(context)
        elif platform == "x":
            if await enable_native_cdp_resource_blocking(context, page) is None:
                await enable_fast_resource_blocking(context)

        ig_feed_usernames = []
        tt_feed_posts = []
        x_rate_limit_hit = False
        response_handler = None
        if platform == "x":
            async def _on_x_response(response):
                nonlocal x_rate_limit_hit
                if response.status == 429 and is_x_home_rate_limit_url(response.url):
                    rst_val = None
                    try:
                        hdrs = await response.all_headers() if hasattr(response, "all_headers") else getattr(response, "headers", None)
                        if isinstance(hdrs, dict):
                            lower_h = {str(k).lower(): v for k, v in hdrs.items()}
                            raw_rst = lower_h.get("x-rate-limit-reset")
                            raw_lim = lower_h.get("x-rate-limit-limit")
                            if raw_rst is not None and str(raw_rst).strip().isdigit():
                                rst_val = int(str(raw_rst).strip())
                                lim_val = int(str(raw_lim).strip()) if (raw_lim is not None and str(raw_lim).strip().isdigit()) else None
                                update_x_rate_limit_state(
                                    normalize_x_endpoint_name(response.url),
                                    limit=lim_val,
                                    remaining=0,
                                    reset_ts=rst_val,
                                )
                    except Exception:
                        pass
                    rst_note = f" (reset_in={max(0, int(rst_val - time.time()))}s)" if rst_val else ""
                    print(f"⚠️ X Home timeline rate limit (429) hit on: {response.url.split('?')[0]}{rst_note}")
                    x_rate_limit_hit = True

            response_handler = _on_x_response
            page.on("response", response_handler)
        elif platform == "instagram":
            async def _on_ig_response(response):
                r_url = response.url
                if "instagram.com" not in r_url or response.status != 200:
                    return
                if not any(tok in r_url for tok in ("/api/v1/", "/graphql/query", "/api/graphql")):
                    return
                try:
                    raw = await response.text()
                except Exception:
                    return
                cleaned = re.sub(r"^\s*for\s*\(\s*;\s*;\s*\)\s*;", "", raw).strip()
                payloads = []
                try:
                    payloads.append(json.loads(cleaned))
                except Exception:
                    for line in cleaned.splitlines():
                        line = line.strip()
                        if line:
                            try:
                                payloads.append(json.loads(line))
                            except Exception:
                                pass
                for pl in payloads:
                    for post in extract_ig_posts_from_payload(pl, source="api_graphql"):
                        if post.get("username"):
                            ig_feed_usernames.append(post["username"])

            response_handler = _on_ig_response
            page.on("response", response_handler)
        elif platform == "tiktok":
            tt_mode = "following" if "/following" in args.timeline_url else "foryou"

            async def _on_tt_response(response):
                r_url = response.url
                if response.status != 200 or not is_allowed_tiktok_api_url(r_url, source_mode=tt_mode):
                    return
                try:
                    pl = await response.json()
                except Exception:
                    return
                for post in extract_tt_items_from_payload(pl, source="api_tiktok"):
                    if post.get("username"):
                        tt_feed_posts.append(post)

            response_handler = _on_tt_response
            page.on("response", response_handler)

        async def _maybe_restart_shared_browser():
            nonlocal shared_server, shared_cdp_url, browser, context, page, shared_browser_accounts_used
            if (
                shared_server is None
                or browser_restart_every <= 0
                or shared_browser_accounts_used < browser_restart_every
            ):
                return
            print(
                f"🔄 [Shared Browser] Restarting shared Chromium CDP after "
                f"{shared_browser_accounts_used} accounts to prevent memory buildup..."
            )
            try:
                (
                    shared_server,
                    shared_cdp_url,
                    browser,
                    context,
                    page,
                ) = await restart_shared_cdp_session(
                    p,
                    old_server=shared_server,
                    old_page=page,
                    auth_path=auth_path,
                    headless=not args.no_headless,
                    response_handler=response_handler,
                )
                shared_browser_accounts_used = 0
                shell_label = "chrome-headless-shell" if shared_server.using_headless_shell else "chrome"
                print(
                    f"♻️ [Shared Browser] Restarted Chromium CDP ({shell_label}) on port {shared_server.port}."
                )
            except Exception as e:
                print(
                    f"⚠️ [Shared Browser] Restart failed ({e}). Falling back to standalone Chromium launch..."
                )
                shared_server = None
                shared_cdp_url = None
                shared_browser_accounts_used = 0
                fallback_launch = dict(launch_kwargs)
                fallback_launch["args"] = list(LIGHTWEIGHT_CHROMIUM_ARGS)
                browser = await p.chromium.launch(**fallback_launch)
                context = await browser.new_context(**ctx_kwargs)
                page = await context.new_page()
                if await enable_native_cdp_resource_blocking(context, page) is None:
                    await enable_fast_resource_blocking(context)
                if response_handler is not None:
                    page.on("response", response_handler)

        try:
            while True:
                cycle += 1
                await _maybe_restart_shared_browser()
                print("\n==================================================")
                print(f"🔄 Starting Cycle {cycle}: Loading / Reloading Timeline ({platform})")
                print(f"  URL: {args.timeline_url}")
                print(f"  Scroll Batch Size: {args.scroll_batch_size} scrolls")
                print(f"  Total Processed so far: {total_processed}")
                print("==================================================")

                # 3. ホーム画面のリロード（初回は通常遷移）
                ig_feed_usernames.clear()
                tt_feed_posts.clear()
                x_rate_limit_hit = False
                try:
                    await page.goto(args.timeline_url, wait_until="domcontentloaded", timeout=45000)
                    if platform == "x":
                        # 低スペックPC・並列クロール時の描画遅延に備え、<article> 出現まで待機
                        tl_status = await wait_for_timeline(page, timeout=25)
                        if x_rate_limit_hit:
                            actual_wait, wait_reason, _ = compute_x_429_wait_seconds(args.rate_limit_wait)
                            wait_mins = round(actual_wait / 60, 1)
                            print(f"🚨 Rate limit (429) on X home timeline. Waiting {actual_wait}s (~{wait_mins} min) [{wait_reason}] before reload...")
                            await _interruptible_sleep(actual_wait)
                            if stop_event.is_set():
                                break
                            x_rate_limit_hit = False
                            await page.reload(wait_until="domcontentloaded", timeout=45000)
                            tl_status = await wait_for_timeline(page, timeout=25)
                        elif tl_status == "timeout":
                            print("🔄 X home timeline did not render articles within 25s. Reloading once...")
                            await page.reload(wait_until="domcontentloaded", timeout=45000)
                            await wait_for_timeline(page, timeout=20)
                    else:
                        await page.wait_for_timeout(4000)
                except Exception as e:
                    print(f"⚠️ Page load warning: {e}")

                auth_err = await detect_timeline_auth_error(page, platform)
                if auth_err:
                    auth_error_reason = auth_err
                    _print_auth_error_banner(platform, auth_error_reason)
                    break

                # --- TikTok: For You タイムラインから取得済みのフル投稿を直接一括投入 ---
                if platform == "tiktok":
                    print(f"\n📜 [Cycle {cycle}] Collecting TikTok timeline posts (target={args.num}, steps={args.scroll_batch_size})...")
                    tt_posts = await collect_tiktok_batch_posts(
                        page,
                        tt_feed_posts,
                        scroll_batch_size=args.scroll_batch_size,
                        target_posts=args.num,
                    )
                    # Gist 反映中に裏側で不要な通信・route コールバックが滞留するのを防ぐためページを停止
                    try:
                        await page.goto("about:blank", wait_until="commit", timeout=5000)
                    except Exception:
                        pass
                    unique_creators = {p["username"].lower() for p in tt_posts if p.get("username")}
                    print(f"📋 [Cycle {cycle}] Collected {len(tt_posts)} TikTok posts across {len(unique_creators)} creators.")
                    if tt_posts:
                        ret_code = await asyncio.to_thread(ingest_tiktok_batch_posts, gist_id, tt_posts)
                        if ret_code == 0:
                            total_processed += len(unique_creators)
                    else:
                        print(f"ℹ️ No TikTok posts found in this {args.scroll_batch_size}-step batch.")

                    if args.max_cycles and cycle >= args.max_cycles:
                        print(f"🏁 Reached maximum requested cycles ({args.max_cycles}). Stopping loop.")
                        break
                    print(f"\n✅ [Cycle {cycle}] Completed TikTok timeline ingestion. Reloading in 3 seconds...")
                    await asyncio.sleep(3)
                    continue

                # 1. スクロールでアカウント収集（X / Instagram）
                max_new_limit = getattr(args, "max_new_accounts", None)
                limit_info = f"{args.scroll_batch_size} scrolls" + (
                    f", max {max_new_limit} new accounts" if max_new_limit else ""
                )
                print(f"\n📜 [Cycle {cycle}] Collecting accounts ({limit_info})...")
                if platform == "instagram":
                    batch_accounts = await collect_instagram_batch_accounts(
                        page,
                        ig_feed_usernames,
                        scroll_batch_size=args.scroll_batch_size,
                        excluded_accounts_lower=processed_accounts_lower,
                        max_accounts=max_new_limit,
                    )
                else:
                    batch_accounts = await collect_batch_accounts(
                        page,
                        scroll_batch_size=args.scroll_batch_size,
                        excluded_accounts_lower=processed_accounts_lower,
                        max_accounts=max_new_limit,
                    )

                print(f"📋 [Cycle {cycle}] Discovered {len(batch_accounts)} new accounts in this batch.")

                # 2. 収集したアカウントの画像取得
                if batch_accounts:
                    # アカウント個別処理・待機中に裏タブの定期ポーリング（ViewerBadgeCounts等）とメモリ消費を止める
                    try:
                        await page.goto("about:blank", wait_until="commit", timeout=5000)
                    except Exception:
                        pass
                    for idx, account in enumerate(batch_accounts, start=1):
                        if stop_event.is_set():
                            break
                        acc_lower = account.lower()
                        processed_accounts_lower.add(acc_lower)

                        # すでに Candidate 扱いのアカウントは取得をスキップ
                        if acc_lower in candidate_users_lower:
                            print(f"\n⏭️ Skipping @{account}: Already registered in Candidate gallery.")
                            continue

                        is_existing = acc_lower in existing_users_lower
                        if getattr(args, "new_accounts_only", False) and is_existing:
                            print(f"\n⏭️ Skipping @{account}: Existing account (--new-accounts-only).")
                            continue
                        target_account = existing_users_lower[acc_lower] if is_existing else account
                        fetch_num = args.num_existing if is_existing else args.num
                        await _maybe_restart_shared_browser()
                        print(f"\n--- [Cycle {cycle} | Account {idx}/{len(batch_accounts)}] @{target_account} (Existing: {is_existing}, Fetch Count: {fetch_num}) ---")
                        account_start = time.monotonic()
                        ret_code = await asyncio.to_thread(
                            process_account,
                            gist_id,
                            target_account,
                            fetch_num,
                            is_existing,
                            platform,
                            pending_master_file,
                            classify_and_prune_enabled,
                            master_cache_file,
                            shared_cdp_url,
                        )
                        if shared_server is not None:
                            shared_browser_accounts_used += 1

                        if ret_code == GITHUB_AUTH_EXIT_CODE:
                            account_elapsed = time.monotonic() - account_start
                            print(f"⏱️ [Cycle {cycle} | Account {idx}/{len(batch_accounts)}] @{target_account} finished in {account_elapsed:.1f}s (exit={ret_code})")
                            print(
                                f"\n🚨 GitHub API authentication failed (HTTP 401 / exit {GITHUB_AUTH_EXIT_CODE}) "
                                f"while processing @{target_account}. Stopping expansion immediately.",
                                file=sys.stderr,
                            )
                            github_auth_error = True
                            break

                        if ret_code == 41:
                            account_elapsed = time.monotonic() - account_start
                            print(f"⏱️ [Cycle {cycle} | Account {idx}/{len(batch_accounts)}] @{target_account} finished in {account_elapsed:.1f}s (exit={ret_code})")
                            auth_error_reason = f"Extractor reported session expired (exit 41) on @{account}"
                            _print_auth_error_banner(platform, auth_error_reason)
                            break

                        # レート制限 (code 42) 検知時の自動待機＆リトライ
                        if ret_code == 42 and not stop_event.is_set():
                            # 長時間の 429 待機に入る前に、ここまで溜まった Master Gist 差分を先に出しておく
                            await asyncio.to_thread(_safe_flush_pending, "before rate-limit pause")
                            if platform == "x":
                                actual_wait, wait_reason, _ = compute_x_429_wait_seconds(args.rate_limit_wait)
                            else:
                                actual_wait, wait_reason = args.rate_limit_wait, f"fixed ({args.rate_limit_wait}s)"
                            wait_mins = round(actual_wait / 60, 1)
                            print(f"\n🚨 Rate limit detected from {platform} (exit code 42) while processing @{account}.")
                            print(f"⏳ Pausing for {actual_wait}s (~{wait_mins} min) [{wait_reason}] until rate limit resets...")
                            await _interruptible_sleep(actual_wait)
                            if stop_event.is_set():
                                break
                            print(f"🔄 Retrying @{target_account} after cooldown...")
                            account_start = time.monotonic()
                            ret_code = await asyncio.to_thread(
                                process_account,
                                gist_id,
                                target_account,
                                fetch_num,
                                is_existing,
                                platform,
                                pending_master_file,
                                classify_and_prune_enabled,
                                master_cache_file,
                                shared_cdp_url,
                            )

                        if ret_code == 44 and is_existing:
                            print(f"🚫 @{target_account} returned exit 44. Marking is_unavailable in Master Gist...")
                            await asyncio.to_thread(
                                subprocess.run,
                                [
                                    sys.executable,
                                    os.path.join(os.path.dirname(os.path.abspath(__file__)), "append_to_gist.py"),
                                    "--platform",
                                    platform,
                                    "-g",
                                    gist_id,
                                    "-u",
                                    target_account,
                                    "--mark-unavailable",
                                ],
                            )
                            unavailable_users_lower.add(acc_lower)

                        account_elapsed = time.monotonic() - account_start
                        print(f"⏱️ [Cycle {cycle} | Account {idx}/{len(batch_accounts)}] @{target_account} finished in {account_elapsed:.1f}s (exit={ret_code})")

                        if ret_code == 0:
                            total_processed += 1
                            if not is_existing:
                                existing_users_lower[acc_lower] = account
                                candidate_users_lower.add(acc_lower)
                            if (
                                pending_master_file
                                and master_flush_every > 0
                                and count_pending_master_updates(pending_master_file) >= master_flush_every
                            ):
                                await asyncio.to_thread(
                                    _safe_flush_pending,
                                    f"every {master_flush_every} accounts",
                                )

                        if stop_event.is_set():
                            break

                        if args.max_total_accounts and total_processed >= args.max_total_accounts:
                            print(f"🛑 Reached maximum total accounts limit ({args.max_total_accounts}).")
                            break

                        # バッチ最終アカウント処理後は不要なクールダウン待機をスキップ
                        if idx < len(batch_accounts):
                            if getattr(args, "adaptive_cooldown", False) and platform == "x":
                                cooldown_sec, cd_reason = compute_adaptive_account_cooldown(
                                    account_elapsed_sec=account_elapsed,
                                    fallback_cooldown=max(0, args.account_cooldown),
                                    fallback_jitter=max(0, args.account_cooldown_jitter),
                                )
                                print(f"⚡ [Adaptive Cooldown] Waiting {cooldown_sec:.1f}s: {cd_reason}")
                                if cooldown_sec > 0:
                                    await _interruptible_sleep(cooldown_sec)
                            else:
                                cooldown_sec = max(0, args.account_cooldown)
                                if args.account_cooldown_jitter > 0:
                                    cooldown_sec += random.randint(0, args.account_cooldown_jitter)
                                if cooldown_sec > 0:
                                    await _interruptible_sleep(cooldown_sec)
                else:
                    print(f"ℹ️ No new accounts found in this {args.scroll_batch_size}-scroll batch.")

                if auth_error_reason or github_auth_error or stop_event.is_set():
                    break

                # サイクル完了時点で未反映の Master Gist 差分があればフラッシュ
                await asyncio.to_thread(_safe_flush_pending, f"end of cycle {cycle}")

                if args.max_total_accounts and total_processed >= args.max_total_accounts:
                    break

                if args.max_cycles and cycle >= args.max_cycles:
                    print(f"🏁 Reached maximum requested cycles ({args.max_cycles}). Stopping loop.")
                    break

                print(f"\n✅ [Cycle {cycle}] Completed image fetching. Reloading timeline for next cycle in 3 seconds...")
                await _interruptible_sleep(3)
                if stop_event.is_set():
                    break
        finally:
            for sig in installed_signals:
                try:
                    loop.remove_signal_handler(sig)
                except Exception:
                    pass
            # 中断 (Ctrl-C / SIGTERM)・例外・終了のいずれでも未反映差分を Master Gist へ確実に反映
            # ただし GitHub 認証エラー時は再失敗を避け、次回リカバリ用に pending ファイルを保持する
            if not github_auth_error:
                _safe_flush_pending("interrupt" if stop_event.is_set() else "shutdown")
            if response_handler is not None:
                try:
                    page.remove_listener("response", response_handler)
                except Exception:
                    pass
            try:
                await page.unroute_all(behavior="ignoreErrors")
            except Exception:
                pass
            try:
                await context.unroute_all(behavior="ignoreErrors")
            except Exception:
                pass
            closables = (page,) if shared_server is not None else (page, context, browser)
            for closable in closables:
                try:
                    await closable.close()
                except Exception:
                    pass
            if shared_server is not None:
                shared_server.close()
            if master_cache_file and os.path.exists(master_cache_file):
                try:
                    os.unlink(master_cache_file)
                except OSError:
                    pass

    if github_auth_error:
        sys.exit(GITHUB_AUTH_EXIT_CODE)
    if auth_error_reason:
        sys.exit(41)

    print("\n==================================================")
    print("Timeline Expansion Loop Finished")
    print(f"  Total Cycles Completed : {cycle}")
    print(f"  Total Accounts Handled : {total_processed}")
    print("==================================================")

def main():
    args = parse_args()
    gist_id = args.gist_id or load_master_gist_id()
    if not gist_id:
        print("❌ Error: Master Gist ID is required. Pass via -g or set MASTER_GIST_ID.")
        sys.exit(1)

    print("==================================================")
    print("Timeline Candidate Account Extractor & Expander")
    print(f"  Master Gist ID     : {gist_id}")
    print(f"  Per Account Num    : {args.num}")
    print(f"  Scroll Batch Size  : {args.scroll_batch_size}")
    print(f"  Timeline URL       : {args.timeline_url}")
    print("==================================================")

    asyncio.run(run_expansion_loop(args, gist_id))

if __name__ == "__main__":
    main()
