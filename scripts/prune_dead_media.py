#!/usr/bin/env python3
"""
[JA] Gist に保存されている投稿の画像 URL を検証し、恒久的なリンク切れ (404/410) の
     ポストを子 Gist から自動削除するスクリプト。
     ただし以下のケースは安全のため削除しない:
       - HTTP 403（凍結アカウント等で CDN が 403 を返すケース）
       - X Syndication API の tombstone で suspended（凍結）と判明したポスト
       - 非公開アカウント（limits who can view / protected、--include-protected 指定時除く）
       - 一時エラー（429 / 5xx / タイムアウト / Syndication 検証失敗）
[EN] Checks Gist post media URLs and prunes permanently dead (404/410) posts from child Gists,
     while preserving posts from suspended accounts (HTTP 403 or Syndication tombstone) and
     transient/unverified errors.
"""

import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import os
import subprocess
import sys
import tempfile
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from append_to_gist import (
    build_master_thumbnail_entry,
    extract_username,
    fetch_gist_data,
    find_user_gist_entry,
    get_gist_id_from_entry,
    get_master_asset_path_for_platform,
    get_user_tweets,
    normalize_platform,
    validate_master_gist_update,
    write_master_gist_safely,
)
from gist_media_utils import (
    CATEGORIES,
    compute_account_category_metadata,
    create_http_session,
    fetch_favorites_json,
    load_env_defaults,
    resolve_platform_gists,
    resolve_target_accounts,
    to_fast_thumbnail_url,
)

SYNDICATION_URL = "https://cdn.syndication.twimg.com/tweet-result"
DEAD_HTTP_STATUSES = {404, 410}


def probe_media_url(session, url, timeout=10):
    """
    単一画像 URL の到達性を HEAD で確認する。
    name=small 側が 404/410 の場合は元 URL でも再確認して誤検知を防ぐ。
    戻り値: ("alive" | "dead" | "forbidden" | "transient", status_code)
    """
    if not url:
        return "transient", 0
    thumb_url = to_fast_thumbnail_url(url)
    candidates = (thumb_url, url) if thumb_url != url else (url,)
    last_status = 0
    saw_forbidden = False
    saw_dead = False

    for target in candidates:
        try:
            r = session.head(target, timeout=timeout, allow_redirects=True)
            last_status = r.status_code
            if 200 <= r.status_code < 300:
                return "alive", r.status_code
            if r.status_code == 403:
                saw_forbidden = True
                continue
            if r.status_code in DEAD_HTTP_STATUSES:
                saw_dead = True
                continue
            # 429 / 5xx / その他は一時エラー扱い
            return "transient", r.status_code
        except Exception:
            return "transient", 0

    if saw_forbidden:
        return "forbidden", 403
    if saw_dead:
        return "dead", last_status
    return "transient", last_status


def probe_post_media(session, media_urls, timeout=10):
    """
    ポストの全 media_urls を確認する。
    1枚でも alive があれば生存とみなし、すべて dead の場合のみ dead を返す。
    """
    if not media_urls:
        return "transient", 0
    saw_forbidden = False
    last_status = 0
    for u in media_urls:
        state, code = probe_media_url(session, u, timeout=timeout)
        last_status = code
        if state == "alive":
            return "alive", code
        if state == "transient":
            return "transient", code
        if state == "forbidden":
            saw_forbidden = True
    if saw_forbidden:
        return "forbidden", 403
    return "dead", last_status


def classify_syndication_tombstone(payload):
    """
    X Syndication API のレスポンス JSON から tombstone 種別を判定する。
    戻り値: "suspended" | "protected" | "deleted" | "violated" | "other_tombstone" | "tweet"
    """
    if not isinstance(payload, dict):
        return "other_tombstone"
    typename = str(payload.get("__typename") or "")
    if typename == "Tweet":
        return "tweet"
    tomb = payload.get("tombstone") or {}
    text = str((tomb.get("text") or {}).get("text") or "").lower()
    if "suspended" in text:
        return "suspended"
    if "limits who can view" in text or "protected" in text:
        return "protected"
    if "deleted" in text or "no longer available" in text:
        return "deleted"
    if "violated" in text or "rules" in text:
        return "violated"
    return "other_tombstone"


def check_x_post_status_via_syndication(session, tweet_id, timeout=10):
    """
    X 公開 Syndication API でポストの状態を確認する（認証不要）。
    戻り値: ("suspended" | "protected" | "deleted" | "violated" | "other_tombstone" | "tweet" | "not_found" | "error")
    """
    if not tweet_id:
        return "error"
    try:
        r = session.get(
            SYNDICATION_URL,
            params={"id": str(tweet_id), "lang": "en", "token": "a"},
            timeout=timeout,
        )
        if r.status_code == 200:
            if not r.text.strip():
                return "not_found"
            return classify_syndication_tombstone(r.json())
        if r.status_code in DEAD_HTTP_STATUSES:
            return "not_found"
        # 429 / 5xx / 403 等は安全側で error（削除見送り）
        return "error"
    except Exception:
        return "error"


def decide_prune_action(media_state, syndication_state=None, include_protected=False):
    """
    メディア到達性 + Syndication 検証結果から削除可否と理由を返す。
    戻り値: (should_delete: bool, reason: str)
    """
    if media_state == "alive":
        return False, "alive"
    if media_state == "forbidden":
        return False, "kept_http_403"
    if media_state != "dead":
        return False, "kept_transient_error"

    # media_state == "dead" (404/410)
    if syndication_state is None:
        return True, "dead_404"
    if syndication_state == "suspended":
        return False, "kept_suspended"
    if syndication_state == "protected":
        if include_protected:
            return True, "dead_protected"
        return False, "kept_protected"
    if syndication_state == "error":
        # 凍結かどうか確認できない場合は安全側で保持する
        return False, "kept_unverified"
    if syndication_state in ("deleted", "violated", "not_found", "other_tombstone", "tweet"):
        return True, f"dead_{syndication_state}"
    return False, "kept_unverified"


def resolve_all_active_accounts(master_data):
    """Master Gist 内の is_unavailable=False な全アカウントを返す（--scope all 用）"""
    ug = master_data.get("user_gists", {}) or {}
    targets = []
    for canon, entry in ug.items():
        if isinstance(entry, dict) and entry.get("is_unavailable") is True:
            continue
        gid = get_gist_id_from_entry(entry)
        if gid:
            targets.append((canon, gid))
    return targets


def prune_dead_posts_in_gists(
    platform,
    master_gist_id,
    targets,
    dead_ids_by_user,
):
    """
    確認済みリンク切れポストを子 Gist から削除し、deleted_ids へ記録する。
    Master Gist の代表サムネイル・cats・cat_thumbs に影響があれば安全に同期する。
    """
    gid_to_users = defaultdict(list)
    for username, gid in targets:
        if dead_ids_by_user.get(username):
            gid_to_users[gid].append(username)

    if not gid_to_users:
        print("ℹ️ No dead posts to prune.")
        return 0, 0

    print(f"☁️ Re-fetching & pruning {len(gid_to_users)} child Gist(s) safely...")
    updated_child_count = 0
    total_pruned = 0
    remaining_tweets_by_user = {}

    for idx, (gid, usernames) in enumerate(gid_to_users.items(), 1):
        try:
            fresh_fn, fresh_data = fetch_gist_data(gid)
        except Exception as e:
            print(f"⚠️ Failed re-fetching child Gist {gid}: {e}", file=sys.stderr)
            continue

        users_dict = fresh_data.get("users")
        if not isinstance(users_dict, dict):
            print(f"⚠️ Skipping non-multi-user child Gist {gid}.", file=sys.stderr)
            continue

        existing_deleted = list(fresh_data.get("deleted_ids") or [])
        deleted_set = set(str(x) for x in existing_deleted)
        changed = False

        for username in usernames:
            target_ids = dead_ids_by_user.get(username) or set()
            if not target_ids:
                continue
            # 大文字小文字差を吸収してキー解決
            canon_key = next(
                (k for k in users_dict.keys() if k.lower() == username.lower()),
                None,
            )
            if not canon_key:
                continue
            tweets = list((users_dict[canon_key] or {}).get("tweets") or [])
            kept_tweets = []
            removed_here = []
            for t in tweets:
                tid = str(t.get("id_str") or t.get("id") or "")
                if tid in target_ids:
                    removed_here.append(tid)
                else:
                    kept_tweets.append(t)

            if removed_here:
                users_dict[canon_key]["tweets"] = kept_tweets
                for rid in removed_here:
                    if rid and rid not in deleted_set:
                        existing_deleted.append(rid)
                        deleted_set.add(rid)
                total_pruned += len(removed_here)
                remaining_tweets_by_user[username] = kept_tweets
                changed = True

        if changed:
            fresh_data["deleted_ids"] = existing_deleted
            fd, tmp = tempfile.mkstemp(suffix=".json")
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    json.dump(fresh_data, f, ensure_ascii=False, separators=(",", ":"))
                res = subprocess.run(
                    ["gh", "gist", "edit", gid, "-f", fresh_fn, tmp],
                    capture_output=True,
                    text=True,
                )
                if res.returncode != 0:
                    print(f"⚠️ Failed updating child Gist {gid}: {res.stderr.strip()}", file=sys.stderr)
                else:
                    updated_child_count += 1
            finally:
                if os.path.exists(tmp):
                    os.unlink(tmp)

        if idx % 20 == 0 or idx == len(gid_to_users):
            print(f"  [{idx}/{len(gid_to_users)}] child Gists processed (updated={updated_child_count}, pruned={total_pruned}).")

    # Master Gist の代表サムネイル・cats・cat_thumbs を整合性同期
    if remaining_tweets_by_user:
        fresh_fn, fresh_master = fetch_gist_data(master_gist_id)
        initial_user_gists = dict(fresh_master.get("user_gists", {}))
        ug = fresh_master.get("user_gists", {})
        master_tweets = list(fresh_master.get("tweets") or [])
        master_changed = False
        touched_master_users = set()

        for username, remaining in remaining_tweets_by_user.items():
            canon, entry = find_user_gist_entry(ug, username)
            if not canon or entry is None:
                continue

            # 代表サムネイルが削除された場合に更新
            dead_ids = dead_ids_by_user.get(username) or set()
            current_thumb = next(
                (t for t in master_tweets if extract_username(t).lower() == canon.lower()),
                None,
            )
            current_thumb_id = str(current_thumb.get("id_str") or current_thumb.get("id") or "") if current_thumb else ""
            if current_thumb is None or current_thumb_id in dead_ids:
                if remaining:
                    new_thumb = build_master_thumbnail_entry(canon, remaining)
                    if new_thumb:
                        master_tweets = [
                            t for t in master_tweets if extract_username(t).lower() != canon.lower()
                        ]
                        master_tweets.insert(0, new_thumb)
                        master_changed = True
                        touched_master_users.add(canon)

            # 既に cats を持つアカウントは残存投稿から cats / cat_thumbs を再計算
            if isinstance(entry, dict) and entry.get("cats"):
                new_cats, new_thumbs = compute_account_category_metadata(remaining, {})
                if entry.get("cats") != new_cats or entry.get("cat_thumbs") != new_thumbs:
                    updated = dict(entry)
                    if new_cats:
                        updated["cats"] = new_cats
                    else:
                        updated.pop("cats", None)
                    if new_thumbs:
                        updated["cat_thumbs"] = new_thumbs
                    else:
                        updated.pop("cat_thumbs", None)
                    ug[canon] = updated
                    master_changed = True
                    touched_master_users.add(canon)

        if master_changed:
            fresh_master["user_gists"] = ug
            fresh_master["tweets"] = master_tweets
            ok, err = validate_master_gist_update(initial_user_gists, fresh_master, platform=platform)
            if not ok:
                print(f"🚨 ABORTED Master Gist sync: {err}", file=sys.stderr)
                sys.exit(1)
            write_master_gist_safely(
                master_gist_id,
                fresh_fn,
                fresh_master,
                get_master_asset_path_for_platform(platform),
                touched_users=touched_master_users,
                platform=platform,
            )
            print("✅ Master Gist thumbnails & category metadata synced.")
        else:
            print("ℹ️ Master Gist unchanged.")

    return updated_child_count, total_pruned


def parse_args():
    p = argparse.ArgumentParser(
        description="Prune permanently dead (404/410) media posts from Gists while preserving suspended accounts."
    )
    p.add_argument("--platform", default="x", choices=["x", "instagram", "tiktok"])
    p.add_argument("--scope", default="pinned", choices=["pinned", "favorites", "all"])
    p.add_argument("--max-accounts", type=int, default=0)
    p.add_argument("--workers", type=int, default=20)
    p.add_argument(
        "--include-protected",
        action="store_true",
        help="Also delete 404 posts from protected/private accounts (default: keep)",
    )
    p.add_argument("--report-json", default=None)
    p.add_argument(
        "--apply",
        action="store_true",
        help="Write deletions back to child/Master Gists (default: dry-run)",
    )
    return p.parse_args()


def main():
    args = parse_args()
    load_env_defaults()
    platform = normalize_platform(args.platform)
    master_id, fav_id = resolve_platform_gists(platform)
    if not master_id or (args.scope != "all" and not fav_id):
        print("❌ Error: MASTER_GIST_ID (and FAVORITE_GIST_ID for pinned/favorites) are required.", file=sys.stderr)
        sys.exit(1)

    print(f"🚀 Loading Master Gist (platform={platform}, scope={args.scope}, apply={args.apply})...")
    _, master_data = fetch_gist_data(master_id)
    if args.scope == "all":
        targets = resolve_all_active_accounts(master_data)
    else:
        fav_data = fetch_favorites_json(fav_id)
        targets = resolve_target_accounts(master_data, fav_data, scope=args.scope)

    if args.max_accounts > 0:
        targets = targets[: args.max_accounts]
    print(f"📋 Target accounts: {len(targets)}")

    unique_gids = list(dict.fromkeys(gid for _, gid in targets))
    print(f"📥 Fetching {len(unique_gids)} unique child Gist(s)...")
    gist_cache = {}
    with ThreadPoolExecutor(max_workers=6) as ex:
        futs = {ex.submit(fetch_gist_data, gid): gid for gid in unique_gids}
        for idx, fut in enumerate(as_completed(futs), 1):
            gid = futs[fut]
            try:
                fn, data = fut.result()
                gist_cache[gid] = {"filename": fn, "data": data}
            except Exception as e:
                print(f"⚠️ Failed fetching child Gist {gid}: {e}", file=sys.stderr)
            if idx % 25 == 0 or idx == len(unique_gids):
                print(f"  [{idx}/{len(unique_gids)}] child Gists fetched.")

    work_items = []  # (username, tid, media_urls)
    for username, gid in targets:
        ginfo = gist_cache.get(gid)
        if not ginfo:
            continue
        tweets = get_user_tweets(ginfo["data"], username)
        for t in tweets:
            media = t.get("media_urls") or []
            tid = str(t.get("id_str") or t.get("id") or "")
            if media and tid:
                work_items.append((username, tid, media))

    print(f"🔎 Probing {len(work_items)} post(s) via HTTP HEAD...")
    t0 = time.time()
    sess = create_http_session(pool_size=max(args.workers + 4, 24))
    reason_counts = Counter()
    dead_candidates = []  # (username, tid)

    def _probe_one(item):
        username, tid, media = item
        state, code = probe_post_media(sess, media)
        return username, tid, state, code

    with ThreadPoolExecutor(max_workers=args.workers) as ex:
        futs = [ex.submit(_probe_one, item) for item in work_items]
        for idx, fut in enumerate(as_completed(futs), 1):
            username, tid, state, _ = fut.result()
            if state == "dead":
                dead_candidates.append((username, tid))
            else:
                _, reason = decide_prune_action(state)
                reason_counts[reason] += 1
            if idx % 5000 == 0 or idx == len(work_items):
                elapsed = max(time.time() - t0, 0.001)
                print(
                    f"  [{idx}/{len(work_items)}] {idx / elapsed:.1f} posts/s "
                    f"(404_candidates={len(dead_candidates)}, 403={reason_counts['kept_http_403']})"
                )

    dead_ids_by_user = defaultdict(set)
    if dead_candidates:
        if platform == "x":
            print(f"🛡️ Verifying {len(dead_candidates)} 404/410 candidate(s) via X Syndication API (to protect suspended accounts)...")
            # 同一アカウント内で suspended が判明しても念のため投稿単位で確認（API は軽量）
            with ThreadPoolExecutor(max_workers=min(args.workers, 12)) as ex:
                futs = {
                    ex.submit(check_x_post_status_via_syndication, sess, tid): (u, tid)
                    for u, tid in dead_candidates
                }
                for fut in as_completed(futs):
                    u, tid = futs[fut]
                    syn_state = fut.result()
                    should_delete, reason = decide_prune_action(
                        "dead",
                        syndication_state=syn_state,
                        include_protected=args.include_protected,
                    )
                    reason_counts[reason] += 1
                    if should_delete:
                        dead_ids_by_user[u].add(tid)
        else:
            for u, tid in dead_candidates:
                should_delete, reason = decide_prune_action("dead")
                reason_counts[reason] += 1
                if should_delete:
                    dead_ids_by_user[u].add(tid)

    total_to_delete = sum(len(v) for v in dead_ids_by_user.values())
    summary = {
        "platform": platform,
        "scope": args.scope,
        "total_accounts": len(targets),
        "total_posts_checked": len(work_items),
        "accounts_with_deletions": len(dead_ids_by_user),
        "posts_to_delete": total_to_delete,
        "breakdown": dict(sorted(reason_counts.items())),
        "elapsed_seconds": round(time.time() - t0, 1),
    }

    print("\n================ PRUNE DEAD MEDIA SUMMARY ================")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    print("==========================================================")

    if args.report_json:
        with open(args.report_json, "w", encoding="utf-8") as f:
            json.dump(summary, f, ensure_ascii=False, indent=2)

    if args.apply:
        prune_dead_posts_in_gists(platform, master_id, targets, dead_ids_by_user)
    else:
        print("🔍 Dry-run mode: no Gists were modified. Pass --apply to delete confirmed dead posts.")


if __name__ == "__main__":
    main()
