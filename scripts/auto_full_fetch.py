#!/usr/bin/env python3
"""
[JA] バッジ未付与アカウント（full_fetched!=true かつ full_classified!=true、
     Candidate・Unavailable 除外）を優先順（チェックポイント再開中 → Pinned → Favorites → Users、
     各グループ内は最新ポストが新しい順）で最大 N 件選出し、--fetch-all を自動実行するスクリプト。
     - --classify-and-prune あり: 全件取得＋分類・other自動削除 → グリーンバッジ
     - --classify-and-prune なし: 全件取得のみ → オレンジバッジ
     - X の 429 レート制限 (exit 42) 検知時はチェックポイントを保持したまま待機せず即座に終了し、
       次サイクルの先頭で自動再開させることで待ち時間を最小化する。

[EN] Automatically selects up to N unbadged accounts (excluding Candidates and Unavailable),
     prioritizing active resume checkpoints, then Pinned -> Favorites -> Users (newest post first
     within each group), and runs --fetch-all (with optional --classify-and-prune).
     On X HTTP 429 (exit 42), exits immediately without sleeping so the master loop proceeds
     to non-X steps and resumes the checkpoint on the next cycle.
"""

import argparse
import os
import random
import signal
import subprocess
import sys
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
PROJECT_DIR = os.path.dirname(SCRIPT_DIR)
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from adaptive_cooldown import compute_adaptive_account_cooldown
from append_to_gist import (
    GITHUB_AUTH_EXIT_CODE,
    extract_username,
    fetch_gist_data,
    get_gist_id_from_entry,
    get_tweet_sort_key,
    normalize_platform,
)
from extract_media import load_resume_state
from gist_media_utils import (
    fetch_favorites_json,
    load_env_defaults,
    resolve_platform_gists,
)


def _build_master_latest_ts_map(master_data):
    """Master Gist の代表 tweets から {username_lower: sort_key_ms} を構築する"""
    latest_map = {}
    for t in (master_data.get("tweets") or []):
        if not isinstance(t, dict):
            continue
        u = extract_username(t)
        if not u:
            continue
        ul = u.lower()
        ts = int(get_tweet_sort_key(t) or 0)
        if ts > latest_map.get(ul, 0):
            latest_map[ul] = ts
    return latest_map


def _get_entry_latest_ts(entry, u_lower, master_latest_map):
    """
    アカウントの最新ポスト日時（ms epoch）を算出する。
    Flutter アプリのギャラリー並び順と一致させるため、Master Gist 代表ツイートの
    実投稿日時（created_at / Snowflake）を優先し、無い場合のみ last_media_updated_at にフォールバックする。
    """
    tweet_ts = int(master_latest_map.get(u_lower, 0) or 0)
    if tweet_ts > 0:
        return tweet_ts
    raw_last = entry.get("last_media_updated_at")
    try:
        return int(raw_last or 0)
    except (TypeError, ValueError):
        return 0


def _get_entry_weight(entry):
    """lightest ソート用の推定ポスト/メディア数（少ないほど軽い）"""
    for key in ("x_media_count", "media_count", "post_count"):
        raw = entry.get(key)
        try:
            v = int(raw)
            if v > 0:
                return v
        except (TypeError, ValueError):
            continue
    return 10**9


def select_unbadged_accounts(
    master_data,
    fav_data=None,
    *,
    scope="favorites",
    order="priority",
    limit=10,
    has_resume_fn=None,
):
    """
    [JA] バッジ未付与アカウントを選出して username リストを返す。
         - 除外条件: full_fetched=True / full_classified=True / is_candidate=True / is_unavailable=True
         - scope:
           * pinned: Pinned のみ
           * favorites: Pinned -> Favorites
           * all: Pinned -> Favorites -> Users
         - order:
           * priority (default): 再開チェックポイントあり -> グループ (Pinned/Favorites/Users) -> 最新ポスト降順
           * recent: 再開チェックポイントあり -> 全体で最新ポスト降順 -> グループ順
           * lightest: 再開チェックポイントあり -> グループ -> 投稿数/メディア数昇順 -> 最新ポスト降順
    """
    if limit is not None and int(limit) <= 0:
        return []

    user_gists = master_data.get("user_gists", {})
    if not isinstance(user_gists, dict):
        return []

    fav_users_lower = set()
    pinned_users_lower = set()
    has_pinned_users_key = False
    if isinstance(fav_data, dict):
        raw_favs = fav_data.get("favorite_users")
        if raw_favs is None:
            raw_favs = fav_data.get("users") or []
        fav_users_lower = {str(u).lower() for u in (raw_favs or []) if u}
        if isinstance(fav_data.get("pinned_users"), list):
            has_pinned_users_key = True
            pinned_users_lower = {
                str(u).lower() for u in fav_data["pinned_users"] if u
            }

    master_latest_map = _build_master_latest_ts_map(master_data)
    _has_resume = (
        has_resume_fn
        if has_resume_fn is not None
        else (lambda u: load_resume_state(u) is not None)
    )

    candidates = []
    for username, entry in user_gists.items():
        if isinstance(entry, dict):
            if entry.get("full_fetched") is True or entry.get("full_classified") is True:
                continue
            if entry.get("is_candidate") is True:
                continue
            if entry.get("is_unavailable") is True:
                continue
            gid = get_gist_id_from_entry(entry)
            if not gid:
                continue
            prio = int(entry.get("priority_updated_at") or 0)
            entry_dict = entry
        else:
            if not str(entry or "").strip():
                continue
            prio = 0
            entry_dict = {}

        u_lower = username.lower()
        is_fav = u_lower in fav_users_lower
        # favorites.json に pinned_users がある場合はそれを正規のピン留め判定とする
        # （Master Gist の priority_updated_at は新規登録時に非ピンでも >0 が入るため、旧形式のみフォールバック）
        is_pinned = is_fav and (
            (u_lower in pinned_users_lower) if has_pinned_users_key else (prio > 0)
        )

        if scope == "pinned" and not is_pinned:
            continue
        if scope == "favorites" and not is_fav:
            continue

        group_rank = 0 if is_pinned else (1 if is_fav else 2)
        latest_ts = _get_entry_latest_ts(entry_dict, u_lower, master_latest_map)
        resume_rank = 0 if _has_resume(username) else 1

        if order == "recent":
            sort_key = (resume_rank, -latest_ts, group_rank, -prio, u_lower)
        elif order == "lightest":
            weight = _get_entry_weight(entry_dict)
            sort_key = (resume_rank, group_rank, weight, -latest_ts, u_lower)
        else:
            # priority (default): Pinned -> Favorites -> Users、各グループ内は最新ポストが新しい順
            sort_key = (resume_rank, group_rank, -latest_ts, -prio, u_lower)

        candidates.append((sort_key, username))

    candidates.sort(key=lambda x: x[0])
    selected = [u for _, u in candidates]
    if limit is not None:
        return selected[: int(limit)]
    return selected


def run_auto_full_fetch(
    master_gist_id,
    usernames,
    *,
    platform="x",
    classify_and_prune=False,
    adaptive_cooldown=False,
    account_cooldown=5.0,
    account_cooldown_jitter=10.0,
    append_script=None,
    python_bin=None,
    run_cmd_fn=None,
    sleep_fn=None,
    stop_check_fn=None,
):
    """
    [JA] 選出された未バッジアカウントに対し順次 --fetch-all を実行する。
         - exit 42 (X 429): チェックポイント保持のまま即中断し exit 0 扱い（次サイクルへ持ち越し）
         - exit 41 / 45: 即座にその終了コードを返す（マスターループ停止）
         - exit 44: is_unavailable マークを付けて次へ進む
         - exit 43 / その他非 0: 警告して次へ進む（3 連続失敗で打ち切り）
    """
    _run = run_cmd_fn or subprocess.run
    _sleep = sleep_fn or time.sleep
    _stopped = stop_check_fn or (lambda: False)
    append_sh = append_script or os.path.join(PROJECT_DIR, "append_gist.sh")
    py_bin = python_bin or sys.executable

    completed = 0
    deferred_on_429 = False
    consecutive_errors = 0
    total = len(usernames)

    for idx, username in enumerate(usernames, 1):
        if _stopped():
            return 130, completed, deferred_on_429

        mode_label = "green (fetch-all + classify-and-prune)" if classify_and_prune else "orange (fetch-all)"
        print(f"\n🏷️ [Auto Full-Fetch {idx}/{total}] @{username} -> target: {mode_label}")

        cmd = ["bash", append_sh]
        if platform in ("instagram", "tiktok"):
            cmd.extend(["--platform", platform])
        if classify_and_prune:
            cmd.append("--classify-and-prune")
        cmd.extend(["-g", master_gist_id, "-u", username, "--fetch-all"])

        t0 = time.monotonic()
        res = _run(cmd)
        elapsed = max(0.0, time.monotonic() - t0)
        rc = int(getattr(res, "returncode", 0) or 0)
        print(f"⏱️ [Auto Full-Fetch {idx}/{total}] @{username} finished in {elapsed:.1f}s (exit={rc})")

        if rc == 41:
            return 41, completed, deferred_on_429
        if rc == GITHUB_AUTH_EXIT_CODE:
            return GITHUB_AUTH_EXIT_CODE, completed, deferred_on_429
        if rc == 130 or _stopped():
            return 130, completed, deferred_on_429

        if rc == 42:
            deferred_on_429 = True
            print(
                f"⏸️ [Auto Full-Fetch] X rate limit (exit 42) hit on @{username}. "
                f"Checkpoint preserved; skipping wait and deferring remaining account(s) to next cycle."
            )
            return 0, completed, deferred_on_429

        if rc == 44:
            print(f"🚫 [Auto Full-Fetch] @{username} is inaccessible (exit 44). Marking is_unavailable...")
            _run([
                py_bin,
                os.path.join(SCRIPT_DIR, "append_to_gist.py"),
                "--platform",
                platform,
                "-g",
                master_gist_id,
                "-u",
                username,
                "--mark-unavailable",
            ])
            consecutive_errors = 0
        elif rc == 43:
            print(f"⚠️ [Auto Full-Fetch] Temporary server/DOM error (exit 43) for @{username}. Moving to next.")
            consecutive_errors = 0
        elif rc != 0:
            consecutive_errors += 1
            print(f"⚠️ [Auto Full-Fetch] Failed for @{username} (exit={rc}, consecutive={consecutive_errors}/3).")
            if consecutive_errors >= 3:
                print("🚨 [Auto Full-Fetch] 3 consecutive errors; stopping auto full-fetch for this cycle.")
                break
        else:
            consecutive_errors = 0
            completed += 1

        if idx < total and not _stopped():
            if adaptive_cooldown and platform == "x":
                wait_sec, reason = compute_adaptive_account_cooldown(
                    account_elapsed_sec=elapsed,
                    fallback_cooldown=max(0.0, float(account_cooldown)),
                    fallback_jitter=max(0.0, float(account_cooldown_jitter)),
                )
                print(f"⚡ [Adaptive Cooldown] Waiting {wait_sec:.1f}s: {reason}")
                if wait_sec > 0:
                    _sleep(wait_sec)
            else:
                wait_sec = max(0.0, float(account_cooldown))
                if account_cooldown_jitter > 0:
                    wait_sec += random.uniform(0.0, float(account_cooldown_jitter))
                if wait_sec > 0:
                    print(f"⏳ [Auto Full-Fetch] Waiting {wait_sec:.1f}s before next account...")
                    _sleep(wait_sec)

    return 0, completed, deferred_on_429


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        description="Auto full-fetch a bounded batch of unbadged accounts (Pinned -> Favorites -> Users, newest post first)"
    )
    p.add_argument("--platform", default="x", choices=["x", "instagram", "tiktok"])
    p.add_argument("--limit", type=int, default=10, help="Max unbadged accounts to full-fetch in this pass")
    p.add_argument(
        "--scope",
        default="favorites",
        choices=["pinned", "favorites", "all"],
        help="Target gallery scope (default: favorites = Pinned -> Favorites)",
    )
    p.add_argument(
        "--order",
        default="priority",
        choices=["priority", "lightest", "recent"],
        help="Account ordering within scope (default: priority = group order, newest post first)",
    )
    p.add_argument("--classify-and-prune", action="store_true")
    p.add_argument("--adaptive-cooldown", action="store_true")
    p.add_argument("--account-cooldown", type=float, default=5.0)
    p.add_argument("--account-cooldown-jitter", type=float, default=10.0)
    p.add_argument("--dry-run", action="store_true", help="Print selected accounts without running crawls")
    return p.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    if args.limit <= 0:
        return

    load_env_defaults()
    platform = normalize_platform(args.platform)
    master_id, fav_id = resolve_platform_gists(platform)
    if not master_id:
        print("❌ Error: MASTER_GIST_ID is required.", file=sys.stderr)
        sys.exit(1)

    _, master_data = fetch_gist_data(master_id)
    fav_data = fetch_favorites_json(fav_id) if fav_id else None

    targets = select_unbadged_accounts(
        master_data,
        fav_data,
        scope=args.scope,
        order=args.order,
        limit=args.limit,
    )
    print(
        f"🏷️ [Auto Full-Fetch] Selected {len(targets)} unbadged account(s) "
        f"(scope={args.scope}, order={args.order}, limit={args.limit}, "
        f"classify_and_prune={args.classify_and_prune})."
    )
    if not targets:
        print("🎉 [Auto Full-Fetch] No unbadged accounts remaining in scope!")
        return

    if args.dry_run:
        for i, u in enumerate(targets, 1):
            print(f"  {i:2d}. @{u}")
        return

    stop_flag = [False]

    def _on_signal(_sig, _frame):
        stop_flag[0] = True

    signal.signal(signal.SIGINT, _on_signal)
    signal.signal(signal.SIGTERM, _on_signal)

    rc, completed, deferred_429 = run_auto_full_fetch(
        master_id,
        targets,
        platform=platform,
        classify_and_prune=args.classify_and_prune,
        adaptive_cooldown=args.adaptive_cooldown,
        account_cooldown=args.account_cooldown,
        account_cooldown_jitter=args.account_cooldown_jitter,
        stop_check_fn=lambda: stop_flag[0],
    )
    print(
        f"📌 [Auto Full-Fetch] Summary: completed={completed}/{len(targets)}, "
        f"deferred_on_429={deferred_429}, exit={rc}"
    )
    if rc != 0:
        sys.exit(rc)


if __name__ == "__main__":
    main()
