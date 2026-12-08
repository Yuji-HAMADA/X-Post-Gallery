#!/usr/bin/env python3
"""
[JA] Instagram / TikTok の期限切れ・期限切れ間近の署名付きメディア URL を再取得し、
     子 Gist およびマスター Gist のサムネイルを安全に更新するスクリプト。
[EN] Refreshes expired/expiring signed media URLs for Instagram / TikTok accounts
     and safely syncs child Gist and Master Gist thumbnails.

終了コード（既存クローラー群と統一）:
  0  : 正常完了（期限切れなし含む）
  41 : 認証エラー / ログイン壁 / CAPTCHA（回避せず安全停止）
  42 : レート制限 (HTTP 429)
  1  : その他エラー
"""

import argparse
import asyncio
import json
import os
import subprocess
import sys
import tempfile

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from append_to_gist import (
    GIST_MAX_TWEETS,
    append_tweets,
    convert_raw_tweets_to_gist_format,
    extract_username,
    fetch_gist_data,
    find_user_gist_entry,
    get_gist_id_from_entry,
    get_master_asset_path_for_platform,
    get_user_tweets,
    needs_instagram_url_refresh,
    needs_tiktok_url_refresh,
    validate_master_gist_update,
    write_master_gist_safely,
)
from extract_tiktok_media import (
    AUTH_PATH as TIKTOK_AUTH_PATH,
    USER_AGENT as TIKTOK_USER_AGENT,
    detect_block_status,
    enable_fast_resource_blocking,
    normalize_tiktok_item,
    to_archive_tweet_format,
)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="Refresh expired/expiring signed media URLs for a user (TikTok / Instagram)"
    )
    parser.add_argument(
        "--platform",
        choices=["instagram", "tiktok"],
        default=os.environ.get("PLATFORM", "tiktok").lower(),
        help="Target platform (instagram or tiktok)",
    )
    parser.add_argument(
        "-g",
        "--gist-id",
        default=os.environ.get("MASTER_GIST_ID", ""),
        help="Master Gist ID (defaults to MASTER_GIST_ID env)",
    )
    parser.add_argument(
        "-u",
        "--user",
        required=True,
        help="Target username to refresh URLs for",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="Refresh all posts regardless of expiry timestamp (default: expired/expiring only)",
    )
    parser.add_argument(
        "--post-delay",
        type=float,
        default=1.5,
        help="Delay in seconds between TikTok post page visits (default: 1.5)",
    )
    parser.add_argument(
        "--max-posts",
        type=int,
        default=0,
        help="Maximum number of expired posts to refresh per run (0 = unlimited)",
    )
    parser.add_argument(
        "--auth",
        default=None,
        help="Auth storage_state JSON path (defaults to platform auth file)",
    )
    parser.add_argument(
        "--no-headless",
        action="store_true",
        help="Run Playwright browser in visible mode",
    )
    return parser.parse_args(argv)


def select_expired_tweets(tweets, platform, force=False, now=None):
    """
    [JA] 対象プラットフォームの既存投稿一覧から、期限切れ・期限切れ間近の投稿のみ抽出する。
    """
    if not tweets:
        return []
    if force:
        return [t for t in tweets if isinstance(t, dict)]
    checker = needs_tiktok_url_refresh if platform == "tiktok" else needs_instagram_url_refresh
    return [t for t in tweets if isinstance(t, dict) and checker([t], now=now)]


def extract_item_struct_from_rehydration(raw_json_text):
    """
    [JA] TikTok 個別投稿ページの __UNIVERSAL_DATA_FOR_REHYDRATION__ JSON から
         itemStruct と statusCode を抽出する。
    """
    if not raw_json_text:
        return None, None
    try:
        data = json.loads(raw_json_text)
    except Exception:
        return None, None
    scope = data.get("__DEFAULT_SCOPE__") if isinstance(data, dict) else None
    if not isinstance(scope, dict):
        return None, None
    detail = scope.get("webapp.video-detail")
    if not isinstance(detail, dict):
        return None, None
    status_code = detail.get("statusCode")
    item_info = detail.get("itemInfo")
    item_struct = item_info.get("itemStruct") if isinstance(item_info, dict) else None
    return item_struct, status_code


def apply_refreshed_urls_to_tweets(existing_tweets, refreshed_tweets, deleted_ids=None):
    """
    [JA] 既存ツイート一覧に対して、再取得できた既存IDの署名付きURLのみをインプレース更新する。
         新規投稿の混入・削除済みIDの復活を防ぎつつ、(updated_tweets, refreshed_count) を返す。
    """
    deleted_set = {str(x) for x in (deleted_ids or []) if x}
    filtered_existing = [
        t for t in existing_tweets
        if str(t.get("id_str") or t.get("id") or "") not in deleted_set
    ]
    existing_ids = {str(t.get("id_str") or "") for t in filtered_existing if t.get("id_str")}
    refreshed_only_existing = [
        t for t in refreshed_tweets
        if str(t.get("id_str") or "") in existing_ids
    ]
    if not refreshed_only_existing:
        return filtered_existing, 0

    merged = append_tweets(filtered_existing, refreshed_only_existing, refresh_urls=True)
    # 実際に URL が変化した件数を算出
    old_by_id = {str(t.get("id_str") or ""): t for t in filtered_existing}
    changed_count = 0
    for t in merged:
        tid = str(t.get("id_str") or "")
        old = old_by_id.get(tid)
        if old and old != t:
            changed_count += 1
    return merged, changed_count


def update_master_thumbnail_if_needed(master_data, canonical_user, updated_user_tweets):
    """
    [JA] マスター Gist の tweets 配列にある対象ユーザーの代表サムネイル投稿が更新された場合、
         最新 URL を反映して変更有無 (bool) を返す。
    """
    master_tweets = master_data.get("tweets")
    if not isinstance(master_tweets, list) or not updated_user_tweets:
        return False

    by_id = {str(t.get("id_str") or ""): t for t in updated_user_tweets if t.get("id_str")}
    target_lower = canonical_user.lower()
    changed = False
    for idx, mt in enumerate(master_tweets):
        if extract_username(mt).lower() != target_lower:
            continue
        mid = str(mt.get("id_str") or "")
        fresh = by_id.get(mid)
        if not fresh:
            continue
        new_mt = dict(mt)
        item_changed = False
        for key in ("media_urls", "video_url", "video_urls"):
            if fresh.get(key) and new_mt.get(key) != fresh.get(key):
                new_mt[key] = fresh[key]
                item_changed = True
        if item_changed:
            master_tweets[idx] = new_mt
            changed = True
    return changed


def _edit_gist_json(gist_id, filename, payload):
    """プロセス固有の一時ファイル経由で gh gist edit を実行する"""
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", suffix=".json", prefix="refresh_gist_", delete=False, encoding="utf-8"
        ) as tf:
            json.dump(payload, tf, ensure_ascii=False, separators=(",", ":"))
            tmp_path = tf.name
        res = subprocess.run(["gh", "gist", "edit", gist_id, "-f", filename, tmp_path])
        if res.returncode != 0:
            raise RuntimeError(f"gh gist edit failed with exit code {res.returncode}")
    finally:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass


def persist_refreshed_tiktok_urls(master_gist_id, child_gist_id, canonical_user, refreshed_tweets):
    """
    [JA] 再取得した TikTok 投稿群を、最新の子 Gist / マスター Gist を再フェッチした上で
         競合・削除復活を防止しながら反映する。
    """
    if not refreshed_tweets:
        return 0

    child_filename, fresh_child_data = fetch_gist_data(child_gist_id)
    deleted_ids = fresh_child_data.get("deleted_ids") or []
    fresh_existing = get_user_tweets(fresh_child_data, canonical_user)
    updated_tweets, changed_count = apply_refreshed_urls_to_tweets(
        fresh_existing, refreshed_tweets, deleted_ids=deleted_ids
    )
    if changed_count == 0:
        print(f"ℹ️ [@{canonical_user}] No URL changes to persist in child Gist.")
        return 0

    users_data = fresh_child_data.get("users")
    if isinstance(users_data, dict):
        # 既存キーの大文字小文字を保持
        actual_key = next((k for k in users_data if k.lower() == canonical_user.lower()), canonical_user)
        users_data[actual_key] = {"tweets": updated_tweets}
        updated_child_payload = {"users": users_data}
    else:
        updated_child_payload = {"users": {canonical_user: {"tweets": updated_tweets}}}
    if deleted_ids:
        updated_child_payload["deleted_ids"] = deleted_ids

    print(f"☁️ Updating child Gist ({child_gist_id}) with {changed_count} refreshed post(s) for @{canonical_user}...")
    _edit_gist_json(child_gist_id, child_filename, updated_child_payload)

    # マスター Gist の代表サムネイルも同期（削除済みユーザー復活防止）
    master_filename, fresh_master_data = fetch_gist_data(master_gist_id)
    initial_user_gists = dict(fresh_master_data.get("user_gists", {}))
    _, fresh_entry = find_user_gist_entry(initial_user_gists, canonical_user)
    if fresh_entry is None:
        print(f"⚠️ [@{canonical_user}] User was removed from Master Gist during refresh. Skipping Master Gist update.")
        return changed_count

    if update_master_thumbnail_if_needed(fresh_master_data, canonical_user, updated_tweets):
        ok, err_msg = validate_master_gist_update(initial_user_gists, fresh_master_data, platform="tiktok")
        if ok:
            write_master_gist_safely(
                master_gist_id,
                master_filename,
                fresh_master_data,
                get_master_asset_path_for_platform("tiktok"),
                touched_users=[canonical_user],
                platform="tiktok",
            )
            print(f"✅ Master Gist thumbnail updated for @{canonical_user}.")
        else:
            print(f"⚠️ Skipped Master Gist thumbnail update: {err_msg}", file=sys.stderr)

    return changed_count


async def fetch_refreshed_tiktok_posts(
    canonical_user,
    expired_tweets,
    auth_path,
    post_delay=1.5,
    headless=True,
):
    """
    [JA] ヘッドレス Chromium で TikTok の期限切れ投稿ページを巡回し、
         SSR (__UNIVERSAL_DATA_FOR_REHYDRATION__) / /api/item/detail から最新署名URLを抽出する。
    戻り値: (refreshed_gist_tweets, exit_code)  ※ exit_code: 0 / 41 / 42
    """
    from playwright.async_api import async_playwright

    refreshed_gist_tweets = []
    exit_code = 0

    async with async_playwright() as p:
        browser = await p.chromium.launch(
            headless=headless,
            args=[
                "--disable-blink-features=AutomationControlled",
                "--no-sandbox",
                "--disable-setuid-sandbox",
            ],
        )
        context = await browser.new_context(
            storage_state=auth_path,
            user_agent=TIKTOK_USER_AGENT,
            viewport={"width": 1280, "height": 900},
            locale="ja-JP",
        )
        await enable_fast_resource_blocking(context)
        page = await context.new_page()

        try:
            total = len(expired_tweets)
            for idx, tweet in enumerate(expired_tweets, start=1):
                tid = str(tweet.get("id_str") or tweet.get("id") or "")
                if not tid:
                    continue
                post_url = tweet.get("post_url") or f"https://www.tiktok.com/@{canonical_user}/video/{tid}"
                api_item = None
                rate_limited = False

                async def _on_resp(response):
                    nonlocal api_item, rate_limited
                    r_url = response.url
                    if "tiktok.com/api/" in r_url and response.status == 429:
                        rate_limited = True
                        return
                    if "/api/item/detail" in r_url and response.status == 200:
                        try:
                            pl = await response.json()
                            st = (pl.get("itemInfo") or {}).get("itemStruct")
                            if isinstance(st, dict):
                                api_item = st
                        except Exception:
                            pass

                page.on("response", _on_resp)
                try:
                    resp = await page.goto(post_url, wait_until="domcontentloaded", timeout=30000)
                    if resp is not None and resp.status == 429:
                        rate_limited = True
                    await page.wait_for_timeout(1200)
                except Exception as e:
                    print(f"  ⚠️ [{idx}/{total}] Navigation error on {tid}: {e}")
                    page.remove_listener("response", _on_resp)
                    continue
                finally:
                    try:
                        page.remove_listener("response", _on_resp)
                    except Exception:
                        pass

                if rate_limited:
                    print(f"🚨 TikTok rate limit (429) detected while refreshing @{canonical_user} ({tid}).")
                    exit_code = 42
                    break

                block = await detect_block_status(page)
                if block == "auth_error":
                    print(f"🚨 TikTok auth/CAPTCHA block detected while refreshing @{canonical_user} ({tid}).")
                    exit_code = 41
                    break

                raw_rehydr = None
                try:
                    raw_rehydr = await page.evaluate(
                        """() => {
                            const el = document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__');
                            return el ? el.textContent : null;
                        }"""
                    )
                except Exception:
                    pass

                ssr_item, status_code = extract_item_struct_from_rehydration(raw_rehydr)
                item_struct = ssr_item or api_item
                if not item_struct:
                    print(f"  ⚠️ [{idx}/{total}] Post {tid} unavailable or deleted (statusCode={status_code}).")
                else:
                    norm = normalize_tiktok_item(item_struct, source="refresh_tiktok")
                    if norm:
                        archive = to_archive_tweet_format(
                            norm, fallback_user=canonical_user, force_user=canonical_user
                        )
                        if archive:
                            gist_items = convert_raw_tweets_to_gist_format([archive])
                            if gist_items:
                                refreshed_gist_tweets.append(gist_items[0])
                                print(f"  🔄 [{idx}/{total}] Refreshed URLs for {tid} (@{canonical_user})")

                if idx < total and post_delay > 0:
                    await asyncio.sleep(post_delay)
        finally:
            try:
                await context.unroute_all(behavior="ignoreErrors")
            except Exception:
                pass
            for closable in (page, context, browser):
                try:
                    await closable.close()
                except Exception:
                    pass

    return refreshed_gist_tweets, exit_code


def refresh_instagram_user(master_gist_id, canonical_user, existing_count):
    """
    [JA] Instagram は既存の append_to_gist.py の refresh_urls 機構を利用してプロフィールから最新URLを再取得する。
    """
    fetch_num = min(max(existing_count, 50), GIST_MAX_TWEETS)
    append_script = os.path.join(SCRIPT_DIR, "append_to_gist.py")
    cmd = [
        sys.executable,
        append_script,
        "--platform",
        "instagram",
        "-g",
        master_gist_id,
        "-u",
        canonical_user,
        "-n",
        str(fetch_num),
        "--skip-queue-check",
    ]
    print(f"🔄 [Instagram] Refreshing URLs for @{canonical_user} via append_to_gist.py (limit={fetch_num})...")
    res = subprocess.run(cmd)
    return res.returncode


def main(argv=None):
    args = parse_args(argv)
    if not args.gist_id:
        print("❌ Error: Master Gist ID is required (-g or MASTER_GIST_ID).", file=sys.stderr)
        sys.exit(1)

    _, master_data = fetch_gist_data(args.gist_id)
    canonical_user, user_entry = find_user_gist_entry(master_data.get("user_gists", {}), args.user)
    if user_entry is None:
        print(f"ℹ️ [@{args.user}] Not found in Master Gist. Nothing to refresh.")
        sys.exit(0)

    child_gist_id = get_gist_id_from_entry(user_entry)
    if not child_gist_id:
        print(f"ℹ️ [@{canonical_user}] No child Gist ID. Nothing to refresh.")
        sys.exit(0)

    _, child_data = fetch_gist_data(child_gist_id)
    deleted_ids = {str(x) for x in (child_data.get("deleted_ids") or []) if x}
    existing = [
        t for t in get_user_tweets(child_data, canonical_user)
        if str(t.get("id_str") or t.get("id") or "") not in deleted_ids
    ]
    if not existing:
        print(f"ℹ️ [@{canonical_user}] No posts in child Gist. Nothing to refresh.")
        sys.exit(0)

    expired_tweets = select_expired_tweets(existing, args.platform, force=args.force)
    if not expired_tweets:
        print(f"✅ [@{canonical_user}] All {len(existing)} post URLs are still valid. Skipping refresh.")
        sys.exit(0)

    if args.max_posts and args.max_posts > 0:
        expired_tweets = expired_tweets[: args.max_posts]

    print(
        f"🔄 [{args.platform}] @{canonical_user}: {len(expired_tweets)}/{len(existing)} "
        f"post(s) have expired/expiring URLs."
    )

    if args.platform == "instagram":
        rc = refresh_instagram_user(args.gist_id, canonical_user, len(existing))
        sys.exit(rc)

    # TikTok 個別ポスト URL 再取得
    auth_path = args.auth or TIKTOK_AUTH_PATH
    if not os.path.exists(auth_path):
        print(f"❌ Error: TikTok auth file not found at {auth_path}", file=sys.stderr)
        sys.exit(1)

    refreshed_tweets, exit_code = asyncio.run(
        fetch_refreshed_tiktok_posts(
            canonical_user=canonical_user,
            expired_tweets=expired_tweets,
            auth_path=auth_path,
            post_delay=args.post_delay,
            headless=not args.no_headless,
        )
    )
    if refreshed_tweets:
        persist_refreshed_tiktok_urls(args.gist_id, child_gist_id, canonical_user, refreshed_tweets)

    sys.exit(exit_code)


if __name__ == "__main__":
    main()
