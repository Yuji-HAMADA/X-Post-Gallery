#!/usr/bin/env python3
"""
master_freshness.py - Master Gist の最終メディア更新日時参照・経過日数フィルタユーティリティ

子Gistを一切参照せず、Master Gist の JSON のみから各アカウントの最終メディア更新日時を算出し、
指定日数（デフォルト7日）以上経過しているかを判定する。
"""
import argparse
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from append_to_gist import (
    extract_username,
    fetch_gist_data,
    get_tweet_sort_key,
)

MS_PER_DAY = 86_400_000


def extract_master_media_timestamps(master_data):
    """
    Master Gist データから {username_lower: last_media_updated_at_ms} を抽出する。
    1. user_gists[u].last_media_updated_at（明示的な最終メディア追加・更新日時）を優先。
    2. 未設定の既存アカウントは Master Gist 内 tweets[] の最新投稿時刻にフォールバック。
    3. どちらも取得できない場合は 0（＝未記録・即時取得対象）。
    """
    if not isinstance(master_data, dict):
        return {}

    tweet_ts_map = {}
    for t in master_data.get("tweets", []) or []:
        u = extract_username(t)
        if not u or u == "Unknown":
            continue
        ts = int(get_tweet_sort_key(t) or 0)
        key = u.lower()
        if ts > tweet_ts_map.get(key, 0):
            tweet_ts_map[key] = ts

    result = {}
    user_gists = master_data.get("user_gists", {}) or {}
    for u, entry in user_gists.items():
        key = u.lower()
        explicit_ts = 0
        if isinstance(entry, dict):
            try:
                explicit_ts = int(entry.get("last_media_updated_at") or 0)
            except (TypeError, ValueError):
                explicit_ts = 0
        result[key] = explicit_ts if explicit_ts > 0 else tweet_ts_map.get(key, 0)

    for key, ts in tweet_ts_map.items():
        if key not in result:
            result[key] = ts

    return result


def extract_unavailable_users(master_data):
    """
    Master Gist データから is_unavailable == True のアカウント名（小文字・ソート済み）を抽出する。
    """
    if not isinstance(master_data, dict):
        return []
    user_gists = master_data.get("user_gists", {}) or {}
    return sorted(
        u.lower()
        for u, entry in user_gists.items()
        if isinstance(entry, dict) and entry.get("is_unavailable") is True
    )


def is_user_stale(username, timestamps_map, min_stale_days, now_ms=None, require_timestamp=False):
    """
    アカウントの最終メディア更新日時から min_stale_days 日以上経過しているかを判定する。
    require_timestamp=True の場合、最終更新日時が未記録 (0) なら安全のため False を返す（自動解除誤爆防止）。
    戻り値: (is_stale: bool, elapsed_days: float | None, last_updated_ms: int)
    """
    if min_stale_days <= 0:
        return (False, None, 0) if require_timestamp else (True, None, 0)

    now = int(time.time() * 1000) if now_ms is None else int(now_ms)
    key = (username or "").strip().lower()
    last_ms = int((timestamps_map or {}).get(key, 0) or 0)

    if last_ms <= 0:
        return (False, None, 0) if require_timestamp else (True, None, 0)

    elapsed_ms = now - last_ms
    elapsed_days = round(elapsed_ms / MS_PER_DAY, 2)
    threshold_ms = int(min_stale_days * MS_PER_DAY)
    return (elapsed_ms >= threshold_ms), elapsed_days, last_ms


def main():
    parser = argparse.ArgumentParser(
        description="Inspect Master Gist media freshness without fetching child Gists"
    )
    subparsers = parser.add_subparsers(dest="command")

    p_dump = subparsers.add_parser(
        "dump",
        help="Fetch Master Gist once and write timestamps JSON and/or unavailable users list",
    )
    p_dump.add_argument("-g", "--master-gist-id", required=True, help="Master Gist ID")
    p_dump.add_argument("-o", "--output", default=None, help="Output JSON file path for timestamps")
    p_dump.add_argument(
        "--unavailable-output",
        default=None,
        help="Optional output text file path for is_unavailable usernames (one per line, lowercase)",
    )

    p_check = subparsers.add_parser(
        "check",
        help="Exit 0 if user is stale (>= min-stale-days), exit 1 if fresh (< min-stale-days)",
    )
    p_check.add_argument("--timestamps-file", required=True, help="JSON file created by dump")
    p_check.add_argument("-u", "--user", required=True, help="Target username")
    p_check.add_argument("--min-stale-days", type=float, required=True, help="Minimum days since last media update")
    p_check.add_argument(
        "--require-timestamp",
        action="store_true",
        help="Treat missing/zero timestamps as NOT stale (safe guard for auto-unfavorite)",
    )

    args = parser.parse_args()
    if args.command == "dump":
        if not args.output and not args.unavailable_output:
            print("❌ Error: At least one of --output or --unavailable-output is required.", file=sys.stderr)
            sys.exit(2)
        _, master_data = fetch_gist_data(args.master_gist_id)
        summary = {}
        if args.output:
            ts_map = extract_master_media_timestamps(master_data)
            with open(args.output, "w", encoding="utf-8") as f:
                json.dump(ts_map, f, ensure_ascii=False)
            summary["count"] = len(ts_map)
        if args.unavailable_output:
            unavailable_users = extract_unavailable_users(master_data)
            with open(args.unavailable_output, "w", encoding="utf-8") as f:
                if unavailable_users:
                    f.write("\n".join(unavailable_users) + "\n")
            summary["unavailable_count"] = len(unavailable_users)
        print(json.dumps(summary))
        sys.exit(0)

    if args.command == "check":
        ts_map = {}
        if os.path.exists(args.timestamps_file):
            with open(args.timestamps_file, "r", encoding="utf-8") as f:
                ts_map = json.load(f)
        stale, elapsed_days, last_ms = is_user_stale(
            args.user,
            ts_map,
            args.min_stale_days,
            require_timestamp=args.require_timestamp,
        )
        print(json.dumps({
            "user": args.user,
            "stale": stale,
            "elapsed_days": elapsed_days,
            "last_media_updated_at": last_ms,
        }))
        sys.exit(0 if stale else 1)

    parser.print_help()
    sys.exit(2)


if __name__ == "__main__":
    main()
