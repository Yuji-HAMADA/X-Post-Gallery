#!/usr/bin/env python3
"""
[JA] オレンジバッジ（full_fetched=true かつ full_classified!=true）のアカウントを対象に、
     X へアクセスせず既存の子 Gist ポストを GPU（SigLIP2 ONNX）で全件分類し、
     'other' 判定の投稿を自動削除（deleted_ids 追記・全件 other 時は保護）したうえで
     子 Gist と Master Gist（full_classified=true, cats, cat_thumbs, 件数, サムネ）を更新し
     グリーンバッジへ昇格させるスクリプト。

[EN] Promotes orange-badge accounts (full_fetched=true, full_classified!=true) to green-badge
     (full_classified=true) without touching X: classifies existing child Gist posts with GPU
     SigLIP2 ONNX, auto-prunes 'other' posts (recording deleted_ids with all-other guard),
     and updates child Gists + Master Gist safely.

Usage:
    ./.venv/bin/python scripts/classify_full_fetched.py --dry-run
    ./.venv/bin/python scripts/classify_full_fetched.py --apply --max-accounts 80 --max-child-gists 60
    ./.venv/bin/python scripts/classify_full_fetched.py --apply -u some_user
"""

import argparse
import os
import sys
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from adaptive_cooldown import (
    DEFAULT_GIST_EDIT_LIMIT_PER_HOUR,
    GIST_EDIT_HISTORY_FILE,
    load_recent_gist_edit_timestamps,
    record_gist_edits,
)
from append_to_gist import (
    build_master_thumbnail_entry,
    check_user_has_video,
    count_user_media_items,
    extract_username,
    fetch_gist_data,
    find_user_gist_entry,
    get_gist_id_from_entry,
    get_latest_tweet_timestamp_ms,
    get_master_asset_path_for_platform,
    get_user_tweets,
    is_multi_user_format,
    normalize_platform,
    validate_master_gist_update,
    write_master_gist_safely,
)
from classify_media import (
    CATEGORIES,
    Siglip2OnnxClassifier,
    append_edit_timestamp,
    apply_classification_and_prune_to_tweets,
    create_http_session,
    extract_rate_limit_retry_after,
    fetch_child_gists_parallel,
    fetch_favorites_json,
    filter_active_user_tweets,
    load_cache,
    load_env_defaults,
    make_lazy_classify_batch_fn,
    patch_gist_file,
    resolve_platform_gists,
    run_classification_pipeline,
    save_cache,
)


def resolve_orange_accounts(
    master_data,
    fav_data=None,
    *,
    scope="all",
    users_filter=None,
):
    """
    [JA] Master Gist からオレンジバッジ対象（full_fetched=True, full_classified!=True,
         is_candidate!=True, is_unavailable!=True）の (username, gist_id) 一覧を返す。
         並び順は Pinned -> Favorites -> その他（優先度降順）。
    """
    user_gists = master_data.get("user_gists", {})
    if not isinstance(user_gists, dict):
        return []

    fav_users_lower = set()
    pinned_users_lower = set()
    has_pinned_users_key = False
    if isinstance(fav_data, dict):
        # favorites.json の正規キーは favorite_users / pinned_users（後方互換で users も許容）
        raw_favs = fav_data.get("favorite_users")
        if raw_favs is None:
            raw_favs = fav_data.get("users") or []
        fav_users_lower = {str(u).lower() for u in (raw_favs or []) if u}
        if isinstance(fav_data.get("pinned_users"), list):
            has_pinned_users_key = True
            pinned_users_lower = {
                str(u).lower() for u in fav_data["pinned_users"] if u
            }

    filter_lower = None
    if users_filter:
        filter_lower = {
            str(u).lstrip("@").strip().lower()
            for u in users_filter
            if str(u).strip()
        }

    candidates = []
    for username, entry in user_gists.items():
        if not isinstance(entry, dict):
            continue
        if entry.get("full_fetched") is not True:
            continue
        if entry.get("full_classified") is True:
            continue
        if entry.get("is_candidate") is True:
            continue
        if entry.get("is_unavailable") is True:
            continue

        gid = get_gist_id_from_entry(entry)
        if not gid:
            continue

        u_lower = username.lower()
        if filter_lower is not None and u_lower not in filter_lower:
            continue

        prio = int(entry.get("priority_updated_at") or 0)
        is_fav = u_lower in fav_users_lower
        # favorites.json に pinned_users がある場合はそれを正規のピン留め判定とする
        is_pinned = is_fav and (
            (u_lower in pinned_users_lower) if has_pinned_users_key else (prio > 0)
        )

        if scope == "pinned" and not is_pinned:
            continue
        if scope == "favorites" and not is_fav:
            continue
        if scope == "users" and is_fav:
            continue

        # 優先順位: Pinned(0) -> Favorites(1) -> その他(2)、同グループ内は priority 降順
        rank = 0 if is_pinned else (1 if is_fav else 2)
        candidates.append((rank, -prio, u_lower, username, gid))

    candidates.sort()
    return [(username, gid) for _, _, _, username, gid in candidates]


def _set_user_tweets_in_child_data(child_data, username, kept_tweets, extra_deleted_ids):
    """
    [JA] 子 Gist データ構造（multi-user / 単一ユーザー両対応）のツイート配列と
         deleted_ids をインプレース更新する。
    """
    if is_multi_user_format(child_data):
        users_map = child_data.setdefault("users", {})
        canon_key = next(
            (k for k in users_map.keys() if k.lower() == username.lower()),
            username,
        )
        user_obj = users_map.get(canon_key)
        if isinstance(user_obj, dict):
            user_obj["tweets"] = kept_tweets
        else:
            users_map[canon_key] = {"tweets": kept_tweets}
    else:
        child_data["tweets"] = kept_tweets

    if extra_deleted_ids:
        existing_del = list(child_data.get("deleted_ids") or [])
        seen = {str(x) for x in existing_del if x}
        added = False
        for pid in extra_deleted_ids:
            sid = str(pid or "")
            if sid and sid not in seen:
                existing_del.append(sid)
                seen.add(sid)
                added = True
        if added:
            child_data["deleted_ids"] = existing_del


def compute_step0_shared_gist_cap(
    requested_cap,
    *,
    history_file=GIST_EDIT_HISTORY_FILE,
    limit_per_hour=DEFAULT_GIST_EDIT_LIMIT_PER_HOUR,
    share_ratio=0.5,
):
    """
    [JA] マスターループ Step 0 実行時に直近 60 分の共有 Gist 編集履歴を参照し、
         空き枠 × share_ratio を上限とした実行キャップを返す。
         通常は 0.5（Step 1/2 用に半分温存）、--priority-mode 時は 1.0（空き枠を全振り）。
    """
    if requested_cap is None or int(requested_cap) <= 0:
        return int(requested_cap or 0), 0
    used = len(load_recent_gist_edit_timestamps(history_file=history_file))
    available = max(0, int(limit_per_hour) - used)
    shared_cap = int(available * float(share_ratio))
    return min(int(requested_cap), shared_cap), used


def apply_orange_to_green_updates(
    master_gist_id,
    targets,
    gist_cache,
    post_results,
    *,
    platform="x",
    force=False,
    apply_delay=2.0,
    max_child_gists=0,
    edit_log_file=None,
    skip_refetch=False,
    fetch_gist_fn=None,
    patch_gist_fn=None,
    write_master_fn=None,
    record_edit_fn=None,
    shared_gist_history_file=None,
    priority_mode=False,
):
    """
    [JA] 分類結果をもとに子 Gist の tag 更新・other prune（deleted_ids 追記）と
         Master Gist の full_classified=true 昇格を安全に反映する。
    """
    _fetch_gist = fetch_gist_fn or fetch_gist_data
    _patch_gist = patch_gist_fn or patch_gist_file
    _write_master = write_master_fn or write_master_gist_safely
    _record_edit = record_edit_fn or record_gist_edits

    effective_max_child_gists = int(max_child_gists or 0)
    share_ratio = 1.0 if priority_mode else 0.5
    # Step 0（単独ループの --edit-log-file なし）かつ上限指定時は、共有60分枠の空きに応じて自動調整
    if edit_log_file is None and effective_max_child_gists > 0 and shared_gist_history_file != "":
        hist_path = shared_gist_history_file or GIST_EDIT_HISTORY_FILE
        shared_cap, used_60m = compute_step0_shared_gist_cap(
            effective_max_child_gists,
            history_file=hist_path,
            share_ratio=share_ratio,
        )
        if shared_cap < effective_max_child_gists:
            mode_note = "priority full-budget" if priority_mode else "preserving half for Step 1/2"
            print(
                f"⚖️ [Shared Gist Budget] Adjusting Step 0 child Gist cap {effective_max_child_gists} -> {shared_cap} "
                f"(60m edits used={used_60m}/{DEFAULT_GIST_EDIT_LIMIT_PER_HOUR}h; {mode_note})."
            )
            effective_max_child_gists = shared_cap
        if effective_max_child_gists == 0:
            # 0件のときは変更あり子GistのPATCHをスキップするため負のセンチネルを使う
            effective_max_child_gists = -1

    gid_to_users = {}
    for username, gid in targets:
        gid_to_users.setdefault(gid, []).append(username)

    total_gids = len(gid_to_users)
    updated_child_count = 0
    failed_child_count = 0
    total_pruned_posts = 0
    rate_limit_stopped = False
    retry_after_sec = 0
    promoted_meta = {}  # username -> dict(cats, cat_thumbs, post_count, media_count, has_video, master_thumb, latest_ts, pruned_count)

    cap_label = (
        ", cap=0 (budget preserved)"
        if effective_max_child_gists < 0
        else (f", cap={effective_max_child_gists}" if effective_max_child_gists > 0 else "")
    )
    print(f"☁️ Applying prune & green-badge updates to {total_gids} child Gist(s) (delay={apply_delay}s{cap_label})...")

    t_start = time.time()
    api_sess = create_http_session(pool_size=4)
    try:
        for idx, (gid, usernames) in enumerate(gid_to_users.items(), 1):
            if skip_refetch and gid in gist_cache:
                fresh_fn = gist_cache[gid]["filename"]
                fresh_data = gist_cache[gid]["data"]
            else:
                try:
                    fresh_fn, fresh_data = _fetch_gist(gid)
                except Exception as e:
                    print(f"⚠️ Failed re-fetching child Gist {gid}: {e}", file=sys.stderr)
                    failed_child_count += 1
                    continue

            gist_changed = False
            local_promoted = {}
            local_pruned = 0

            for username in usernames:
                raw_tweets = get_user_tweets(fresh_data, username)
                tweets = filter_active_user_tweets(fresh_data, username)
                if not tweets:
                    continue

                res = apply_classification_and_prune_to_tweets(tweets, post_results, force=force)
                kept_tweets = res["kept_tweets"]
                pruned_ids = res["pruned_ids"]

                if res["kept_all_to_avoid_empty"]:
                    print(f"  ⚠️ @{username}: all posts classified as 'other'; keeping all {len(kept_tweets)} post(s) and marking green.")
                elif pruned_ids:
                    print(f"  🧹 @{username}: pruned {len(pruned_ids)} 'other' post(s) -> {len(kept_tweets)} kept.")

                if res["changed"] or len(kept_tweets) != len(raw_tweets):
                    _set_user_tweets_in_child_data(fresh_data, username, kept_tweets, pruned_ids)
                    gist_changed = True

                local_pruned += len(pruned_ids)
                local_promoted[username] = {
                    "cats": res["cats"],
                    "cat_thumbs": res["cat_thumbs"],
                    "post_count": len(kept_tweets),
                    "media_count": count_user_media_items(kept_tweets),
                    "has_video": check_user_has_video(kept_tweets),
                    "master_thumb": build_master_thumbnail_entry(username, kept_tweets),
                    "latest_ts": get_latest_tweet_timestamp_ms(kept_tweets),
                    "pruned_count": len(pruned_ids),
                }

            if gist_changed:
                if effective_max_child_gists < 0 or (
                    effective_max_child_gists > 0 and updated_child_count >= effective_max_child_gists
                ):
                    shown_cap = 0 if effective_max_child_gists < 0 else effective_max_child_gists
                    print(
                        f"⏸️ Reached --max-child-gists cap ({shown_cap}) to stay within "
                        "GitHub's ~100 Gist edits/hour limit. Committing completed progress to Master Gist."
                    )
                    break

                ok, err = _patch_gist(gid, fresh_fn, fresh_data, session=api_sess)
                if not ok:
                    print(f"⚠️ Failed to update child Gist {gid}: {err}", file=sys.stderr)
                    failed_child_count += 1
                    is_rl = err.startswith("RATE_LIMIT") or "rate limit" in err.lower()
                    if is_rl:
                        rate_limit_stopped = True
                        retry_after_sec = max(
                            retry_after_sec,
                            extract_rate_limit_retry_after(err),
                        )
                        print(
                            "🛑 Hit GitHub Gist-edit secondary rate limit (~100 edits/hour). "
                            "Stopping remaining child Gist PATCHes and committing completed updates to Master Gist.",
                            file=sys.stderr,
                        )
                        break
                    continue

                updated_child_count += 1
                append_edit_timestamp(edit_log_file)
                _record_edit(1)
                if apply_delay > 0:
                    time.sleep(apply_delay)

            if local_promoted:
                promoted_meta.update(local_promoted)
                total_pruned_posts += local_pruned

            if idx % 20 == 0 or idx == total_gids:
                elapsed = max(time.time() - t_start, 0.001)
                print(
                    f"  [{idx}/{total_gids}] child Gists processed "
                    f"(updated={updated_child_count}, promoted={len(promoted_meta)}, "
                    f"pruned={total_pruned_posts}, failed={failed_child_count}, {elapsed:.1f}s)."
                )
    finally:
        api_sess.close()

    print(
        f"📌 Child Gist summary: updated={updated_child_count}, failed={failed_child_count}, "
        f"promoted={len(promoted_meta)}, pruned_other={total_pruned_posts}, "
        f"rate_limit_stopped={rate_limit_stopped}, retry_after={retry_after_sec}"
    )

    if not promoted_meta:
        return {
            "updated_child_count": updated_child_count,
            "failed_child_count": failed_child_count,
            "promoted_count": 0,
            "pruned_other_count": total_pruned_posts,
            "rate_limit_stopped": rate_limit_stopped,
            "retry_after_sec": retry_after_sec,
            "master_updated": False,
        }

    # Master Gist を最新再取得して full_classified=true・cats・件数・代表サムネイルを反映
    fresh_filename, fresh_master = _fetch_gist(master_gist_id)
    initial_user_gists = dict(fresh_master.get("user_gists", {}))
    ug = fresh_master.get("user_gists", {})
    master_tweets = list(fresh_master.get("tweets") or [])
    master_changed = False
    touched_master_users = set()

    for username, meta in promoted_meta.items():
        canon, entry = find_user_gist_entry(ug, username)
        if not canon or not isinstance(entry, dict):
            continue
        if entry.get("is_candidate") is True:
            continue

        updated = dict(entry)
        updated["full_fetched"] = True
        updated["full_classified"] = True
        updated["post_count"] = meta["post_count"]
        updated["media_count"] = meta["media_count"]
        if meta["has_video"]:
            updated["has_video"] = True
        else:
            updated.pop("has_video", None)

        if meta["cats"]:
            updated["cats"] = meta["cats"]
        else:
            updated.pop("cats", None)
        if meta["cat_thumbs"]:
            updated["cat_thumbs"] = meta["cat_thumbs"]
        else:
            updated.pop("cat_thumbs", None)

        if meta["pruned_count"] > 0 and meta["latest_ts"]:
            updated["last_media_updated_at"] = meta["latest_ts"]

        if updated != entry:
            ug[canon] = updated
            master_changed = True
            touched_master_users.add(canon)

        desired_thumb = meta.get("master_thumb") or {}
        if desired_thumb:
            # username の正規表記を揃える
            desired_thumb = dict(desired_thumb)
            desired_thumb["username"] = canon
            existing_idx = next(
                (i for i, t in enumerate(master_tweets) if extract_username(t).lower() == canon.lower()),
                None,
            )
            if existing_idx is None:
                master_tweets.insert(0, desired_thumb)
                master_changed = True
                touched_master_users.add(canon)
            else:
                cur_t = master_tweets[existing_idx]
                if (
                    str(cur_t.get("id_str") or "") != str(desired_thumb.get("id_str") or "")
                    or cur_t.get("media_urls") != desired_thumb.get("media_urls")
                    or cur_t.get("video_url") != desired_thumb.get("video_url")
                    or bool(cur_t.get("is_pinned", False)) != bool(desired_thumb.get("is_pinned", False))
                ):
                    master_tweets[existing_idx] = desired_thumb
                    master_changed = True
                    touched_master_users.add(canon)

    master_updated = False
    if master_changed:
        fresh_master["user_gists"] = ug
        fresh_master["tweets"] = master_tweets
        ok, err = validate_master_gist_update(initial_user_gists, fresh_master, platform=platform)
        if not ok:
            print(f"🚨 ABORTED Master Gist update: {err}", file=sys.stderr)
            sys.exit(1)
        _write_master(
            master_gist_id,
            fresh_filename,
            fresh_master,
            get_master_asset_path_for_platform(platform),
            touched_users=touched_master_users,
            platform=platform,
        )
        _record_edit(1)
        master_updated = True
        print(f"✅ Promoted {len(touched_master_users)} account(s) to green badge (full_classified=true) in Master Gist.")
    else:
        print("ℹ️ Master Gist already up to date.")

    return {
        "updated_child_count": updated_child_count,
        "failed_child_count": failed_child_count,
        "promoted_count": len(promoted_meta),
        "pruned_other_count": total_pruned_posts,
        "rate_limit_stopped": rate_limit_stopped,
        "retry_after_sec": retry_after_sec,
        "master_updated": master_updated,
    }


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        description="Promote orange-badge (full_fetched, !full_classified) accounts to green-badge (full_classified) via GPU classify & prune without X crawling"
    )
    p.add_argument("--platform", default="x", choices=["x", "instagram", "tiktok"])
    p.add_argument(
        "--scope",
        default="all",
        choices=["all", "pinned", "favorites", "users"],
        help="Target account scope (default: all non-Candidate orange accounts)",
    )
    p.add_argument(
        "-u",
        "--user",
        action="append",
        dest="users",
        default=None,
        help="Limit to specific username(s) (repeatable or comma-separated)",
    )
    p.add_argument("--max-accounts", type=int, default=0, help="Max accounts per run (0 = all)")
    p.add_argument("--batch-size", type=int, default=48, help="ONNX inference batch size")
    p.add_argument("--workers", type=int, default=32, help="Image download/preprocess threads")
    p.add_argument("--apply-delay", type=float, default=2.0, help="Delay seconds between child Gist PATCHes")
    p.add_argument(
        "--max-child-gists",
        type=int,
        default=0,
        help="Max child Gist PATCHes per run (0 = unlimited; e.g. 85 for GitHub ~100 edits/hour limit)",
    )
    p.add_argument(
        "--min-shared-budget",
        type=int,
        default=0,
        help="Fast pre-check before Master Gist fetch: skip immediately if shared 60m Step-0 budget is below N (0 = disabled)",
    )
    p.add_argument(
        "--priority-mode",
        action="store_true",
        help="Allocate 100%% of available 60m shared Gist edit budget to orange-to-green instead of reserving half for Step 1/2",
    )
    p.add_argument(
        "--edit-log-file",
        default=None,
        help="Append Unix timestamp of each completed child Gist PATCH to this file for sliding-window pacing",
    )
    p.add_argument(
        "--skip-refetch",
        action="store_true",
        help="Skip re-fetching child Gists before patching (safe ONLY when crawler is stopped)",
    )
    p.add_argument("--cache-save-interval", type=float, default=30.0)
    p.add_argument("--cache-file", default=None)
    p.add_argument("--force", action="store_true", help="Ignore existing cat tags / cache and re-classify")
    p.add_argument(
        "--apply",
        action="store_true",
        help="Write pruned child Gists and full_classified=true to Master Gist (default: dry-run)",
    )
    p.add_argument(
        "--dry-run",
        action="store_true",
        help="Explicitly run in dry-run mode without writing Gists (default when --apply is omitted)",
    )
    return p.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    do_apply = bool(args.apply and not args.dry_run)
    # インターリーブ実行時の軽量プリチェック: 共有60分枠の空きが少なければ Master Gist 取得前に即スキップしてタイムライン取得へ譲る
    if (
        do_apply
        and args.edit_log_file is None
        and args.min_shared_budget > 0
        and args.max_child_gists > 0
    ):
        shared_cap, used_60m = compute_step0_shared_gist_cap(
            args.max_child_gists,
            share_ratio=1.0 if args.priority_mode else 0.5,
        )
        if shared_cap < args.min_shared_budget:
            print(
                f"⏭️ [Shared Gist Budget] Only {shared_cap} Step-0 slot(s) available "
                f"(60m edits used={used_60m}/{DEFAULT_GIST_EDIT_LIMIT_PER_HOUR}h < min {args.min_shared_budget}). "
                f"Skipping orange-to-green pass to proceed immediately to crawling."
            )
            return
    load_env_defaults()
    platform = normalize_platform(args.platform)
    master_id, fav_id = resolve_platform_gists(platform)
    if not master_id:
        print("❌ Error: MASTER_GIST_ID is required.", file=sys.stderr)
        sys.exit(1)

    users_filter = None
    if args.users:
        users_filter = []
        for item in args.users:
            users_filter.extend(part.strip() for part in str(item).split(",") if part.strip())

    cache_path = args.cache_file or os.path.join("data", f"classify_cache_{platform}.json")
    cache = {} if args.force else load_cache(cache_path)

    print(
        f"🚀 Loading Master Gist (platform={platform}, scope={args.scope}, "
        f"force={args.force}, apply={do_apply})..."
    )
    _, master_data = fetch_gist_data(master_id)
    fav_data = fetch_favorites_json(fav_id) if fav_id else None

    all_targets = resolve_orange_accounts(
        master_data,
        fav_data,
        scope=args.scope,
        users_filter=users_filter,
    )
    total_remaining = len(all_targets)
    targets = all_targets[: args.max_accounts] if args.max_accounts > 0 else all_targets
    print(f"📋 Target orange accounts: {len(targets)} (remaining in scope: {total_remaining})")

    if not targets:
        print("🎉 No orange-badge accounts remaining in scope!")
        return

    unique_gids = list(dict.fromkeys(gid for _, gid in targets))
    gist_cache = fetch_child_gists_parallel(unique_gids, fetch_gist_fn=fetch_gist_data)

    work_items = []
    seen_work_ids = set()
    reused_count = 0
    for username, gid in targets:
        ginfo = gist_cache.get(gid)
        if not ginfo:
            continue
        tweets = filter_active_user_tweets(ginfo["data"], username)
        for t in tweets:
            if not isinstance(t, dict):
                continue
            media_urls = t.get("media_urls") or []
            if not media_urls:
                continue
            tid = str(t.get("id_str") or t.get("id") or "")
            if not tid:
                continue
            if not args.force and (tid in cache or t.get("cat") in CATEGORIES):
                if tid not in cache and t.get("cat") in CATEGORIES:
                    cache[tid] = {"cat": t["cat"], "margin": 0.0, "scores": {}}
                reused_count += 1
                continue
            if tid not in seen_work_ids:
                seen_work_ids.add(tid)
                work_items.append((username, tid, media_urls[0]))

    print(f"🖼️ Posts to classify: {len(work_items)} (reused from cache/Gist: {reused_count})")

    if work_items:
        run_classification_pipeline(
            work_items,
            make_lazy_classify_batch_fn(Siglip2OnnxClassifier),
            cache,
            batch_size=args.batch_size,
            workers=args.workers,
            cache_path=cache_path,
            cache_save_interval=args.cache_save_interval,
        )
        save_cache(cache_path, cache)

    if not do_apply:
        total_kept = 0
        total_pruned = 0
        total_all_other_kept = 0
        print("\n--- Dry-run Preview (pass --apply to write child & Master Gists) ---")
        for username, gid in targets:
            ginfo = gist_cache.get(gid)
            if not ginfo:
                continue
            tweets = filter_active_user_tweets(ginfo["data"], username)
            res = apply_classification_and_prune_to_tweets(tweets, cache, force=args.force)
            kept = len(res["kept_tweets"])
            pruned = len(res["pruned_ids"])
            total_kept += kept
            total_pruned += pruned
            if res["kept_all_to_avoid_empty"]:
                total_all_other_kept += 1
            note = " [all-other kept]" if res["kept_all_to_avoid_empty"] else ""
            print(
                f"  @{username:<24} total={len(tweets):>5}  prune_other={pruned:>4}  "
                f"kept={kept:>5}  cats={res['cats']}{note}"
            )
        print(
            f"\n📊 Dry-run total: accounts={len(targets)}, kept={total_kept}, "
            f"would_prune_other={total_pruned}, all_other_protected={total_all_other_kept}"
        )
        return

    apply_orange_to_green_updates(
        master_id,
        targets,
        gist_cache,
        cache,
        platform=platform,
        force=args.force,
        apply_delay=args.apply_delay,
        max_child_gists=args.max_child_gists,
        edit_log_file=args.edit_log_file,
        skip_refetch=args.skip_refetch,
        priority_mode=args.priority_mode,
    )


if __name__ == "__main__":
    main()
