#!/usr/bin/env python3
"""
メインギャラリーの表示順を並び替えるスクリプト。
- ピン留めされているグループ（priority_updated_at > 0）、されていないグループ（priority_updated_at == 0）の
  それぞれにおいて、「ポストされた時刻の新しい順」に並び替える。
- メインギャラリーのサムネイルは各Xアカウントの最新メディア付きツイートを使用する。
"""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from append_to_gist import (
    USER_PATTERN,
    build_master_thumbnail_entry,
    check_user_has_video,
    extract_username,
    get_gist_id_from_entry,
    get_master_asset_path_for_platform,
    get_tweet_sort_key,
    get_user_tweets,
    has_media,
    is_instagram_tweet,
    is_non_x_tweet,
    is_tiktok_tweet,
    select_latest_thumbnail_tweet,
    select_pinned_or_latest_thumbnail_tweet,
    snowflake_to_jst_str,
)


def load_token():
    """環境変数または.envファイルからGITHUB_TOKENを取得"""
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        return token.strip()
    env_paths = [".env", os.path.join(os.path.dirname(__file__), "..", ".env")]
    for ep in env_paths:
        if os.path.exists(ep):
            try:
                with open(ep, "r", encoding="utf-8") as f:
                    for line in f:
                        line = line.strip()
                        if line.startswith("GITHUB_TOKEN="):
                            return line.split("=", 1)[1].strip().strip('"').strip("'")
            except Exception:
                pass
    return None


def load_master_gist_id():
    """環境変数または.envファイルから MASTER_GIST_ID (Instagram/TikTok時は各専用変数) を取得"""
    platform = os.environ.get("PLATFORM", "x").strip().lower()
    if platform == "instagram":
        target_key = "IG_MASTER_GIST_ID"
        gid = os.environ.get("IG_MASTER_GIST_ID") or os.environ.get("MASTER_GIST_ID")
    elif platform == "tiktok":
        target_key = "TIKTOK_MASTER_GIST_ID"
        gid = os.environ.get("TIKTOK_MASTER_GIST_ID") or os.environ.get("MASTER_GIST_ID")
    else:
        target_key = "MASTER_GIST_ID"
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
                        if line.startswith(f"{target_key}="):
                            return line.split("=", 1)[1].strip().strip('"').strip("'")
            except Exception:
                pass
    return None


def fetch_gist_json(gist_id):
    """gh api を用いて Gist の JSON データを取得"""
    try:
        res = subprocess.run(
            ["gh", "api", f"gists/{gist_id}"],
            capture_output=True,
            text=True,
            check=True,
        )
        meta = json.loads(res.stdout)
    except Exception as e:
        print(f"❌ Failed to fetch metadata for Gist ({gist_id}): {e}")
        return None, None

    files = meta.get("files", {})
    candidate_names = ["data.json", "gallary_data.json"]
    target_name = None
    for name in candidate_names:
        if name in files:
            target_name = name
            break
    if not target_name:
        for name in files:
            if name.endswith(".json"):
                target_name = name
                break
    if not target_name:
        return None, None

    file_info = files[target_name] or {}
    if not file_info.get("truncated") and isinstance(file_info.get("content"), str):
        try:
            return target_name, json.loads(file_info["content"])
        except Exception:
            pass
    raw_url = file_info.get("raw_url")
    if not raw_url:
        return target_name, None

    try:
        dl = subprocess.run(
            ["curl", "-sf", "-L", raw_url],
            capture_output=True,
            text=True,
            check=True,
        )
        return target_name, json.loads(dl.stdout)
    except Exception as e:
        print(f"❌ Failed to download raw content from Gist ({gist_id}): {e}")
        return target_name, None


def fetch_child_user_tweets(username, gist_id):
    """子Gistから当該ユーザーの全ツイートを取得"""
    if not gist_id:
        return []
    _, child_data = fetch_gist_json(gist_id)
    if not child_data:
        return []
    return get_user_tweets(child_data, username)


def sort_master_gallery(master_data, fetch_child=True, max_threads=2):
    """
    マスターGistデータをピン留めグループ/非ピン留めグループそれぞれ
    「ポスト時刻の新しい順」にソートし、最新サムネイルを指定して返す。
    """
    user_gists = master_data.get("user_gists", {})
    master_tweets = master_data.get("tweets", [])

    # マスターGist内の既存ツイートをユーザーごとにマッピング
    existing_user_tweets = {}
    for t in master_tweets:
        u = extract_username(t)
        if u and u != "Unknown":
            existing_user_tweets.setdefault(u, []).append(t)

    # 各ユーザーの最新ツイートとソートキーを特定
    latest_tweet_map = {}  # username -> Tweet
    sort_key_map = {}      # username -> int (timestamp ms)
    user_has_video_map = {}  # username -> bool

    if fetch_child:
        print(f"🔍 子Gistから最新ツイートとサムネイル画像を取得中 ({len(user_gists)} アカウント, 並列数: {max_threads})...")
        user_child_map = {}
        for u, entry in user_gists.items():
            gid = get_gist_id_from_entry(entry)
            if gid:
                user_child_map[u] = gid

        with ThreadPoolExecutor(max_workers=max_threads) as executor:
            future_to_user = {
                executor.submit(fetch_child_user_tweets, u, gid): u
                for u, gid in user_child_map.items()
            }
            completed_count = 0
            for future in as_completed(future_to_user):
                u = future_to_user[future]
                completed_count += 1
                try:
                    tweets = future.result()
                except Exception as e:
                    print(f"  ⚠️ Error fetching child for @{u}: {e}")
                    tweets = []

                # 子Gist取得失敗時は既存マスターツイートをフォールバックとして使用
                all_candidate_tweets = tweets if tweets else existing_user_tweets.get(u, [])
                best_tweet = select_latest_thumbnail_tweet(all_candidate_tweets)
                if best_tweet:
                    latest_tweet_map[u] = build_master_thumbnail_entry(u, all_candidate_tweets)
                    sort_key_map[u] = get_tweet_sort_key(best_tweet)
                else:
                    sort_key_map[u] = 0

                old_e = user_gists.get(u)
                old_has_video = old_e.get("has_video", False) if isinstance(old_e, dict) else False
                user_has_video_map[u] = check_user_has_video(all_candidate_tweets) or old_has_video

                if completed_count % 20 == 0 or completed_count == len(user_child_map):
                    print(f"  [{completed_count}/{len(user_child_map)}] 取得完了...")
    else:
        print(f"ℹ️ 子Gistフェッチをスキップし、マスターGist内の既存ツイートからソートキーを算出します。")
        for u in user_gists.keys():
            tweets = existing_user_tweets.get(u, [])
            best_tweet = select_latest_thumbnail_tweet(tweets)
            if best_tweet:
                latest_tweet_map[u] = best_tweet
                sort_key_map[u] = get_tweet_sort_key(best_tweet)
            else:
                sort_key_map[u] = 0
            old_e = user_gists.get(u)
            old_has_video = old_e.get("has_video", False) if isinstance(old_e, dict) else False
            user_has_video_map[u] = check_user_has_video(tweets) or old_has_video

    # ユーザーを「ピン留めグループ」と「非ピン留めグループ」に分類
    pinned_users = []
    unpinned_users = []

    for u, entry in user_gists.items():
        priority = 0
        if isinstance(entry, dict):
            priority = int(entry.get("priority_updated_at", 0) or 0)
        if priority > 0:
            pinned_users.append(u)
        else:
            unpinned_users.append(u)

    # 各グループ内を「ポストされた時刻の新しい順（降順）」でソート
    pinned_users.sort(key=lambda u: sort_key_map.get(u, 0), reverse=True)
    unpinned_users.sort(key=lambda u: sort_key_map.get(u, 0), reverse=True)

    sorted_all_users = pinned_users + unpinned_users

    # 新しい user_gists を構築
    # ピン留めアカウントはソート順を保持するため最新ポスト時刻を priority_updated_at に反映
    new_user_gists = {}
    for u in sorted_all_users:
        old_entry = user_gists[u]
        is_pinned = u in pinned_users
        has_video = user_has_video_map.get(u, False)
        if isinstance(old_entry, dict):
            entry_dict = dict(old_entry)
            if is_pinned:
                # ピン留め順序を最新ポスト順に整合（0より大きい値）
                entry_dict["priority_updated_at"] = max(1, sort_key_map.get(u, 1))
            else:
                entry_dict["priority_updated_at"] = 0
            if has_video:
                entry_dict["has_video"] = True
            new_user_gists[u] = entry_dict
        else:
            entry_dict = {
                "gist_id": str(old_entry),
                "priority_updated_at": max(1, sort_key_map.get(u, 1)) if is_pinned else 0,
            }
            if has_video:
                entry_dict["has_video"] = True
            new_user_gists[u] = entry_dict

    # 新しい tweets（各ユーザーの最新サムネイル用ツイート）を構築
    new_tweets = []
    for u in sorted_all_users:
        latest = latest_tweet_map.get(u) or select_latest_thumbnail_tweet(existing_user_tweets.get(u, []))
        if latest:
            master_entry = {
                "id_str": latest.get("id_str") or latest.get("id", ""),
                "username": u,
                "media_urls": latest.get("media_urls", [])[:1],
            }
            created_at = latest.get("created_at") or (
                "" if is_non_x_tweet(latest) else snowflake_to_jst_str(master_entry["id_str"])
            )
            if created_at:
                master_entry["created_at"] = created_at
            if latest.get("post_url"):
                master_entry["post_url"] = latest["post_url"]
            if latest.get("video_url"):
                master_entry["video_url"] = latest["video_url"]
            if latest.get("video_urls"):
                master_entry["video_urls"] = latest["video_urls"]
            if latest.get("is_pinned") is True:
                master_entry["is_pinned"] = True
            new_tweets.append(master_entry)

    master_data["user_gists"] = new_user_gists
    master_data["tweets"] = new_tweets

    return master_data, pinned_users, unpinned_users, sort_key_map


def format_ts(ts):
    if not ts:
        return "Unknown"
    return datetime.fromtimestamp(ts / 1000).strftime("%Y-%m-%d %H:%M:%S")


def main():
    parser = argparse.ArgumentParser(
        description="Sort Master Gallery items by latest post timestamp (pinned and unpinned groups)"
    )
    parser.add_argument("-g", "--master-gist-id", default=None, help="Master Gist ID")
    parser.add_argument("--dry-run", action="store_true", help="Print sorted preview without editing Gist")
    parser.add_argument("--no-fetch-child", action="store_true", help="Skip fetching child Gists, sort by existing master tweets")
    parser.add_argument("--threads", type=int, default=2, help="Threads for child Gist fetching (default: 2)")
    args = parser.parse_args()

    gist_id = args.master_gist_id or load_master_gist_id()
    if not gist_id:
        print("❌ Error: Master Gist ID is required. Pass via -g or set MASTER_GIST_ID in .env.")
        sys.exit(1)

    print("==================================================")
    print("🚀 Master Gallery Sorter Started")
    print(f"📋 Master Gist ID : {gist_id}")
    print(f"🔧 Dry-run Mode    : {'Yes' if args.dry_run else 'No'}")
    print(f"🌐 Fetch Child     : {'No' if args.no_fetch_child else 'Yes'}")
    print("==================================================")

    filename, master_data = fetch_gist_json(gist_id)
    if not master_data or "user_gists" not in master_data:
        print(f"❌ Error: Failed to fetch valid master data from Gist ({gist_id}).")
        sys.exit(1)

    original_json = json.dumps(master_data, ensure_ascii=False, indent=2)

    sorted_data, pinned, unpinned, sort_keys = sort_master_gallery(
        master_data,
        fetch_child=not args.no_fetch_child,
        max_threads=args.threads,
    )

    print("\n--- 📌 ピン留めグループ (ソート後) ---")
    for i, u in enumerate(pinned, 1):
        print(f"  {i}. @{u:<20} [最新ポスト: {format_ts(sort_keys.get(u, 0))}]")
    if not pinned:
        print("  (ピン留めアカウントなし)")

    print("\n--- 👥 通常グループ (ソート後) ---")
    for i, u in enumerate(unpinned[:20], 1):
        print(f"  {i}. @{u:<20} [最新ポスト: {format_ts(sort_keys.get(u, 0))}]")
    if len(unpinned) > 20:
        print(f"  ... 他 {len(unpinned) - 20} アカウント")

    if args.dry_run:
        print("\n✨ Dry-run completed. No changes written to Gist.")
        return

    sorted_json = json.dumps(sorted_data, ensure_ascii=False, indent=2)
    if sorted_json == original_json:
        print("\nℹ️ Master Gist is already sorted and up-to-date. Skipped Gist update.")
        return

    print(f"\n☁️ Master Gist ({gist_id}) を更新中 ({filename})...")
    fd, tmp_file = tempfile.mkstemp(suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(sorted_json)
        res = subprocess.run(
            ["gh", "gist", "edit", gist_id, "-f", filename, tmp_file],
            capture_output=True,
            text=True,
        )
        if res.returncode == 0:
            print("✅ Master Gist のソートおよび最新サムネイル更新が正常に完了しました！")
            platform = os.environ.get("PLATFORM", "x").strip().lower()
            local_asset_path = Path(get_master_asset_path_for_platform(platform))
            if local_asset_path.parent.exists():
                tmp_asset = local_asset_path.with_suffix(f".json.tmp.{os.getpid()}")
                with open(tmp_asset, "w", encoding="utf-8") as f:
                    f.write(sorted_json)
                os.replace(tmp_asset, local_asset_path)
        else:
            print(f"❌ Failed to update Master Gist: {res.stderr}")
            sys.exit(1)
    finally:
        if os.path.exists(tmp_file):
            os.unlink(tmp_file)


if __name__ == "__main__":
    main()
