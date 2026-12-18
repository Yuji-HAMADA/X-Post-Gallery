"""
指定ユーザのポストを取得し、既存Gistにアペンドする。
  - 既存IDが見つかったら取得を停止（--stop-on-existing）
  - マスターGistは master 形式:
      {user_screen_name, user_gists:{user:gist_id}, tweets:[代表1件ずつ]}
  - ユーザGist（子）は multi-user 形式:
      {users: {user: {tweets:[]}}}
"""
import json
import os
import random
import re
import sys
import argparse
import subprocess
import tempfile
import time
from datetime import datetime, timezone, timedelta
from urllib.parse import parse_qs, urlsplit

DATA_DIR = "data"
TWEETS_JS = os.path.join(DATA_DIR, "tweets.js")
IG_TWEETS_JS = os.path.join(DATA_DIR, "instagram_tweets.js")
TIKTOK_TWEETS_JS = os.path.join(DATA_DIR, "tiktok_tweets.js")
RESULT_FILE = os.path.join(DATA_DIR, ".last_fetch_result.json")
IG_RESULT_FILE = os.path.join(DATA_DIR, ".last_fetch_result_instagram.json")
TIKTOK_RESULT_FILE = os.path.join(DATA_DIR, ".last_fetch_result_tiktok.json")
GIST_MAX_TWEETS = 2000   # 複数ユーザー相乗り時の分割閾値 & 1回の最大取得件数上限
USER_MAX_TWEETS = 20000  # 1ユーザー単独Gistでの累計保持上限（コンパクトJSONで ~6〜7MB < GitHub 10MB制限）
CHILD_GIST_MAX_BYTES = int(9.5 * 1024 * 1024)  # GitHub Gist 10MB制限に対する安全上限 (9.5MB)
IG_URL_REFRESH_BUFFER_SECONDS = 24 * 3600        # Instagram画像署名URL (寿命~4日) の事前リフレッシュ閾値（残り24時間）
IG_VIDEO_URL_REFRESH_BUFFER_SECONDS = 6 * 3600   # Instagram動画署名URL (寿命~24時間) の事前リフレッシュ閾値（残り6時間）
TIKTOK_URL_REFRESH_BUFFER_SECONDS = 12 * 3600    # TikTokサムネイル/画像URL (寿命~48時間) の事前リフレッシュ閾値（残り12時間）
TIKTOK_VIDEO_URL_REFRESH_BUFFER_SECONDS = 3 * 3600  # TikTok動画URL (寿命~6時間) の事前リフレッシュ閾値（残り3時間）
USER_PATTERN = re.compile(r"^@([^:]+):")

def normalize_platform(platform="x"):
    """プラットフォーム識別子を x / instagram / tiktok に正規化する"""
    p = str(platform or "x").strip().lower()
    return p if p in ("x", "instagram", "tiktok") else "x"

def get_result_file_for_platform(platform="x"):
    platform = normalize_platform(platform)
    if platform == "instagram":
        return IG_RESULT_FILE
    if platform == "tiktok":
        return TIKTOK_RESULT_FILE
    return RESULT_FILE

def get_tweets_js_for_platform(platform="x"):
    platform = normalize_platform(platform)
    if platform == "instagram":
        return IG_TWEETS_JS
    if platform == "tiktok":
        return TIKTOK_TWEETS_JS
    return TWEETS_JS

def get_master_asset_path_for_platform(platform="x"):
    """プラットフォーム別のローカルマスターミラーパスを返す"""
    platform = normalize_platform(platform)
    if platform == "instagram":
        return "assets/data/data_instagram.json"
    if platform == "tiktok":
        return "assets/data/data_tiktok.json"
    return "assets/data/data.json"

def write_fetch_result(user, tweets_saved, status="ok", platform=None):
    """クローラーの取得結果（保存ツイート数など）をメタデータファイルに書き出す"""
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        resolved_platform = platform or os.environ.get("PLATFORM", "x").lower()
        result_path = get_result_file_for_platform(resolved_platform)
        with open(result_path, "w", encoding="utf-8") as f:
            json.dump({
                "user": user,
                "tweets_saved": tweets_saved,
                "status": status,
                "timestamp": int(time.time()),
            }, f, ensure_ascii=False, indent=2)
    except Exception as e:
        print(f"⚠️ Warning: Failed to write fetch result: {e}", file=sys.stderr)

def parse_args():
    parser = argparse.ArgumentParser()
    parser.add_argument("-g", "--gist-id", required=True, help="Append対象のGist ID")
    parser.add_argument("-u", "--user", default=None, help="Target user ID")
    parser.add_argument("-m", "--mode", default="post_only", help="(deprecated, ignored: always post_only)")
    parser.add_argument("-n", "--num", type=int, default=500, help=f"最大取得件数（通常上限{GIST_MAX_TWEETS}、0または--fetch-allで上限なし）")
    parser.add_argument("-s", "--stop-on-existing", action="store_true", help="既存IDに当たったら停止")
    parser.add_argument("--is-candidate", action="store_true", help="新規ユーザーの場合Candidateとして登録")
    parser.add_argument("--from-scratch", action="store_true", help="既存データを削除して最初から取得し直す")
    parser.add_argument("--fetch-all", action="store_true", help="初回ポストまで全件取得（件数上限なし・既存Gistデータは削除せず保持）")
    parser.add_argument("--classify-and-prune", action="store_true", help="取得ポストを real/anime/other 分類し other 判定を自動削除（Candidate は除外）")
    parser.add_argument("--force-empty", action="store_true", help="Gistが0件でも強制続行")
    parser.add_argument("-p", "--promote-gist-id", default=None,
                        help="移動先Gist IDを手動指定")
    parser.add_argument("--platform", choices=["x", "instagram", "tiktok"], default=os.environ.get("PLATFORM", "x").lower(),
                        help="取得元プラットフォーム (x / instagram / tiktok, default: x)")
    parser.add_argument("--skip-extract", action="store_true",
                        help="抽出スクリプトの実行をスキップし、既存の tweets.js から直接 Gist へ追記する（タイムライン一括投入用）")
    parser.add_argument("--max-no-new-scrolls", type=int, default=None, help="新規未検出連続スクロール上限（未指定時はextract_media.py既定値）")
    parser.add_argument("--max-runtime", type=int, default=None, help="最大実行秒数（未指定時はextract_media.py既定値）")
    parser.add_argument("--skip-queue-check", action="store_true",
                        help="キューGistの削除検知チェックをスキップ（タイムライン収集経由などキュー外呼び出し用）")
    parser.add_argument("--mark-unavailable", action="store_true",
                        help="対象ユーザーをマスターGist上で is_unavailable=true にマークする（クロール実行なし）")
    parser.add_argument("--pending-master-file", default=None,
                        help="Master Gist への更新差分を即時 PATCH せず指定JSONファイルへ保留記録する（バッチ一括反映用）")
    parser.add_argument("--flush-pending-master", default=None,
                        help="指定ファイルに保留されている Master Gist 更新差分を1回の PATCH で一括反映して終了する")
    parser.add_argument("--master-cache-file", default=os.environ.get("CRAWLER_MASTER_CACHE_FILE") or None,
                        help="バッチ内で Master Gist 読み取り結果を共有する一時キャッシュJSONファイル")
    parser.add_argument("--cdp-url", default=os.environ.get("CRAWLER_CDP_URL") or None,
                        help="共有 Chromium CDP の URL（X スクレイピング時にブラウザを再利用）")
    args = parser.parse_args()
    if args.fetch_all or args.num <= 0:
        # 全件取得モード: 件数上限なし・既知IDをスキップして遡る・既存Gistデータは削除しない
        args.fetch_all = True
        args.num = 0
        args.stop_on_existing = False
        args.from_scratch = False
    elif args.num > GIST_MAX_TWEETS:
        print(f"⚠️  --num {args.num} exceeds limit. Capping at {GIST_MAX_TWEETS}.")
        args.num = GIST_MAX_TWEETS
    return args

def extract_username(tweet):
    if tweet.get("username"):
        return tweet["username"]
    m = USER_PATTERN.match(tweet.get("full_text", ""))
    if m:
        return m.group(1).strip()
    post_url = tweet.get("post_url", "")
    m2 = re.search(r"x\.com/([^/]+)/status/", post_url)
    if m2:
        return m2.group(1)
    return "Unknown"

def group_tweets_by_user(tweets):
    groups = {}
    for tweet in tweets:
        user = extract_username(tweet)
        groups.setdefault(user, []).append(tweet)
    return groups

def snowflake_to_jst_str(snowflake_id):
    """Snowflake ID から JST 日時文字列 (YYYY-MM-DD HH:mm:ss JST) を生成"""
    if not snowflake_id:
        return ""
    try:
        val = int(str(snowflake_id))
        if val > 100000000000:
            ms = (val >> 22) + 1288834974650
            jst = timezone(timedelta(hours=9))
            dt = datetime.fromtimestamp(ms / 1000, tz=jst)
            return dt.strftime("%Y-%m-%d %H:%M:%S JST")
    except Exception:
        pass
    return ""

def is_instagram_tweet(tweet):
    """ツイート/投稿オブジェクトが Instagram 由来かどうかを判定する"""
    if not isinstance(tweet, dict):
        return False
    post_url = str(tweet.get("post_url") or "")
    if "instagram.com/" in post_url:
        return True
    for u in tweet.get("media_urls") or []:
        if "cdninstagram.com" in str(u):
            return True
    return False

def extract_instagram_url_expiry(url):
    """Instagram 署名付き CDN URL の oe= (16進Unix秒) 有効期限を返す"""
    if not url or "cdninstagram.com" not in str(url):
        return None
    try:
        qs = parse_qs(urlsplit(str(url)).query)
        oe_hex = qs.get("oe", [None])[0]
        if oe_hex:
            return int(oe_hex, 16)
    except Exception:
        return None
    return None

def needs_instagram_url_refresh(
    tweets,
    buffer_seconds=IG_URL_REFRESH_BUFFER_SECONDS,
    video_buffer_seconds=IG_VIDEO_URL_REFRESH_BUFFER_SECONDS,
    check_limit=None,
    now=None,
):
    """
    既存投稿（check_limit 指定時は先頭 check_limit 件）内に有効期限切れ間近の Instagram CDN URL があるか判定する。
    ※画像URL（寿命~4日）と動画URL（寿命~24時間）で別々の閾値を適用し、直近取得済み動画による毎回フル再取得を防止する。
    """
    if not tweets:
        return False
    cur = time.time() if now is None else float(now)
    target_tweets = tweets[:check_limit] if check_limit and check_limit > 0 else tweets
    for t in target_tweets:
        if not isinstance(t, dict):
            continue
        for u in (t.get("media_urls") or []):
            exp = extract_instagram_url_expiry(u)
            if exp is not None and (exp - cur) <= buffer_seconds:
                return True
        v_urls = list(t.get("video_urls") or [])
        if t.get("video_url"):
            v_urls.append(t["video_url"])
        for u in v_urls:
            exp = extract_instagram_url_expiry(u)
            if exp is not None and (exp - cur) <= video_buffer_seconds:
                return True
    return False

def is_tiktok_tweet(tweet):
    """ツイート/投稿オブジェクトが TikTok 由来かどうかを判定する"""
    if not isinstance(tweet, dict):
        return False
    post_url = str(tweet.get("post_url") or "")
    if "tiktok.com/" in post_url:
        return True
    for u in list(tweet.get("media_urls") or []) + list(tweet.get("video_urls") or []):
        s = str(u)
        if "tiktokcdn.com" in s or "tiktok.com/" in s:
            return True
    return False

def is_non_x_tweet(tweet):
    return is_instagram_tweet(tweet) or is_tiktok_tweet(tweet)

def extract_tiktok_url_expiry(url):
    """TikTok 署名付き CDN URL の x-expires= / expire= (10進Unix秒) 有効期限を返す"""
    if not url:
        return None
    s = str(url)
    if "tiktokcdn.com" not in s and "tiktok.com" not in s:
        return None
    try:
        qs = parse_qs(urlsplit(s).query)
        raw = qs.get("x-expires", [None])[0] or qs.get("expire", [None])[0]
        if raw and str(raw).isdigit():
            return int(raw)
    except Exception:
        return None
    return None

def needs_tiktok_url_refresh(
    tweets,
    buffer_seconds=TIKTOK_URL_REFRESH_BUFFER_SECONDS,
    video_buffer_seconds=TIKTOK_VIDEO_URL_REFRESH_BUFFER_SECONDS,
    check_limit=None,
    now=None,
):
    """既存投稿（check_limit 指定時は先頭 check_limit 件）内に有効期限切れ間近の TikTok CDN URL があるか判定する"""
    if not tweets:
        return False
    cur = time.time() if now is None else float(now)
    target_tweets = tweets[:check_limit] if check_limit and check_limit > 0 else tweets
    for t in target_tweets:
        if not isinstance(t, dict):
            continue
        for u in (t.get("media_urls") or []):
            exp = extract_tiktok_url_expiry(u)
            if exp is not None and (exp - cur) <= buffer_seconds:
                return True
        v_urls = list(t.get("video_urls") or [])
        if t.get("video_url"):
            v_urls.append(t["video_url"])
        for u in v_urls:
            exp = extract_tiktok_url_expiry(u)
            if exp is not None and (exp - cur) <= video_buffer_seconds:
                return True
    return False

def get_tweet_sort_key(tweet):
    """ツイートの投稿時刻ソートキー（ミリ秒タイムスタンプ）を返す"""
    if not tweet or not isinstance(tweet, dict):
        return 0
    id_str = str(tweet.get("id_str") or tweet.get("id") or "")
    # Instagram / TikTok の 19桁ID、およびピン留めサムネイル代表エントリ（created_at が最新投稿時刻）は
    # created_at を優先する
    prefer_created_at = is_non_x_tweet(tweet) or bool(tweet.get("is_pinned", False))
    if not prefer_created_at and id_str.isdigit():
        val = int(id_str)
        if val > 100000000000:
            return (val >> 22) + 1288834974650
    created_at = tweet.get("created_at", "")
    if created_at:
        m = re.match(r"^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\s+JST$", created_at)
        if m:
            try:
                dt = datetime.strptime(created_at.replace(" JST", " +0900"), "%Y-%m-%d %H:%M:%S %z")
                return int(dt.timestamp() * 1000)
            except Exception:
                pass
        try:
            dt = datetime.strptime(created_at, "%a %b %d %H:%M:%S %z %Y")
            return int(dt.timestamp() * 1000)
        except Exception:
            pass
        try:
            iso_str = created_at.replace("Z", "+00:00")
            dt = datetime.fromisoformat(iso_str)
            return int(dt.timestamp() * 1000)
        except Exception:
            pass
    if not is_non_x_tweet(tweet) and id_str.isdigit():
        val = int(id_str)
        if val > 100000000000:
            return (val >> 22) + 1288834974650
    return 0

def has_media(tweet):
    if not isinstance(tweet, dict):
        return False
    if tweet.get("media_urls") and len(tweet["media_urls"]) > 0:
        return True
    if tweet.get("image_url") or tweet.get("media_url") or tweet.get("video_url") or tweet.get("video_urls"):
        return True
    return False

def check_user_has_video(tweets):
    """ユーザーのツイート群に動画が含まれているか判定"""
    if not tweets:
        return False
    for t in tweets:
        if not isinstance(t, dict):
            continue
        if t.get("video_url") or t.get("video_urls"):
            return True
        media = (t.get("tweet", {}).get("extended_entities", {}).get("media") or
                 t.get("tweet", {}).get("entities", {}).get("media"))
        if isinstance(media, list):
            for m in media:
                if isinstance(m, dict) and m.get("type") in ("video", "animated_gif"):
                    return True
    return False

def select_latest_thumbnail_tweet(tweets):
    """ユーザーのツイート群から最新メディアツイートを選出する"""
    if not tweets:
        return {}
    media_tweets = [t for t in tweets if has_media(t)]
    candidate_list = media_tweets if media_tweets else tweets
    return max(candidate_list, key=get_tweet_sort_key)

def select_pinned_or_latest_thumbnail_tweet(tweets):
    """アカウントのピン留めメディア投稿があればその最新、なければ全投稿の最新メディア投稿を選出する"""
    if not tweets:
        return {}
    pinned_media = [t for t in tweets if t.get("is_pinned") is True and has_media(t)]
    if pinned_media:
        return max(pinned_media, key=get_tweet_sort_key)
    return select_latest_thumbnail_tweet(tweets)

def build_master_thumbnail_entry(user, tweets):
    """
    マスターGist用の代表サムネイルエントリを構築する。
    サムネイル画像・動画にはピン留めメディア投稿を優先しつつ、
    ギャラリー並び順用の created_at には最新投稿の日時を維持する。
    """
    if not tweets:
        return {}
    latest = select_latest_thumbnail_tweet(tweets)
    thumb = select_pinned_or_latest_thumbnail_tweet(tweets)
    if not thumb:
        return {}
    master_entry = {
        "id_str": thumb.get("id_str") or thumb.get("id", ""),
        "username": user,
        "media_urls": thumb.get("media_urls", [])[:1],
    }
    latest_id = latest.get("id_str") or latest.get("id", "")
    created_at = latest.get("created_at") or (
        "" if is_non_x_tweet(latest) else snowflake_to_jst_str(latest_id)
    )
    if created_at:
        master_entry["created_at"] = created_at
    if thumb.get("post_url"):
        master_entry["post_url"] = thumb["post_url"]
    if thumb.get("video_url"):
        master_entry["video_url"] = thumb["video_url"]
    if thumb.get("video_urls"):
        master_entry["video_urls"] = thumb["video_urls"]
    if thumb.get("is_pinned") is True:
        master_entry["is_pinned"] = True
    return master_entry

def sync_pinned_flags(tweets, observed_pinned_ids):
    """
    クロール時に観測した固定投稿ID一覧に合わせて既存ツイート群の is_pinned フラグを同期する。
    observed_pinned_ids が None の場合は変更しない。
    """
    if observed_pinned_ids is None:
        return tweets, False
    pinned_set = {str(pid) for pid in observed_pinned_ids if pid}
    updated = []
    changed = False
    for t in tweets:
        if not isinstance(t, dict):
            updated.append(t)
            continue
        tid = str(t.get("id_str") or t.get("id") or "")
        should_pin = tid in pinned_set
        was_pinned = bool(t.get("is_pinned", False))
        if should_pin != was_pinned:
            nt = dict(t)
            if should_pin:
                nt["is_pinned"] = True
            else:
                nt.pop("is_pinned", None)
            updated.append(nt)
            changed = True
        else:
            updated.append(t)
    return updated, changed

def count_user_media_items(tweets):
    """ユーザーの全ポストに含まれる総メディア数（静止画＋動画）を算出する"""
    total = 0
    for t in tweets or []:
        if not isinstance(t, dict):
            continue
        m_len = len(t.get("media_urls") or [])
        v_len = len(t.get("video_urls") or [])
        if v_len == 0 and t.get("video_url"):
            v_len = 1
        total += max(m_len, v_len)
    return total


def read_observed_x_media_count(platform, target_user):
    """抽出スクリプトが書き出した .last_fetch_result*.json から X 側総メディア投稿数 (media_tweets) を読み込む"""
    if not target_user or normalize_platform(platform) != "x":
        return None
    result_file = get_result_file_for_platform(platform)
    if not os.path.exists(result_file):
        return None
    try:
        with open(result_file, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return None
        if str(data.get("user") or "").lower() != target_user.lower():
            return None
        if data.get("status") not in ("ok", "empty"):
            return None
        raw = data.get("x_media_count")
        if raw is None:
            return None
        val = int(raw)
        return val if val >= 0 else None
    except Exception:
        return None


def read_observed_pinned_ids(platform, target_user):
    """抽出スクリプトが書き出した .last_fetch_result*.json から現在の固定投稿ID一覧を読み込む"""
    if not target_user:
        return None
    result_file = get_result_file_for_platform(platform)
    if not os.path.exists(result_file):
        return None
    try:
        with open(result_file, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return None
        if str(data.get("user") or "").lower() != target_user.lower():
            return None
        if data.get("status") not in ("ok", "empty"):
            return None
        if "pinned_ids" not in data or not isinstance(data["pinned_ids"], list):
            return None
        return {str(pid) for pid in data["pinned_ids"] if pid}
    except Exception:
        return None

# ---------------------------------------------------------------------------
# Gist フォーマット判定
# ---------------------------------------------------------------------------

def is_master_gist_format(data):
    return isinstance(data, dict) and "user_gists" in data

def is_multi_user_format(data):
    return isinstance(data, dict) and "users" in data

def get_gist_id_from_entry(entry):
    """user_gists の値から gist_id を取得（新形式dict・旧形式string 両対応）"""
    if isinstance(entry, dict):
        return entry.get("gist_id")
    return entry  # legacy string format

def has_user_gists_id_changed(initial_gists_map, new_user_gists):
    """
    MASTER_GIST 内の user_gists の所属 Gist ID に変更があるかを判定する。
    新規ユーザー追加または Gist ID の変更がある場合は True、変更がなければ False。
    """
    if len(initial_gists_map) != len(new_user_gists):
        return True
    for u, new_entry in new_user_gists.items():
        if u not in initial_gists_map:
            return True
        old_id = initial_gists_map[u]
        new_id = get_gist_id_from_entry(new_entry)
        if old_id != new_id:
            return True
    return False

def has_last_media_updated_changed(initial_updated_map, new_user_gists):
    """
    MASTER_GIST 内の user_gists の last_media_updated_at に変更があるかを判定する。
    """
    for u, new_entry in new_user_gists.items():
        new_ts = int(new_entry.get("last_media_updated_at", 0) or 0) if isinstance(new_entry, dict) else 0
        old_ts = int(initial_updated_map.get(u, 0) or 0)
        if new_ts != old_ts:
            return True
    return False

def has_unavailable_changed(initial_unavailable_map, new_user_gists):
    """
    MASTER_GIST 内の user_gists の is_unavailable フラグに変更があるかを判定する。
    """
    all_keys = set(initial_unavailable_map.keys()) | set(new_user_gists.keys())
    for u in all_keys:
        new_entry = new_user_gists.get(u)
        new_val = bool(new_entry.get("is_unavailable", False)) if isinstance(new_entry, dict) else False
        old_val = bool(initial_unavailable_map.get(u, False))
        if new_val != old_val:
            return True
    return False

def mark_user_unavailable(master_gist_id, username, platform="x"):
    """
    マスターGist内の対象ユーザーに is_unavailable=True を設定する（削除・凍結・非公開・ブロック等）。
    既存ユーザーが存在しない場合は何もしない。
    """
    if not master_gist_id or not username:
        return False
    gist_filename, master_data = fetch_gist_data(master_gist_id)
    if not is_master_gist_format(master_data):
        print(f"❌ Error: {master_gist_id} is not a Master Gist.")
        return False
    user_gists = master_data.get("user_gists", {})
    canonical_user, existing_entry = find_user_gist_entry(user_gists, username)
    if existing_entry is None:
        print(f"ℹ️ @{username} not found in Master Gist. Skipping is_unavailable mark.")
        return False

    if isinstance(existing_entry, dict) and existing_entry.get("is_unavailable") is True:
        print(f"ℹ️ @{canonical_user} is already marked is_unavailable in Master Gist.")
        return True

    initial_user_gists = {u: get_gist_id_from_entry(e) for u, e in user_gists.items()}
    if isinstance(existing_entry, dict):
        updated_entry = dict(existing_entry)
        updated_entry["is_unavailable"] = True
    else:
        updated_entry = {
            "gist_id": str(existing_entry),
            "priority_updated_at": 0,
            "is_unavailable": True,
        }
    user_gists[canonical_user] = updated_entry
    master_data["user_gists"] = user_gists

    ok, err_msg = validate_master_gist_update(initial_user_gists, master_data, platform=platform)
    if not ok:
        print(f"🚨 ABORTED Master Gist unavailable update: {err_msg}", file=sys.stderr)
        return False

    output_file = get_master_asset_path_for_platform(platform)
    write_master_gist_safely(
        master_gist_id,
        gist_filename,
        master_data,
        output_file,
        touched_users=[canonical_user],
        platform=platform,
    )
    print(f"🚫 Marked @{canonical_user} as is_unavailable=True in Master Gist.")
    return True

def get_latest_tweet_timestamp_ms(tweets):
    """ツイート一覧のうち最新の投稿時刻 (epoch ms) を返す（取得不能時は 0）"""
    latest = 0
    for t in (tweets or []):
        ts = int(get_tweet_sort_key(t) or 0)
        if ts > latest:
            latest = ts
    return latest


def detect_master_child_drift(master_data, username, child_tweets):
    """
    Master Gist の代表ポストと子 Gist の実データ (child_tweets) にズレ
    （過去 409 等で子 Gist には新しい投稿があるのに Master Gist だけ古いまま）があるかを判定する。
    """
    if not isinstance(master_data, dict) or not username or not child_tweets:
        return False

    canon, _ = find_user_gist_entry(master_data.get("user_gists", {}), username)
    if not canon:
        return False

    desired_master = build_master_thumbnail_entry(canon, child_tweets)
    if not desired_master:
        return False

    current_master = next(
        (t for t in (master_data.get("tweets") or []) if extract_username(t).lower() == canon.lower()),
        None,
    )
    if current_master is None:
        return True

    latest_child_ts = get_latest_tweet_timestamp_ms(child_tweets)
    current_master_ts = int(get_tweet_sort_key(current_master) or 0)
    return latest_child_ts > current_master_ts


def has_master_tweets_changed(initial_tweets, new_tweets, target_user):
    """
    MASTER_GIST 内の対象ユーザーの最新サムネイル（id_str または created_at）に変更があるかを判定する。
    """
    target_lower = target_user.lower() if target_user else ""
    old_tweet = next((t for t in initial_tweets if extract_username(t).lower() == target_lower), None)
    new_tweet = next((t for t in new_tweets if extract_username(t).lower() == target_lower), None)

    if old_tweet is None and new_tweet is not None:
        return True
    if old_tweet is not None and new_tweet is None:
        return True
    if old_tweet and new_tweet:
        if str(old_tweet.get("id_str", "")) != str(new_tweet.get("id_str", "")):
            return True
        if old_tweet.get("created_at") != new_tweet.get("created_at"):
            return True
        if old_tweet.get("media_urls") != new_tweet.get("media_urls"):
            return True
        if old_tweet.get("video_url") != new_tweet.get("video_url"):
            return True
        if bool(old_tweet.get("is_pinned", False)) != bool(new_tweet.get("is_pinned", False)):
            return True
    return False

def find_user_gist_entry(user_gists, user):
    """user_gists から大文字・小文字を区別せずエントリを検索し (canonical_user, entry) を返す"""
    if not user or not isinstance(user_gists, dict):
        return user, None
    if user in user_gists:
        return user, user_gists[user]
    user_lower = user.lower()
    for k, v in user_gists.items():
        if k.lower() == user_lower:
            return k, v
    return user, None

def should_skip_redundant_fetch_all(user_entry, fetch_all, classify_and_prune, from_scratch):
    """
    すでに全件取得済み (full_fetched / full_classified) のアカウントに対し、
    --classify-and-prune なし・--from-scratch なしで --fetch-all が指定された場合、
    再クロールしても分類・prune されず無意味なためスキップ対象と判定する。
    """
    if not fetch_all or classify_and_prune or from_scratch:
        return False
    if not isinstance(user_entry, dict):
        return False
    return bool(user_entry.get("full_fetched") or user_entry.get("full_classified"))

def should_stop_on_existing_for_full_fetched(
    user_entry,
    *,
    fetch_all,
    classify_and_prune,
    from_scratch,
    refresh_urls=False,
    has_existing_tweets=False,
):
    """
    すでに全件取得済み (full_fetched / full_classified) かつ既存ポストがあるアカウントに対し、
    --fetch-all --classify-and-prune（非 --from-scratch / 非 URL リフレッシュ）を実行する場合、
    既存ポストより古い履歴は取得済みのためスクレイピング時のみ --stop-on-existing を有効化する。
    """
    if not fetch_all or not classify_and_prune or from_scratch or refresh_urls:
        return False
    if not has_existing_tweets:
        return False
    if not isinstance(user_entry, dict):
        return False
    return bool(user_entry.get("full_fetched") or user_entry.get("full_classified"))

def get_user_tweets(data, user):
    """データからユーザのツイートを取得"""
    if is_master_gist_format(data):
        if not user:
            return data.get("tweets", [])
        return [t for t in data.get("tweets", []) if _tweet_belongs_to_user(t, user)]
    if is_multi_user_format(data):
        users_map = data.get("users", {})
        if user in users_map:
            return users_map[user].get("tweets", [])
        if user:
            user_lower = user.lower()
            for k, v in users_map.items():
                if k.lower() == user_lower:
                    return v.get("tweets", [])
        return []
    # fallback
    if isinstance(data, dict) and "tweets" in data:
        return data["tweets"]
    return data if isinstance(data, list) else []

def _tweet_belongs_to_user(tweet, user):
    user_lower = user.lower() if user else ""
    if (tweet.get("username") or "").lower() == user_lower:
        return True
    if f"x.com/{user_lower}/status/" in (tweet.get("post_url") or "").lower():
        return True
    if (tweet.get("full_text") or "").lower().startswith(f"@{user_lower}:"):
        return True
    return False

# ---------------------------------------------------------------------------
# Gist 取得（同一プロセス内の updated_at 一致時は raw_url 再ダウンロードを省略）
# ---------------------------------------------------------------------------

# GitHub API 認証エラー (HTTP 401 / Bad credentials) 検知時の専用終了コード
# (41=SNSセッション切れ, 42=レート制限, 43=DOM/一時異常, 44=アカウント不在と区別)
GITHUB_AUTH_EXIT_CODE = 45

_GITHUB_AUTH_ERROR_MARKERS = (
    "http 401",
    "401 unauthorized",
    "bad credentials",
    "token in gh_token is invalid",
    "gh auth login",
)


def is_github_auth_error(err_text):
    """gh CLI / GitHub API のエラー文字列が認証エラー (HTTP 401 / Bad credentials) かを判定する。"""
    low = (err_text or "").lower()
    return any(marker in low for marker in _GITHUB_AUTH_ERROR_MARKERS)


_GIST_RAW_CACHE = {}  # { gist_id: {"updated_at": str, "filename": str, "raw": str} }


def fetch_gist_data(gist_id, max_retries=3, retry_delays=(2, 5)):
    gist_meta = None
    last_err = None
    last_stderr = ""
    attempts = max(1, int(max_retries))
    for attempt in range(attempts):
        try:
            result = subprocess.run(
                ["gh", "api", f"gists/{gist_id}"],
                capture_output=True, text=True, check=True,
            )
            gist_meta = json.loads(result.stdout)
            break
        except Exception as e:
            last_err = e
            last_stderr = (getattr(e, "stderr", None) or "").strip()
            # 401 (Bad credentials) は認証不備の恒久エラーのためリトライせず専用コード 45 で即終了
            if is_github_auth_error(last_stderr):
                print(
                    f"🚨 GitHub API authentication failed (HTTP 401 / Bad credentials) while fetching Gist {gist_id}: "
                    f"{last_stderr}\n"
                    f"   Check GH_TOKEN / GITHUB_TOKEN in .env or shell environment (`gh auth status`).",
                    file=sys.stderr,
                )
                sys.exit(GITHUB_AUTH_EXIT_CODE)
            # 404 は恒久エラーのため即終了
            if "HTTP 404" in last_stderr or "404 Not Found" in last_stderr:
                break
            if attempt + 1 < attempts:
                delay = retry_delays[min(attempt, len(retry_delays) - 1)] if retry_delays else 0
                detail = f" ({last_stderr})" if last_stderr else ""
                print(
                    f"⚠️ Transient error fetching Gist metadata (attempt {attempt + 1}/{attempts}): "
                    f"{e}{detail}. Retrying in {delay}s...",
                    file=sys.stderr,
                )
                if delay > 0:
                    time.sleep(delay)
    if gist_meta is None:
        detail = f" | stderr: {last_stderr}" if last_stderr else ""
        print(f"❌ Failed to fetch Gist metadata: {last_err}{detail}")
        sys.exit(1)

    meta_updated_at = gist_meta.get("updated_at") or ""
    candidate_files = ["data.json", "gallary_data.json"]
    files = gist_meta.get("files", {})
    for filename in candidate_files:
        if filename not in files:
            continue
        file_info = files[filename] or {}
        # truncated でない場合は gh api 応答内の content を直接使用し curl 往復を省略
        if not file_info.get("truncated") and isinstance(file_info.get("content"), str):
            try:
                return filename, json.loads(file_info["content"])
            except Exception:
                pass
        # 同一リビジョン (updated_at 一致) なら大容量 raw_url の再ダウンロードを省略
        cached = _GIST_RAW_CACHE.get(gist_id)
        if (
            meta_updated_at
            and cached
            and cached.get("updated_at") == meta_updated_at
            and cached.get("filename") == filename
        ):
            try:
                return filename, json.loads(cached["raw"])
            except Exception:
                _GIST_RAW_CACHE.pop(gist_id, None)
        raw_url = file_info.get("raw_url")
        if not raw_url:
            continue
        for attempt in range(attempts):
            try:
                dl = subprocess.run(
                    ["curl", "-sf", "-L", raw_url],
                    capture_output=True, text=True,
                )
                if dl.returncode == 0:
                    parsed = json.loads(dl.stdout)
                    if meta_updated_at:
                        _GIST_RAW_CACHE[gist_id] = {
                            "updated_at": meta_updated_at,
                            "filename": filename,
                            "raw": dl.stdout,
                        }
                    return filename, parsed
                dl_err = (dl.stderr or "").strip()
            except Exception as e:
                dl_err = str(e)
            if attempt + 1 < attempts:
                delay = retry_delays[min(attempt, len(retry_delays) - 1)] if retry_delays else 0
                print(
                    f"⚠️ Transient error downloading raw Gist file {filename} "
                    f"(attempt {attempt + 1}/{attempts}): {dl_err or 'non-zero exit'}. Retrying in {delay}s...",
                    file=sys.stderr,
                )
                if delay > 0:
                    time.sleep(delay)
    print("❌ No valid data found in Gist.")
    sys.exit(1)

def fetch_queue_data(queue_gist_id):
    """fetch_queue.json を安全に取得してパースした dict を返す"""
    try:
        res = subprocess.run(
            ["gh", "gist", "view", queue_gist_id, "-f", "fetch_queue.json"],
            capture_output=True, text=True,
        )
        if res.returncode == 0 and res.stdout.strip():
            return json.loads(res.stdout)
    except Exception as e:
        print(f"⚠️ Warning: Could not verify queue gist {queue_gist_id}: {e}", file=sys.stderr)
    return None

def fetch_all_queue_users():
    """Slot 0 および Slot 1 (sibling_gist_id / FETCH_QUEUE_SLOT1_GIST_ID) の全キュー登録ユーザー名（小文字 set）を取得する"""
    slot0_id = os.environ.get("FETCH_QUEUE_GIST_ID")
    if not slot0_id:
        return None

    slot0_data = fetch_queue_data(slot0_id)
    if slot0_data is None:
        return None

    queue_users = {
        u.get("user", "").lower()
        for u in slot0_data.get("users", [])
        if u.get("user")
    }

    slot1_id = (
        os.environ.get("FETCH_QUEUE_SLOT1_GIST_ID")
        or slot0_data.get("sibling_gist_id")
    )
    if slot1_id and slot1_id != slot0_id:
        slot1_data = fetch_queue_data(slot1_id)
        if slot1_data:
            queue_users.update(
                u.get("user", "").lower()
                for u in slot1_data.get("users", [])
                if u.get("user")
            )

    return queue_users

def select_promote_gist_from_master(full_data):
    """user_gists に登録されているGistのうち最後に追加されたIDを返す"""
    user_gists = full_data.get("user_gists", {})
    if not user_gists:
        return None
    seen = set()
    unique_gists = []
    for entry in user_gists.values():
        gist_id = get_gist_id_from_entry(entry)
        if gist_id and gist_id not in seen:
            unique_gists.append(gist_id)
            seen.add(gist_id)
    return unique_gists[-1] if unique_gists else None

def get_existing_ids_ordered(tweets):
    ids = []
    seen = set()
    for item in tweets:
        tid = item.get("id_str") or item.get("tweet", {}).get("id_str")
        if tid and tid not in seen:
            ids.append(tid)
            seen.add(tid)
    return ids

def write_skip_ids_file(ordered_ids):
    fd, path = tempfile.mkstemp(suffix=".txt", prefix="skip_ids_")
    with os.fdopen(fd, 'w') as f:
        for tid in ordered_ids:
            f.write(tid + "\n")
    return path

def run_extraction(args, skip_ids_file):
    platform = getattr(args, "platform", "x") or "x"
    if platform == "instagram":
        extractor_script = "scripts/extract_instagram_media.py"
    elif platform == "tiktok":
        extractor_script = "scripts/extract_tiktok_media.py"
    else:
        extractor_script = "scripts/extract_media.py"
    cmd = [
        sys.executable, extractor_script,
        "--mode", "post_only",
        "-n", str(args.num),
        "--skip-ids-file", skip_ids_file,
    ]
    if platform in ("instagram", "tiktok"):
        cmd.extend([
            "--output", get_tweets_js_for_platform(platform),
            "--result-file", get_result_file_for_platform(platform),
        ])
    if args.user:
        cmd.extend(["-u", args.user])
    if args.stop_on_existing:
        cmd.append("--stop-on-existing")
    if getattr(args, "max_no_new_scrolls", None) is not None:
        cmd.extend(["--max-no-new-scrolls", str(args.max_no_new_scrolls)])
    if getattr(args, "max_runtime", None) is not None:
        cmd.extend(["--max-runtime", str(args.max_runtime)])
    cdp_url = (getattr(args, "cdp_url", None) or "").strip()
    if cdp_url and platform == "x":
        cmd.extend(["--cdp-url", cdp_url])
    print(f"🚀 Running Extraction: {' '.join(cmd)}")
    res = subprocess.run(cmd)
    if res.returncode != 0:
        print(f"❌ Extraction script failed with exit code {res.returncode}")
        sys.exit(res.returncode)

def convert_raw_tweets_to_gist_format(raw_tweets):
    """アーカイブ形式 (tweets.js) の raw_tweets リストを Gist 保存用フォーマットに変換する"""
    converted = []
    for item in raw_tweets:
        tweet = item.get('tweet', item)
        media_list = (
            tweet.get('extended_entities', {}).get('media', [])
            or tweet.get('entities', {}).get('media', [])
        )
        if not media_list:
            continue
        media_urls = [m.get('media_url_https', '') for m in media_list if m.get('media_url_https')]
        post_url = tweet.get('post_url', '') or ''
        video_urls = []
        for m in media_list:
            eu = m.get('expanded_url', '')
            if not post_url:
                if '/status/' in eu:
                    post_url = re.sub(r'/(photo|video)/\d+$', '', eu)
                elif 'instagram.com/' in eu or 'tiktok.com/' in eu:
                    post_url = eu
            if m.get('type') == 'video':
                variants = m.get('video_info', {}).get('variants', [])
                mp4_variants = [v for v in variants if v.get('content_type') == 'video/mp4' or v.get('type') == 'video/mp4']
                if mp4_variants:
                    best = max(mp4_variants, key=lambda x: int(x.get('bitrate', 0) if x.get('bitrate') is not None else 0))
                    v_url = best.get('url') or best.get('src')
                    if v_url and v_url not in video_urls:
                        video_urls.append(v_url)
        if not media_urls and not video_urls:
            continue
        tweet_obj = {
            'full_text': tweet.get('full_text', ''),
            'created_at': tweet.get('created_at', ''),
            'media_urls': media_urls,
            'id_str': tweet.get('id_str', ''),
            'post_url': post_url,
        }
        if video_urls:
            tweet_obj['video_url'] = video_urls[0]
            tweet_obj['video_urls'] = video_urls
        if tweet.get('is_pinned') is True or item.get('is_pinned') is True:
            tweet_obj['is_pinned'] = True
        converted.append(tweet_obj)
    return converted

def parse_tweets_js(platform="x"):
    tweets_path = get_tweets_js_for_platform(platform)
    if not os.path.exists(tweets_path):
        return []
    with open(tweets_path, 'r', encoding='utf-8') as f:
        content = f.read()
    json_str = re.sub(r'^window\.YTD\.tweets\.part0\s*=\s*', '', content)
    raw_tweets = json.loads(json_str)
    return convert_raw_tweets_to_gist_format(raw_tweets)

def append_tweets(existing_tweets, new_tweets, refresh_urls=False):
    if not new_tweets:
        return existing_tweets
    new_by_id = {t.get("id_str"): t for t in new_tweets if t.get("id_str")}
    existing_ids = {t.get("id_str") for t in existing_tweets if t.get("id_str")}
    unique_new = [t for t in new_tweets if t.get("id_str") not in existing_ids]

    updated_existing = existing_tweets
    refreshed_count = 0
    if refresh_urls:
        updated_existing = []
        for t in existing_tweets:
            tid = t.get("id_str")
            fresh = new_by_id.get(tid) if tid else None
            if fresh:
                changed = (
                    t.get("media_urls") != fresh.get("media_urls")
                    or t.get("video_url") != fresh.get("video_url")
                    or t.get("video_urls") != fresh.get("video_urls")
                )
                if changed:
                    nt = dict(t)
                    if fresh.get("media_urls"):
                        nt["media_urls"] = fresh["media_urls"]
                    if fresh.get("video_url"):
                        nt["video_url"] = fresh["video_url"]
                    if fresh.get("video_urls"):
                        nt["video_urls"] = fresh["video_urls"]
                    if fresh.get("post_url") and not nt.get("post_url"):
                        nt["post_url"] = fresh["post_url"]
                    updated_existing.append(nt)
                    refreshed_count += 1
                    continue
            updated_existing.append(t)

    if not unique_new and refreshed_count == 0:
        return existing_tweets
    if unique_new:
        print(f"✨ Appended: {len(unique_new)} new tweets")
    if refreshed_count:
        print(f"🔄 Refreshed signed media URLs for {refreshed_count} existing posts")
    merged = unique_new + updated_existing
    # 過去ポスト遡り取得（スキップ／全件取得）時も新しい順を維持する
    if any(get_tweet_sort_key(t) > 0 for t in merged):
        merged.sort(key=get_tweet_sort_key, reverse=True)
    return merged

# ---------------------------------------------------------------------------
# Gist作成・移動 (インメモリ更新)
# ---------------------------------------------------------------------------

def create_gist_for_user(user, tweets, deleted_ids=None):
    """新しいユーザGistを作成 (階層構造: users -> user -> tweets)"""
    data = {"users": {user: {"tweets": tweets}}}
    if deleted_ids:
        data["deleted_ids"] = list(deleted_ids)
    # tempdir 内に data.json という名前で作成（gh gist create はファイル名をそのまま使う）
    tmp_dir = tempfile.mkdtemp()
    tmp_file = os.path.join(tmp_dir, "data.json")
    try:
        with open(tmp_file, 'w', encoding='utf-8') as f:
            json.dump(data, f, ensure_ascii=False, separators=(",", ":"))
        result = subprocess.run(
            ["gh", "gist", "create", tmp_file, "-d", "Gallery User Data"],
            capture_output=True, text=True,
        )
    finally:
        if os.path.exists(tmp_file):
            os.unlink(tmp_file)
        os.rmdir(tmp_dir)
    if result.returncode != 0:
        print(f"❌ Failed: {result.stderr}")
        sys.exit(1)
    return result.stdout.strip().rstrip("/").split("/")[-1]

def update_or_migrate_user_gist_in_memory(
    promote_gist_id,
    promote_data,
    user,
    merged_tweets,
    gist_cache,
    extra_deleted_ids=None,
):
    """ユーザGistのデータをメモリ上で更新し、必要なら新規Gistを作成してマイグレーションを行う。"""
    if not is_multi_user_format(promote_data):
        print(f"⚠️  Warning: Target Gist {promote_gist_id} is not in multi-user format. Converting...")
        promote_data = {"users": {}}

    existing_deleted_ids = list(promote_data.get("deleted_ids") or [])
    if extra_deleted_ids:
        seen_del = {str(x) for x in existing_deleted_ids if x}
        for raw_id in extra_deleted_ids:
            sid = str(raw_id or "")
            if sid and sid not in seen_del:
                existing_deleted_ids.append(sid)
                seen_del.add(sid)
    users_data = dict(promote_data.get("users", {}))
    user_lower = user.lower()

    # 1ユーザーの累計保持上限（USER_MAX_TWEETS）を超える分のみ古い方からトリミング
    if len(merged_tweets) > USER_MAX_TWEETS:
        print(f"⚠️  User tweet cap reached ({len(merged_tweets)} > {USER_MAX_TWEETS}). Keeping newest {USER_MAX_TWEETS}.")
        merged_tweets = merged_tweets[:USER_MAX_TWEETS]

    # 他の全ユーザ数と全ポスト数を合計（大文字小文字非区別）
    other_users_count = sum(
        1 for u_name in users_data.keys()
        if u_name.lower() != user_lower
    )
    current_total = sum(
        len(u.get("tweets", []))
        for u_name, u in users_data.items()
        if u_name.lower() != user_lower
    )

    # 相乗りGistで合計件数が分割閾値を超える場合のみ、対象ユーザーを単独の新規Gistへ移行する
    # （既に単独占有している子Gistなら新規作成せず同一Gistへ USER_MAX_TWEETS まで蓄積）
    if other_users_count > 0 and current_total + len(merged_tweets) > GIST_MAX_TWEETS:
        print(f"⚠️  Shared Gist limit reached ({current_total} + {len(merged_tweets)} > {GIST_MAX_TWEETS}). Migrating @{user} to dedicated Gist...")
        new_id = (
            create_gist_for_user(user, merged_tweets, deleted_ids=extra_deleted_ids)
            if extra_deleted_ids
            else create_gist_for_user(user, merged_tweets)
        )
        # 移行元のGistからユーザのデータを削除（メモリ上）
        existing_key = next((k for k in users_data.keys() if k.lower() == user_lower), None)
        if existing_key is not None:
            del users_data[existing_key]
            # 移行元Gistの更新をキューに積む（deleted_ids を保持）
            source_payload = {"users": users_data}
            if existing_deleted_ids:
                source_payload["deleted_ids"] = existing_deleted_ids
            gist_cache[promote_gist_id]["data"] = source_payload
            gist_cache[promote_gist_id]["is_modified"] = True
            # Master Gist が新 Gist ID を指す前に旧共有 Gist からユーザーを削除すると、
            # 移行中や Master 更新失敗時にゼロ件表示となるため Master 更新後まで遅延させる
            gist_cache[promote_gist_id]["defer_until_master_updated"] = True
        new_payload = {"users": {user: {"tweets": merged_tweets}}}
        if extra_deleted_ids:
            new_payload["deleted_ids"] = list(dict.fromkeys(str(x) for x in extra_deleted_ids if x))
        return new_id, new_payload

    # 追記保存（メモリ上、既存の deleted_ids を必ず保持する）
    existing_key = next((k for k in users_data.keys() if k.lower() == user_lower), None)
    if existing_key is not None and existing_key != user:
        del users_data[existing_key]
    users_data[user] = {"tweets": merged_tweets}
    updated_data = {"users": users_data}
    if existing_deleted_ids:
        updated_data["deleted_ids"] = existing_deleted_ids
    return promote_gist_id, updated_data

# ---------------------------------------------------------------------------
# メイン
# ---------------------------------------------------------------------------

def trim_child_gist_payload_to_byte_limit(payload, max_bytes=CHILD_GIST_MAX_BYTES):
    """
    子 Gist ペイロードのコンパクト JSON バイト数が max_bytes (既定 9.5MB < GitHub 10MB 制限) を
    超える場合、最大ユーザーバケットの古い投稿（末尾側）から必要分だけトリミングして収める。
    戻り値: (payload_dict, json_str, trimmed_count)
    """
    json_str = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    raw_len = len(json_str.encode("utf-8"))
    if raw_len <= max_bytes or not isinstance(payload, dict) or not isinstance(payload.get("users"), dict):
        return payload, json_str, 0

    trimmed_total = 0
    working = dict(payload)
    working_users = {
        u: (dict(ud) if isinstance(ud, dict) else ud)
        for u, ud in working["users"].items()
    }
    working["users"] = working_users

    # 最もツイート数の多いユーザーの末尾（古い投稿）から二分探索で一括トリミング
    while raw_len > max_bytes:
        candidates = [
            (u, ud)
            for u, ud in working_users.items()
            if isinstance(ud, dict) and isinstance(ud.get("tweets"), list) and len(ud["tweets"]) > 1
        ]
        if not candidates:
            break
        target_u, target_ud = max(candidates, key=lambda kv: len(kv[1]["tweets"]))
        tweets = list(target_ud["tweets"])
        lo, hi = 1, len(tweets) - 1
        best_keep = 1
        while lo <= hi:
            mid = (lo + hi) // 2
            target_ud["tweets"] = tweets[:mid]
            cand_str = json.dumps(working, ensure_ascii=False, separators=(",", ":"))
            if len(cand_str.encode("utf-8")) <= max_bytes:
                best_keep = mid
                lo = mid + 1
            else:
                hi = mid - 1
        removed = len(tweets) - best_keep
        target_ud["tweets"] = tweets[:best_keep]
        trimmed_total += removed
        json_str = json.dumps(working, ensure_ascii=False, separators=(",", ":"))
        raw_len = len(json_str.encode("utf-8"))
        if removed == 0:
            break

    if trimmed_total > 0:
        mb = raw_len / (1024 * 1024)
        print(
            f"⚠️  Child Gist payload exceeded {max_bytes / (1024 * 1024):.1f}MB limit. "
            f"Trimmed {trimmed_total} oldest tweet(s) (final size: {mb:.2f}MB)."
        )
    return working, json_str, trimmed_total


def flush_child_gist_updates(child_gist_updates, max_attempts=3, base_delay=2.0):
    """変更された子Gist群を gh gist edit で一括反映する（9.5MB上限トリミング・一時エラーリトライ・失敗検知付き）。"""
    attempts = max(1, int(max_attempts))
    for g_id, cache_info in (child_gist_updates or {}).items():
        if not cache_info.get("is_modified"):
            continue
        print(f"☁️ Batch Updating Gist ({g_id})...")
        trimmed_data, payload_str, trimmed_cnt = trim_child_gist_payload_to_byte_limit(cache_info["data"])
        if trimmed_cnt > 0:
            cache_info["data"] = trimmed_data
        for attempt in range(1, attempts + 1):
            fd, tmp = tempfile.mkstemp(suffix=".json")
            try:
                with os.fdopen(fd, 'w', encoding='utf-8') as f:
                    f.write(payload_str)
                res = subprocess.run(
                    ["gh", "gist", "edit", g_id, "-f", cache_info["filename"], tmp],
                    capture_output=True,
                    text=True,
                )
            finally:
                if os.path.exists(tmp):
                    os.unlink(tmp)
            rc = getattr(res, "returncode", 0)
            if not (isinstance(rc, int) and rc != 0):
                try:
                    from adaptive_cooldown import record_gist_edits
                    record_gist_edits(1)
                except Exception:
                    pass
                break
            err_detail = (getattr(res, "stderr", None) or getattr(res, "stdout", None) or "").strip()
            if attempt < attempts and _is_retryable_gist_edit_error(err_detail):
                sleep_sec = base_delay * (2 ** (attempt - 1)) if base_delay > 0 else 0.0
                print(
                    f"⚠️ gh gist edit transient error for child Gist {g_id} "
                    f"(attempt {attempt}/{attempts}): {err_detail}. Retrying in {sleep_sec:.1f}s...",
                    file=sys.stderr,
                )
                if sleep_sec > 0:
                    time.sleep(sleep_sec)
                continue
            raise RuntimeError(
                f"gh gist edit failed for child Gist {g_id} (rc={res.returncode}): {err_detail}"
            )


def process_multi_user_append(
    master_data,
    new_tweets,
    promote_gist_id_override=None,
    from_scratch=False,
    is_candidate=False,
    refresh_urls=False,
    initial_gist_cache=None,
    observed_pinned_ids_by_user=None,
    observed_x_media_counts_by_user=None,
    deferred_child_updates=None,
    classify_and_prune=False,
    fetch_all=False,
    platform="x",
    force_users=None,
    classify_fn=None,
):
    user_groups = group_tweets_by_user(new_tweets)
    extra_user_lowers = set()
    if observed_pinned_ids_by_user:
        extra_user_lowers.update(observed_pinned_ids_by_user.keys())
    if force_users:
        extra_user_lowers.update(str(u).strip().lstrip("@").lower() for u in force_users if u)
    if extra_user_lowers:
        existing_group_lowers = {k.lower() for k in user_groups.keys()}
        for u_lower in extra_user_lowers:
            if u_lower not in existing_group_lowers:
                canonical_key = next(
                    (k for k in master_data.get("user_gists", {}).keys() if k.lower() == u_lower),
                    u_lower,
                )
                user_groups[canonical_key] = []
    user_gists_map = master_data.get("user_gists", {})
    master_tweets = master_data.get("tweets", [])

    # Gistの取得結果と更新状態をキャッシュして、最後に一括で書き込む
    gist_cache = dict(initial_gist_cache) if initial_gist_cache else {}  # { gist_id: {"filename": str, "data": dict, "is_modified": bool} }

    migrated_count = 0

    for user, tweets in user_groups.items():
        if user == "Unknown":
            if from_scratch:
                master_tweets = [t for t in master_tweets if extract_username(t) != "Unknown"]
                master_tweets = tweets + master_tweets
            else:
                master_tweets = append_tweets(master_tweets, tweets, refresh_urls=refresh_urls)
            continue

        print(f"--- @{user} ---")
        canonical_user = user
        if user not in user_gists_map:
            for k in user_gists_map.keys():
                if k.lower() == user.lower():
                    canonical_user = k
                    break

        promote_gist_id = (
            promote_gist_id_override
            or get_gist_id_from_entry(user_gists_map.get(canonical_user))
            or select_promote_gist_from_master(master_data)
        )
        if not promote_gist_id:
            if not tweets:
                continue
            promote_gist_id = create_gist_for_user(user, [])

        # キャッシュから取得、なければフェッチ
        if promote_gist_id in gist_cache:
            p_filename = gist_cache[promote_gist_id]["filename"]
            p_data = gist_cache[promote_gist_id]["data"]
        else:
            p_filename, p_data = fetch_gist_data(promote_gist_id)
            gist_cache[promote_gist_id] = {"filename": p_filename, "data": p_data, "is_modified": False}

        # アプリ側で削除済みのID (deleted_ids) が再取得・復活するのを防止
        deleted_ids_set = {str(x) for x in (p_data.get("deleted_ids") or []) if x}
        if deleted_ids_set and not from_scratch:
            before_cnt = len(tweets)
            tweets = [t for t in tweets if str(t.get("id_str") or t.get("id") or "") not in deleted_ids_set]
            filtered_cnt = before_cnt - len(tweets)
            if filtered_cnt > 0:
                print(f"🛡️ Filtered {filtered_cnt} previously deleted post(s) for @{user}.")

        obs_pinned = (
            observed_pinned_ids_by_user.get(user.lower())
            if observed_pinned_ids_by_user
            else None
        )
        existing_entry = user_gists_map.get(canonical_user)
        was_unavailable = (
            bool(existing_entry.get("is_unavailable", False))
            if isinstance(existing_entry, dict)
            else False
        )
        if isinstance(existing_entry, dict):
            user_is_candidate = bool(existing_entry.get("is_candidate", False))
        elif existing_entry is not None:
            user_is_candidate = False
        else:
            user_is_candidate = bool(is_candidate)
        should_classify_user = bool(classify_and_prune and not user_is_candidate)
        if classify_and_prune and user_is_candidate:
            print(f"ℹ️ Skipping classify-and-prune for Candidate account @{user}.")
        old_full_fetched = (
            bool(existing_entry.get("full_fetched", False) or existing_entry.get("full_classified", False))
            if isinstance(existing_entry, dict)
            else False
        )
        pin_only_update = False
        master_newer_tweet_drifted = False
        added_new = 0
        existing = []

        if from_scratch:
            # 既存データを削除して取得データで丸ごと置き換え
            merged = tweets
            if obs_pinned is not None:
                merged, _ = sync_pinned_flags(merged, obs_pinned)
            added_new = len(merged)
            migrated_count += len(merged)
            # マスターGistのツイート一覧からも当該ユーザーの過去ツイートを除外
            master_tweets = [t for t in master_tweets if extract_username(t).lower() != user.lower()]
        else:
            existing = get_user_tweets(p_data, user)
            if deleted_ids_set:
                existing = [t for t in existing if str(t.get("id_str") or t.get("id") or "") not in deleted_ids_set]
            merged = append_tweets(existing, tweets, refresh_urls=refresh_urls)
            added_new = max(len(merged) - len(existing), 0)
            merged, pin_changed = sync_pinned_flags(merged, obs_pinned)
            desired_master = build_master_thumbnail_entry(user, merged) if merged else {}
            current_master = next(
                (t for t in master_tweets if extract_username(t).lower() == user.lower()),
                None,
            )
            master_thumb_differs = bool(desired_master) and (
                current_master is None
                or str(current_master.get("id_str") or "") != str(desired_master.get("id_str") or "")
                or current_master.get("media_urls") != desired_master.get("media_urls")
                or bool(current_master.get("is_pinned", False)) != bool(desired_master.get("is_pinned", False))
            )
            latest_child_ts = get_latest_tweet_timestamp_ms(merged)
            current_master_ts = int(get_tweet_sort_key(current_master) or 0) if current_master else 0
            master_newer_tweet_drifted = bool(desired_master) and (
                current_master is None or latest_child_ts > current_master_ts
            )
            needs_full_fetched_mark = bool(fetch_all and merged and not old_full_fetched)
            # 新規投稿0件・ピン状態変化なし・URLリフレッシュなし・取得不可解除なし・Masterズレなし・全件取得/分類マーク不要なら無変更としてスキップ
            if (
                merged == existing
                and not was_unavailable
                and not master_newer_tweet_drifted
                and not needs_full_fetched_mark
                and not (should_classify_user and fetch_all)
                and ((len(tweets) == 0 and not pin_changed) or not master_thumb_differs)
            ):
                continue
            pin_only_update = (added_new == 0 and len(tweets) == 0)
            migrated_count += added_new

        pruned_other_ids = []
        classified_cats = None
        classified_cat_thumbs = None
        if should_classify_user and merged:
            active_classify_fn = classify_fn
            if active_classify_fn is None:
                try:
                    from classify_media import classify_and_prune_user_tweets as _default_classify_fn
                    active_classify_fn = _default_classify_fn
                except ImportError as e:
                    print(
                        f"⚠️ Skipping classify-and-prune for @{user}: missing classifier dependency ({e}). "
                        f"Install with: {sys.executable} -m pip install -r requirements.txt",
                        file=sys.stderr,
                    )
                    should_classify_user = False
            if should_classify_user:
                target_ids = (
                    None
                    if fetch_all
                    else [
                        str(t.get("id_str") or t.get("id") or "")
                        for t in tweets
                        if (t.get("id_str") or t.get("id"))
                    ]
                )
                if target_ids is None or target_ids:
                    try:
                        clf_res = active_classify_fn(
                            merged,
                            username=canonical_user,
                            target_ids=target_ids,
                            platform=platform,
                        )
                    except ImportError as e:
                        print(
                            f"⚠️ Skipping classify-and-prune for @{user}: missing classifier dependency ({e}). "
                            f"Install with: {sys.executable} -m pip install -r requirements.txt",
                            file=sys.stderr,
                        )
                        should_classify_user = False
                    else:
                        merged = clf_res.get("kept_tweets", merged)
                        pruned_other_ids = list(clf_res.get("pruned_ids") or [])
                        classified_cats = list(clf_res.get("cats") or [])
                        classified_cat_thumbs = dict(clf_res.get("cat_thumbs") or {})
                        if clf_res.get("kept_all_to_avoid_empty"):
                            print(f"⚠️ All classified posts for @{user} were 'other'; keeping posts to avoid empty account.")
                        elif pruned_other_ids:
                            print(f"🧹 Auto-pruned {len(pruned_other_ids)} 'other' post(s) for @{user} (added to deleted_ids).")

        # 子Gist内容が変わっている場合のみメモリ上で子Gistを更新
        if from_scratch or merged != existing or pruned_other_ids:
            final_id, updated_data = update_or_migrate_user_gist_in_memory(
                promote_gist_id,
                p_data,
                user,
                merged,
                gist_cache,
                extra_deleted_ids=pruned_other_ids or None,
            )
            # USER_MAX_TWEETS トリミング後の実件数に merged を同期（Master の post_count / media_count 整合性維持）
            if len(merged) > USER_MAX_TWEETS:
                merged = merged[:USER_MAX_TWEETS]

            # キャッシュを更新し、変更フラグを立てる
            if final_id not in gist_cache:
                # 新規Gistが作成された場合。作成時に書き込まれているので is_modified=False
                gist_cache[final_id] = {"filename": "data.json", "data": updated_data, "is_modified": False}
            else:
                gist_cache[final_id]["data"] = updated_data
                gist_cache[final_id]["is_modified"] = True
        else:
            final_id = promote_gist_id

        now_ms = int(time.time() * 1000)
        old_full_classified = (
            bool(existing_entry.get("full_classified", False))
            if isinstance(existing_entry, dict)
            else False
        )
        if isinstance(existing_entry, dict):
            user_priority = existing_entry.get("priority_updated_at", now_ms)
            old_last_media_updated_at = existing_entry.get("last_media_updated_at")
        elif existing_entry is not None:
            user_priority = now_ms
            old_last_media_updated_at = None
        else:
            user_priority = now_ms
            old_last_media_updated_at = None

        if fetch_all and merged:
            user_full_fetched = True
        elif from_scratch:
            # 件数上限付きやり直し取得では過去ポストを破棄するため全件取得済みフラグを解除
            user_full_fetched = False
        else:
            user_full_fetched = old_full_fetched

        if user_is_candidate:
            user_full_classified = False
        elif should_classify_user and fetch_all:
            user_full_classified = True
        elif added_new > 0 and not should_classify_user:
            # 未分類の新規ポストが追加された場合は full_classified フラグを外す
            user_full_classified = False
        else:
            user_full_classified = old_full_classified

        old_has_video = existing_entry.get("has_video", False) if isinstance(existing_entry, dict) else False
        user_has_video = check_user_has_video(merged) or (old_has_video and not pruned_other_ids)
        user_post_count = len(merged)
        user_media_count = count_user_media_items(merged)
        obs_x_media = (
            observed_x_media_counts_by_user.get(user.lower())
            if observed_x_media_counts_by_user
            else None
        )
        old_x_media = (
            existing_entry.get("x_media_count")
            if isinstance(existing_entry, dict)
            else None
        )
        user_x_media_count = obs_x_media if obs_x_media is not None else old_x_media

        entry_data = {
            "gist_id": final_id,
            "priority_updated_at": user_priority,
        }
        if pin_only_update:
            # 0件保存（ピン変更・取得不可解除）では現在時刻を捏造しない。
            # ただし子 Gist に Master より新しい投稿が存在するズレ修復時のみ、
            # 既存の last_media_updated_at を子 Gist 最新投稿時刻まで引き上げる。
            if old_last_media_updated_at:
                if master_newer_tweet_drifted:
                    latest_merged_ts = get_latest_tweet_timestamp_ms(merged)
                    entry_data["last_media_updated_at"] = max(
                        int(old_last_media_updated_at), latest_merged_ts
                    )
                else:
                    entry_data["last_media_updated_at"] = old_last_media_updated_at
        else:
            entry_data["last_media_updated_at"] = now_ms
        if user_is_candidate:
            entry_data["is_candidate"] = True
        if user_full_fetched:
            entry_data["full_fetched"] = True
        if user_full_classified:
            entry_data["full_classified"] = True
        if user_has_video:
            entry_data["has_video"] = True
        if user_media_count > 0:
            entry_data["media_count"] = user_media_count
        if user_post_count > 0:
            entry_data["post_count"] = user_post_count
        if user_x_media_count is not None:
            try:
                xv = int(user_x_media_count)
                if xv >= 0:
                    entry_data["x_media_count"] = xv
            except (TypeError, ValueError):
                pass
        if classified_cats is not None:
            if classified_cats:
                entry_data["cats"] = classified_cats
            if classified_cat_thumbs:
                entry_data["cat_thumbs"] = classified_cat_thumbs
        elif isinstance(existing_entry, dict):
            if existing_entry.get("cats"):
                entry_data["cats"] = list(existing_entry["cats"])
            if isinstance(existing_entry.get("cat_thumbs"), dict) and existing_entry["cat_thumbs"]:
                entry_data["cat_thumbs"] = dict(existing_entry["cat_thumbs"])
        user_gists_map[canonical_user] = entry_data
        master_tweets = [t for t in master_tweets if extract_username(t).lower() != user.lower()]
        master_entry = build_master_thumbnail_entry(user, merged)
        if master_entry:
            master_tweets.insert(0, master_entry)

    print(f"📊 Total migrated to user Gists: {migrated_count} tweets")

    # ループ終了後、変更があったGistのみを一括で更新する
    # （移行元の旧共有Gist削除は呼び出し元が deferred_child_updates を渡した場合、
    # Master Gist 更新完了後まで遅延させて参照不整合を防ぐ）
    immediate_updates = {}
    for g_id, cache_info in gist_cache.items():
        if not cache_info.get("is_modified"):
            continue
        if deferred_child_updates is not None and cache_info.get("defer_until_master_updated"):
            deferred_child_updates[g_id] = cache_info
        else:
            immediate_updates[g_id] = cache_info
    flush_child_gist_updates(immediate_updates)

    # スキーマ統一: 全ユーザーエントリに priority_updated_at を持たせる（未設定は 0）
    unified_user_gists = {}
    for u, entry in user_gists_map.items():
        if isinstance(entry, dict):
            e_dict = {
                "gist_id": entry.get("gist_id", ""),
                "priority_updated_at": int(entry.get("priority_updated_at", 0) or 0),
            }
            if entry.get("is_candidate"):
                e_dict["is_candidate"] = True
            if entry.get("full_fetched"):
                e_dict["full_fetched"] = True
            if entry.get("full_classified"):
                e_dict["full_classified"] = True
            if entry.get("is_unavailable"):
                e_dict["is_unavailable"] = True
            if entry.get("has_video"):
                e_dict["has_video"] = True
            if entry.get("last_media_updated_at"):
                e_dict["last_media_updated_at"] = int(entry["last_media_updated_at"])
            if entry.get("media_count"):
                e_dict["media_count"] = int(entry["media_count"])
            if entry.get("post_count"):
                e_dict["post_count"] = int(entry["post_count"])
            if entry.get("x_media_count") is not None:
                e_dict["x_media_count"] = int(entry["x_media_count"])
            if entry.get("cats"):
                e_dict["cats"] = list(entry["cats"])
            if isinstance(entry.get("cat_thumbs"), dict) and entry["cat_thumbs"]:
                e_dict["cat_thumbs"] = dict(entry["cat_thumbs"])
            unified_user_gists[u] = e_dict
        else:
            unified_user_gists[u] = {
                "gist_id": str(entry),
                "priority_updated_at": 0,
            }

    master_data["user_gists"] = unified_user_gists
    master_data["tweets"] = master_tweets
    return master_data

def validate_master_gist_update(initial_user_gists, final_output, platform="x"):
    """
    マスターGist上書き前の安全検証:
    1. プラットフォーム不一致（X更新時に Instagram マスターデータで上書き等）を拒否
    2. 既存アカウント数が20件以上あるマスターGistでの急激な減少（50%未満）を拒否
    """
    if not isinstance(final_output, dict) or "user_gists" not in final_output:
        return False, "Invalid master Gist payload (missing user_gists)"

    screen_name = str(final_output.get("user_screen_name") or "").strip().lower()
    if platform == "x" and screen_name in ("instagram", "tiktok"):
        return False, f"Cross-platform safety block: refusing to write {screen_name} master payload into X Master Gist"
    if platform == "instagram" and screen_name == "tiktok":
        return False, "Cross-platform safety block: refusing to write tiktok master payload into Instagram Master Gist"
    if platform == "tiktok" and screen_name == "instagram":
        return False, "Cross-platform safety block: refusing to write instagram master payload into TikTok Master Gist"

    new_count = len(final_output.get("user_gists", {}))
    old_count = len(initial_user_gists or {})
    if old_count >= 20 and new_count < (old_count * 0.5):
        return False, f"Catastrophic shrink safety block: user_gists would drop from {old_count} to {new_count}"

    return True, ""


def merge_master_gist_updates(latest_master_data, updated_master_data, touched_users=None):
    """
    Master Gist 書き込み直前に再取得した最新データ (latest_master_data) に対し、
    今回変更したユーザー (touched_users) の user_gists / tweets 差分だけをマージする。
    並列稼働する classify_media.py 等が他ユーザーへ書き込んだ cats / cat_thumbs や
    追加・削除・ピン変更を古いスナップショットで巻き戻すのを防ぐ。
    """
    if not is_master_gist_format(latest_master_data):
        return updated_master_data

    merged = dict(latest_master_data)
    merged_user_gists = dict(latest_master_data.get("user_gists", {}))
    updated_user_gists = updated_master_data.get("user_gists", {})
    touched_lower = {
        str(u).strip().lstrip("@").lower()
        for u in (touched_users or [])
        if u and str(u).strip()
    }

    if touched_lower:
        for u_lower in touched_lower:
            upd_key, upd_entry = find_user_gist_entry(updated_user_gists, u_lower)
            if not upd_key:
                continue
            lat_key, lat_entry = find_user_gist_entry(merged_user_gists, u_lower)
            target_key = lat_key or upd_key
            if isinstance(upd_entry, dict):
                new_entry = dict(upd_entry)
                # 対象ユーザー自身が並列分類されていた場合も最新側の cats / cat_thumbs / 欠損カウントを温存
                if isinstance(lat_entry, dict):
                    if not new_entry.get("cats") and lat_entry.get("cats"):
                        new_entry["cats"] = list(lat_entry["cats"])
                    if (
                        not new_entry.get("cat_thumbs")
                        and isinstance(lat_entry.get("cat_thumbs"), dict)
                        and lat_entry["cat_thumbs"]
                    ):
                        new_entry["cat_thumbs"] = dict(lat_entry["cat_thumbs"])
                    for count_key in ("media_count", "post_count", "x_media_count"):
                        if new_entry.get(count_key) is None and lat_entry.get(count_key) is not None:
                            new_entry[count_key] = lat_entry[count_key]
                merged_user_gists[target_key] = new_entry
            else:
                merged_user_gists[target_key] = upd_entry

        # tweets も対象ユーザー分だけ差し替え、他ユーザーは最新状態をそのまま維持
        updated_tweets_by_user = {}
        for t in updated_master_data.get("tweets", []):
            u_low = str(t.get("username") or "").strip().lower()
            if u_low in touched_lower:
                updated_tweets_by_user.setdefault(u_low, []).append(t)

        merged_tweets = []
        replaced_users = set()
        for t in latest_master_data.get("tweets", []):
            u_low = str(t.get("username") or "").strip().lower()
            if u_low in touched_lower:
                if u_low not in replaced_users:
                    merged_tweets.extend(updated_tweets_by_user.get(u_low, []))
                    replaced_users.add(u_low)
            else:
                merged_tweets.append(t)
        for u_low, t_list in updated_tweets_by_user.items():
            if u_low not in replaced_users:
                merged_tweets.extend(t_list)

        merged["user_gists"] = merged_user_gists
        merged["tweets"] = merged_tweets
        return merged

    # touched_users が特定できない場合でも、最新側の cats / cat_thumbs が欠落しないよう引き継ぐ
    fallback = dict(updated_master_data)
    fallback_ug = dict(updated_user_gists)
    for lat_u, lat_entry in merged_user_gists.items():
        if not isinstance(lat_entry, dict):
            continue
        upd_key, upd_entry = find_user_gist_entry(fallback_ug, lat_u)
        if not upd_key or not isinstance(upd_entry, dict):
            continue
        new_entry = dict(upd_entry)
        changed = False
        if not new_entry.get("cats") and lat_entry.get("cats"):
            new_entry["cats"] = list(lat_entry["cats"])
            changed = True
        if (
            not new_entry.get("cat_thumbs")
            and isinstance(lat_entry.get("cat_thumbs"), dict)
            and lat_entry["cat_thumbs"]
        ):
            new_entry["cat_thumbs"] = dict(lat_entry["cat_thumbs"])
            changed = True
        if changed:
            fallback_ug[upd_key] = new_entry
    fallback["user_gists"] = fallback_ug
    return fallback


_TRANSIENT_GIST_EDIT_ERRORS = (
    "http 409",
    "gist cannot be updated",
    "http 500",
    "http 502",
    "http 503",
    "http 504",
    "bad gateway",
    "service unavailable",
    "gateway timeout",
    "connection reset",
    "eof",
    "timed out",
    "timeout",
)


def _is_retryable_gist_edit_error(err_detail):
    """gh gist edit の失敗が一時的な競合 (HTTP 409) や 5xx / 通信エラーかを判定する。"""
    low = (err_detail or "").lower()
    return any(tok in low for tok in _TRANSIENT_GIST_EDIT_ERRORS)


def write_master_gist_safely(
    gist_id,
    gist_filename,
    final_output,
    local_asset_path,
    touched_users=None,
    platform="x",
    max_attempts=4,
    base_delay=2.0,
):
    """
    共有ローカルパス (assets/data/data.json) との競合を防ぐため、
    プロセス固有の一時ファイルから gh gist edit を実行し、ローカルミラーはアトミック置換する。
    並列書き込みによる HTTP 409 Conflict や一時 5xx エラー時は、指数バックオフ後に
    最新 Master Gist を再取得・対象ユーザー差分のみ再マージして安全にリトライする。
    """
    attempts = max(1, int(max_attempts))
    current_output = final_output
    current_filename = gist_filename

    for attempt in range(1, attempts + 1):
        payload_str = json.dumps(current_output, ensure_ascii=False, indent=2)
        fd, tmp_upload = tempfile.mkstemp(suffix=".json", prefix="master_upload_")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(payload_str)
            res = subprocess.run(
                ["gh", "gist", "edit", gist_id, "-f", current_filename, tmp_upload],
                capture_output=True,
                text=True,
            )
        finally:
            if os.path.exists(tmp_upload):
                os.unlink(tmp_upload)

        if not (isinstance(res.returncode, int) and res.returncode != 0):
            try:
                from adaptive_cooldown import record_gist_edits
                record_gist_edits(1)
            except Exception:
                pass
            break

        err_detail = (res.stderr or res.stdout or "").strip()
        if attempt < attempts and _is_retryable_gist_edit_error(err_detail):
            sleep_sec = (
                base_delay * (2 ** (attempt - 1)) + random.uniform(0.3, 1.5)
                if base_delay > 0
                else 0.0
            )
            print(
                f"⚠️ gh gist edit transient error for {gist_id} "
                f"(attempt {attempt}/{attempts}): {err_detail}. "
                f"Retrying in {sleep_sec:.1f}s...",
                file=sys.stderr,
            )
            if sleep_sec > 0:
                time.sleep(sleep_sec)

            # 競合相手の変更を巻き戻さないため、リトライ前に最新 Master Gist を再取得して対象ユーザー差分だけ再マージ
            if touched_users:
                _GIST_RAW_CACHE.pop(gist_id, None)
                latest_fn, latest_master = fetch_gist_data(gist_id)
                if is_master_gist_format(latest_master):
                    remerged = merge_master_gist_updates(
                        latest_master,
                        current_output,
                        touched_users=touched_users,
                    )
                    validation_base = {
                        u: get_gist_id_from_entry(e)
                        for u, e in latest_master.get("user_gists", {}).items()
                    }
                    ok, v_err = validate_master_gist_update(
                        validation_base, remerged, platform=platform
                    )
                    if not ok:
                        raise RuntimeError(f"ABORTED Master Gist retry: {v_err}")
                    current_output = remerged
                    if latest_fn:
                        current_filename = latest_fn
            continue

        raise RuntimeError(
            f"gh gist edit failed for {gist_id} (rc={res.returncode}): {err_detail}"
        )

    _GIST_RAW_CACHE.pop(gist_id, None)

    try:
        os.makedirs(os.path.dirname(local_asset_path) or ".", exist_ok=True)
        tmp_local = f"{local_asset_path}.tmp.{os.getpid()}"
        with open(tmp_local, "w", encoding="utf-8") as f:
            f.write(payload_str)
        os.replace(tmp_local, local_asset_path)
    except Exception as e:
        print(f"⚠️ Warning: Failed to update local mirror {local_asset_path}: {e}", file=sys.stderr)


def load_pending_master_updates(pending_path):
    """保留中の Master Gist 更新差分ファイルを読み込む（未存在・破損時は None）"""
    if not pending_path or not os.path.exists(pending_path):
        return None
    try:
        with open(pending_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("entries"), dict):
            return data
    except Exception as e:
        print(f"⚠️ Warning: Failed to read pending master updates file {pending_path}: {e}", file=sys.stderr)
    return None


def count_pending_master_updates(pending_path):
    """保留ファイルに溜まっている未反映ユーザー数を返す"""
    data = load_pending_master_updates(pending_path)
    if not data:
        return 0
    return len(data.get("entries") or {})


def record_pending_master_updates(
    pending_path,
    master_gist_id,
    platform,
    updated_master_data,
    touched_users,
    existing_users_before=None,
):
    """
    対象ユーザー分の Master Gist 差分 (user_gists エントリ & 代表ツイート) を
    ローカルの保留ファイルへアトミックに追記保存する。
    """
    if not pending_path or not touched_users:
        return 0

    existing_pending = load_pending_master_updates(pending_path)
    if (
        existing_pending
        and existing_pending.get("gist_id") == master_gist_id
        and normalize_platform(existing_pending.get("platform") or platform) == normalize_platform(platform)
    ):
        entries = dict(existing_pending.get("entries") or {})
        tweets_by_user = dict(existing_pending.get("tweets") or {})
        was_existing_map = dict(existing_pending.get("was_existing") or {})
    else:
        entries = {}
        tweets_by_user = {}
        was_existing_map = {}

    updated_ug = updated_master_data.get("user_gists", {}) or {}
    updated_tweets = updated_master_data.get("tweets", []) or []
    existing_before_lower = {
        str(u).strip().lstrip("@").lower()
        for u in (existing_users_before or [])
        if u and str(u).strip()
    }

    recorded = 0
    for raw_u in touched_users:
        u_lower = str(raw_u).strip().lstrip("@").lower()
        if not u_lower:
            continue
        upd_key, upd_entry = find_user_gist_entry(updated_ug, u_lower)
        if not upd_key:
            continue
        for old_k in [k for k in entries.keys() if k.lower() == u_lower and k != upd_key]:
            del entries[old_k]
        entries[upd_key] = dict(upd_entry) if isinstance(upd_entry, dict) else upd_entry

        # 新規追加ユーザー (was_existing=False) が同一バッチ内で再更新されても False を維持
        if u_lower not in was_existing_map:
            was_existing_map[u_lower] = (u_lower in existing_before_lower)

        user_tweets = [
            t for t in updated_tweets
            if str(t.get("username") or "").strip().lower() == u_lower
        ]
        if user_tweets:
            tweets_by_user[u_lower] = user_tweets
        recorded += 1

    if recorded == 0:
        return 0

    payload = {
        "gist_id": master_gist_id,
        "platform": normalize_platform(platform),
        "entries": entries,
        "tweets": tweets_by_user,
        "was_existing": was_existing_map,
    }
    os.makedirs(os.path.dirname(pending_path) or ".", exist_ok=True)
    tmp_path = f"{pending_path}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
    os.replace(tmp_path, pending_path)
    return len(entries)


def remove_users_from_pending_master_file(pending_path, users_to_remove):
    """即時反映済みユーザーを保留ファイルから除外し、後続フラッシュによる古い gist_id 上書きを防ぐ。"""
    if not pending_path or not users_to_remove:
        return
    pending = load_pending_master_updates(pending_path)
    if not pending:
        return
    remove_lowers = {
        str(u).strip().lstrip("@").lower()
        for u in users_to_remove
        if u and str(u).strip()
    }
    if not remove_lowers:
        return

    entries = dict(pending.get("entries") or {})
    tweets_by_user = dict(pending.get("tweets") or {})
    was_existing_map = dict(pending.get("was_existing") or {})
    changed = False

    for k in [k for k in entries.keys() if k.lower() in remove_lowers]:
        del entries[k]
        changed = True
    for k in [k for k in tweets_by_user.keys() if k.lower() in remove_lowers]:
        del tweets_by_user[k]
        changed = True
    for k in [k for k in was_existing_map.keys() if k.lower() in remove_lowers]:
        del was_existing_map[k]
        changed = True

    if not changed:
        return

    if not entries:
        try:
            os.unlink(pending_path)
        except OSError:
            pass
        return

    payload = dict(pending)
    payload["entries"] = entries
    payload["tweets"] = tweets_by_user
    payload["was_existing"] = was_existing_map
    tmp_path = f"{pending_path}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
    os.replace(tmp_path, pending_path)


def load_master_cache_file(cache_path, expected_gist_id):
    """
    バッチ内で共有する Master Gist 読み取りキャッシュファイルから (filename, data) を読み込む。
    未存在・破損・Gist ID 不一致時は None を返し、呼び出し元で通常フェッチへフォールバックする。
    """
    if not cache_path or not os.path.exists(cache_path):
        return None
    try:
        with open(cache_path, "r", encoding="utf-8") as f:
            payload = json.load(f)
    except Exception:
        return None
    if not isinstance(payload, dict):
        return None
    if str(payload.get("gist_id") or "") != str(expected_gist_id or ""):
        return None
    data = payload.get("data")
    if not is_master_gist_format(data):
        return None
    filename = payload.get("filename") or "data.json"
    return filename, data


def save_master_cache_file(cache_path, gist_id, filename, data):
    """Master Gist 読み取りキャッシュをアトミックに保存する"""
    if not cache_path or not is_master_gist_format(data):
        return False
    try:
        os.makedirs(os.path.dirname(os.path.abspath(cache_path)), exist_ok=True)
        tmp_path = f"{cache_path}.tmp.{os.getpid()}"
        payload = {
            "gist_id": gist_id,
            "filename": filename or "data.json",
            "data": data,
        }
        with open(tmp_path, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False)
        os.replace(tmp_path, cache_path)
        return True
    except Exception:
        return False


def flush_pending_master_updates(pending_path, master_gist_id=None, platform=None, master_cache_file=None):
    """
    保留ファイルに蓄積された Master Gist 更新差分を最新 Master Gist へマージし、
    1 回の PATCH で一括反映する。成功後に保留ファイルを削除して反映ユーザー数を返す。
    """
    pending = load_pending_master_updates(pending_path)
    if not pending:
        return 0

    target_gist_id = master_gist_id or pending.get("gist_id")
    if not target_gist_id:
        return 0
    if master_gist_id and pending.get("gist_id") and pending.get("gist_id") != master_gist_id:
        print(
            f"⚠️ Warning: Pending master file gist_id mismatch ({pending.get('gist_id')} != {master_gist_id}). Skipping flush.",
            file=sys.stderr,
        )
        return 0

    target_platform = normalize_platform(platform or pending.get("platform") or "x")
    entries = pending.get("entries") or {}
    tweets_by_user = pending.get("tweets") or {}
    was_existing_map = pending.get("was_existing") or {}
    if not entries:
        try:
            os.unlink(pending_path)
        except OSError:
            pass
        return 0

    latest_filename, latest_master_data = fetch_gist_data(target_gist_id)
    if not is_master_gist_format(latest_master_data):
        raise RuntimeError(f"Target {target_gist_id} is not a Master Gist.")

    latest_ug = latest_master_data.get("user_gists", {}) or {}
    latest_ug_lowers = {k.lower() for k in latest_ug.keys()}

    # 削除防御: 既存ユーザーだったアカウントが保留中にMaster Gistから削除されていたら復活させない
    eligible_users = set()
    skipped_deleted = 0
    for u_key in entries.keys():
        u_lower = u_key.lower()
        if was_existing_map.get(u_lower) is True and u_lower not in latest_ug_lowers:
            skipped_deleted += 1
            continue
        eligible_users.add(u_lower)

    if skipped_deleted:
        print(f"🛡️ Skipped {skipped_deleted} deleted user(s) during deferred Master Gist flush.")

    if not eligible_users:
        try:
            os.unlink(pending_path)
        except OSError:
            pass
        return 0

    synthetic_tweets = []
    for u_lower in eligible_users:
        t_list = tweets_by_user.get(u_lower) or []
        if isinstance(t_list, list):
            synthetic_tweets.extend(t_list)
        elif isinstance(t_list, dict):
            synthetic_tweets.append(t_list)

    synthetic_updated = {
        "user_screen_name": latest_master_data.get("user_screen_name", ""),
        "user_gists": entries,
        "tweets": synthetic_tweets,
    }
    merged = merge_master_gist_updates(
        latest_master_data,
        synthetic_updated,
        touched_users=eligible_users,
    )
    validation_base = {
        u: get_gist_id_from_entry(e)
        for u, e in latest_ug.items()
    }
    ok, err_msg = validate_master_gist_update(validation_base, merged, platform=target_platform)
    if not ok:
        raise RuntimeError(f"ABORTED deferred Master Gist flush: {err_msg}")

    write_master_gist_safely(
        target_gist_id,
        latest_filename or "data.json",
        merged,
        get_master_asset_path_for_platform(target_platform),
        touched_users=eligible_users,
        platform=target_platform,
    )
    if master_cache_file:
        save_master_cache_file(master_cache_file, target_gist_id, latest_filename or "data.json", merged)
    try:
        os.unlink(pending_path)
    except OSError:
        pass
    print(f"✅ Flushed {len(eligible_users)} deferred Master Gist update(s) in 1 PATCH.")
    return len(eligible_users)


def main():
    args = parse_args()
    platform = normalize_platform(getattr(args, "platform", "x"))
    if platform in ("instagram", "tiktok"):
        os.environ["PLATFORM"] = platform

    master_cache_file = getattr(args, "master_cache_file", None)
    if not isinstance(master_cache_file, str) or not master_cache_file.strip():
        master_cache_file = None

    flush_pending_path = getattr(args, "flush_pending_master", None)
    if isinstance(flush_pending_path, str) and flush_pending_path:
        flush_pending_master_updates(
            flush_pending_path,
            master_gist_id=args.gist_id,
            platform=platform,
            master_cache_file=master_cache_file,
        )
        sys.exit(0)

    if getattr(args, "mark_unavailable", False) is True:
        if not args.user:
            print("❌ Error: --mark-unavailable requires -u/--user.", file=sys.stderr)
            sys.exit(1)
        mark_user_unavailable(args.gist_id, args.user, platform=platform)
        sys.exit(0)

    skip_extract = bool(getattr(args, "skip_extract", False))
    if not args.user and not skip_extract:
        print("❌ Error: Target user ID (-u/--user) is required for append_to_gist.py.")
        print("💡 Hint: To automatically discover accounts from your timeline and expand Candidate gallery, run:")
        print("   ./scripts/run_expand_timeline_local.sh")
        sys.exit(1)

    used_master_cache = False
    cached_master = load_master_cache_file(master_cache_file, args.gist_id) if master_cache_file else None
    if cached_master is not None:
        gist_filename, full_data = cached_master
        used_master_cache = True
    else:
        gist_filename, full_data = fetch_gist_data(args.gist_id)
        if master_cache_file and is_master_gist_format(full_data):
            save_master_cache_file(master_cache_file, args.gist_id, gist_filename, full_data)

    if not is_master_gist_format(full_data):
        print(f"❌ Error: {args.gist_id} is not a Master Gist.")
        sys.exit(1)

    # skip_ids 作成（Instagram / TikTok 定期URLリフレッシュ判定含む）
    refresh_urls = False
    skip_ids_file = None
    prefetched_child_gists = {}
    prefetched_existing_tweets = None
    prefetched_user_entry = None
    if not skip_extract:
        if args.from_scratch:
            args.stop_on_existing = False
            skip_ids_file = write_skip_ids_file([])
            if args.user:
                _, prefetched_user_entry = find_user_gist_entry(full_data.get("user_gists", {}), args.user)
        elif args.user:
            canonical_user, user_entry = find_user_gist_entry(full_data.get("user_gists", {}), args.user)
            prefetched_user_entry = user_entry
            if should_skip_redundant_fetch_all(
                user_entry,
                fetch_all=getattr(args, "fetch_all", False) is True,
                classify_and_prune=getattr(args, "classify_and_prune", False) is True,
                from_scratch=args.from_scratch,
            ):
                print(
                    f"⏭️ Skipping @{args.user}: already full_fetched and --classify-and-prune is not enabled "
                    f"(no-op for --fetch-all; leaving queued if invoked from Slot 1)."
                )
                write_fetch_result(
                    args.user,
                    0,
                    status="skipped_already_full_fetched",
                    platform=platform,
                )
                sys.exit(0)
            ug_id = get_gist_id_from_entry(user_entry)
            if ug_id:
                p_filename, p_data = fetch_gist_data(ug_id)
                prefetched_child_gists[ug_id] = {
                    "filename": p_filename,
                    "data": p_data,
                    "is_modified": False,
                }
                existing = get_user_tweets(p_data, canonical_user)
                deleted_ids_set = {str(x) for x in (p_data.get("deleted_ids") or []) if x}
                prefetched_existing_tweets = (
                    [t for t in existing if str(t.get("id_str") or t.get("id") or "") not in deleted_ids_set]
                    if deleted_ids_set
                    else existing
                )
            else:
                existing = []
                prefetched_existing_tweets = []
            if args.platform == "instagram" and needs_instagram_url_refresh(existing, check_limit=args.num):
                print(f"🔄 [Instagram] Expiring signed CDN URLs detected for @{args.user}. Refreshing URLs in-place...")
                refresh_urls = True
                args.stop_on_existing = False
                skip_ids_file = write_skip_ids_file([])
            elif args.platform == "tiktok" and needs_tiktok_url_refresh(existing, check_limit=args.num):
                print(f"🔄 [TikTok] Expiring signed CDN URLs detected for @{args.user}. Refreshing URLs in-place...")
                refresh_urls = True
                args.stop_on_existing = False
                skip_ids_file = write_skip_ids_file([])
            else:
                if should_stop_on_existing_for_full_fetched(
                    user_entry,
                    fetch_all=getattr(args, "fetch_all", False) is True,
                    classify_and_prune=getattr(args, "classify_and_prune", False) is True,
                    from_scratch=args.from_scratch,
                    refresh_urls=refresh_urls,
                    has_existing_tweets=bool(existing),
                ):
                    args.stop_on_existing = True
                    print(
                        f"⚡ @{args.user} is already full_fetched: using --stop-on-existing "
                        f"to fetch only newer posts before full classify & prune."
                    )
                skip_ids_file = write_skip_ids_file(get_existing_ids_ordered(existing))
        else:
            skip_ids_file = write_skip_ids_file(
                get_existing_ids_ordered(full_data.get("tweets", []))
            )
    elif args.platform in ("instagram", "tiktok"):
        # タイムライン一括投入時は既存投稿の署名URLも最新にリフレッシュ
        refresh_urls = True

    # クロール開始前のマスターGistおよびキューの状態を記録（クロール中の削除検知用）
    user_lower = args.user.lower() if args.user else None
    initial_had_master_user = (
        any(k.lower() == user_lower for k in full_data.get("user_gists", {}).keys())
        if user_lower
        else False
    )
    skip_queue_check = getattr(args, "skip_queue_check", False) is True
    initial_queue_users = fetch_all_queue_users() if (user_lower and not skip_queue_check) else None
    initial_had_queue_user = (
        (user_lower in initial_queue_users)
        if initial_queue_users is not None
        else False
    )

    observed_pinned_ids = None
    observed_x_media_count = None
    if not skip_extract:
        try:
            run_extraction(args, skip_ids_file)
        finally:
            if skip_ids_file and os.path.exists(skip_ids_file):
                os.unlink(skip_ids_file)
        if args.user:
            observed_pinned_ids = read_observed_pinned_ids(platform, args.user)
            observed_x_media_count = read_observed_x_media_count(platform, args.user)

    new_tweets = parse_tweets_js(platform=platform) if platform in ("instagram", "tiktok") else parse_tweets_js()
    was_unavailable = (
        isinstance(prefetched_user_entry, dict)
        and bool(prefetched_user_entry.get("is_unavailable", False))
    )
    pin_would_change = False
    if args.user and observed_pinned_ids is not None and prefetched_existing_tweets is not None:
        _, pin_would_change = sync_pinned_flags(prefetched_existing_tweets, observed_pinned_ids)

    master_drift_detected = bool(
        args.user
        and prefetched_existing_tweets
        and detect_master_child_drift(full_data, args.user, prefetched_existing_tweets)
    )
    if master_drift_detected and not new_tweets and not args.from_scratch:
        print(
            f"🔧 Detected Master Gist drift for @{args.user} "
            f"(stale thumbnail or last_media_updated_at). Syncing from child Gist..."
        )

    fetch_all_mode = getattr(args, "fetch_all", False) is True
    classify_and_prune_mode = getattr(args, "classify_and_prune", False) is True

    # 0件保存時は、事前取得済みの既存データと照合してピン変更・取得不可解除・Masterズレ修復・全件取得マーク・全件分類のいずれも行わないなら即座に終了
    needs_classify_existing = bool(
        args.user
        and fetch_all_mode
        and classify_and_prune_mode
        and not (isinstance(prefetched_user_entry, dict) and prefetched_user_entry.get("is_candidate"))
    )
    needs_mark_full_fetched = bool(
        args.user
        and fetch_all_mode
        and prefetched_existing_tweets
        and not (
            isinstance(prefetched_user_entry, dict)
            and (
                prefetched_user_entry.get("full_fetched")
                or prefetched_user_entry.get("full_classified")
            )
        )
    )
    if not new_tweets and not args.from_scratch:
        if not args.user or (
            not pin_would_change
            and not was_unavailable
            and not master_drift_detected
            and not needs_classify_existing
            and not needs_mark_full_fetched
        ):
            print("✅ No new tweets.")
            write_fetch_result(args.user, 0, status="no_new_tweets")
            sys.exit(0)

    observed_pinned_map = (
        {args.user.lower(): observed_pinned_ids}
        if (args.user and (observed_pinned_ids is not None or was_unavailable or master_drift_detected))
        else None
    )

    # --- 防御策: 保存直前の最新マスターGist再フェッチと削除検知 ---
    # skip_extract 時、およびバッチキャッシュ＋遅延フラッシュ併用時は、
    # フラッシュ時に最新 Master Gist を再取得して削除防御・マージするためここでの重複ダウンロードを避ける
    pending_master_file_arg = getattr(args, "pending_master_file", None)
    use_cached_for_pending = bool(
        used_master_cache
        and isinstance(pending_master_file_arg, str)
        and pending_master_file_arg
    )
    if skip_extract or use_cached_for_pending:
        fresh_master_data = full_data
    else:
        gist_filename, fresh_master_data = fetch_gist_data(args.gist_id)
        if not is_master_gist_format(fresh_master_data):
            print(f"❌ Error: {args.gist_id} is not a Master Gist.")
            sys.exit(1)

    if user_lower:
        # 1. 抽出前にマスターGistにいたが、抽出完了時に削除されていたケースの検知
        fresh_has_master_user = any(k.lower() == user_lower for k in fresh_master_data.get("user_gists", {}).keys())
        if initial_had_master_user and not fresh_has_master_user:
            print(f"⚠️ User @{args.user} was removed from Master Gist during crawl. Aborting append to prevent zombie resurrection.")
            write_fetch_result(args.user, 0, status="cancelled_user_deleted")
            sys.exit(0)

        # 2. キューからの削除検知
        # 抽出開始時にキューに存在していたが、抽出完了時に両スロットのキューから削除されていたケース
        if initial_had_queue_user:
            fresh_queue_users = fetch_all_queue_users()
            if fresh_queue_users is not None and user_lower not in fresh_queue_users:
                print(f"⚠️ User @{args.user} was removed from Fetch Queue during crawl. Aborting append to prevent zombie resurrection.")
                write_fetch_result(args.user, 0, status="cancelled_user_deleted")
                sys.exit(0)

    # 所属 Gist ID・最終メディア更新日時・最新サムネイルツイートの変化を検知するため更新前の状態を記録
    initial_user_gists = {
        u: get_gist_id_from_entry(e)
        for u, e in fresh_master_data.get("user_gists", {}).items()
    }
    initial_media_updated_at = {
        u: (int(e.get("last_media_updated_at", 0) or 0) if isinstance(e, dict) else 0)
        for u, e in fresh_master_data.get("user_gists", {}).items()
    }
    initial_unavailable_map = {
        u: (bool(e.get("is_unavailable", False)) if isinstance(e, dict) else False)
        for u, e in fresh_master_data.get("user_gists", {}).items()
    }
    initial_full_fetched_users = {
        u.lower()
        for u, e in fresh_master_data.get("user_gists", {}).items()
        if isinstance(e, dict) and bool(e.get("full_fetched", False))
    }
    initial_full_classified_users = {
        u.lower()
        for u, e in fresh_master_data.get("user_gists", {}).items()
        if isinstance(e, dict) and bool(e.get("full_classified", False))
    }
    initial_cats_map = {
        u.lower(): (
            list(e.get("cats") or []),
            dict(e.get("cat_thumbs") or {}) if isinstance(e.get("cat_thumbs"), dict) else {},
            e.get("post_count"),
            e.get("media_count"),
        )
        for u, e in fresh_master_data.get("user_gists", {}).items()
        if isinstance(e, dict)
    }
    initial_master_tweets = list(fresh_master_data.get("tweets", []))

    observed_x_media_map = (
        {args.user.lower(): observed_x_media_count}
        if (args.user and observed_x_media_count is not None)
        else None
    )

    deferred_child_updates = {}
    final_output = process_multi_user_append(
        fresh_master_data,
        new_tweets,
        args.promote_gist_id,
        from_scratch=args.from_scratch,
        is_candidate=args.is_candidate,
        refresh_urls=refresh_urls,
        initial_gist_cache=prefetched_child_gists,
        observed_pinned_ids_by_user=observed_pinned_map,
        observed_x_media_counts_by_user=observed_x_media_map,
        deferred_child_updates=deferred_child_updates,
        classify_and_prune=classify_and_prune_mode,
        fetch_all=fetch_all_mode,
        platform=platform,
        force_users={args.user} if (needs_classify_existing or needs_mark_full_fetched) else None,
    )
    output_file = get_master_asset_path_for_platform(platform)

    # 所属 Gist ID・最終メディア更新日時・is_unavailable・分類メタデータ・対象ユーザーの最新ツイートに変化がある場合に MASTER_GIST を更新
    gists_changed = has_user_gists_id_changed(initial_user_gists, final_output.get("user_gists", {}))
    media_updated_changed = has_last_media_updated_changed(initial_media_updated_at, final_output.get("user_gists", {}))
    unavailable_changed = has_unavailable_changed(initial_unavailable_map, final_output.get("user_gists", {}))
    final_ug_dict = final_output.get("user_gists", {}) if isinstance(final_output, dict) else {}
    final_full_fetched_users = {
        u.lower()
        for u, e in final_ug_dict.items()
        if isinstance(e, dict) and bool(e.get("full_fetched", False))
    }
    final_full_classified_users = {
        u.lower()
        for u, e in final_ug_dict.items()
        if isinstance(e, dict) and bool(e.get("full_classified", False))
    }
    final_cats_map = {
        u.lower(): (
            list(e.get("cats") or []),
            dict(e.get("cat_thumbs") or {}) if isinstance(e.get("cat_thumbs"), dict) else {},
            e.get("post_count"),
            e.get("media_count"),
        )
        for u, e in final_ug_dict.items()
        if isinstance(e, dict)
    }
    classify_meta_changed = bool(final_ug_dict) and (
        final_full_fetched_users != initial_full_fetched_users
        or final_full_classified_users != initial_full_classified_users
        or (classify_and_prune_mode and final_cats_map != initial_cats_map)
    )
    if args.user:
        tweets_changed = has_master_tweets_changed(initial_master_tweets, final_output.get("tweets", []), args.user)
    else:
        tweets_changed = (final_output.get("tweets", []) != initial_master_tweets)

    if (
        gists_changed
        or tweets_changed
        or media_updated_changed
        or unavailable_changed
        or classify_meta_changed
        or deferred_child_updates
    ):
        touched_users = set()
        if args.user:
            touched_users.add(args.user.strip().lstrip("@").lower())
        for t in new_tweets:
            u = (t.get("username") or "").strip().lstrip("@").lower()
            if u:
                touched_users.add(u)

        pending_master_file = getattr(args, "pending_master_file", None)
        if (
            isinstance(pending_master_file, str)
            and pending_master_file
            and touched_users
            and not deferred_child_updates
        ):
            total_pending = record_pending_master_updates(
                pending_master_file,
                args.gist_id,
                platform,
                final_output,
                touched_users,
                existing_users_before=initial_user_gists.keys(),
            )
            if master_cache_file:
                save_master_cache_file(master_cache_file, args.gist_id, gist_filename, final_output)
            print(f"📝 Queued Master Gist update for batch flush (pending={total_pending}).")
        else:
            # 子 Gist 更新中に他プロセス (classify_media.py 等) が Master Gist を更新した可能性に備え、
            # 書き込み直前に最新 Master Gist を再取得して対象ユーザー差分だけをマージする
            validation_base = initial_user_gists
            latest_filename, latest_master_data = fetch_gist_data(args.gist_id)
            if is_master_gist_format(latest_master_data):
                if user_lower and initial_had_master_user:
                    latest_has_user = any(
                        k.lower() == user_lower
                        for k in latest_master_data.get("user_gists", {}).keys()
                    )
                    if not latest_has_user:
                        print(f"⚠️ User @{args.user} was removed from Master Gist before final commit. Aborting Master Gist update.")
                        write_fetch_result(args.user, 0, status="cancelled_user_deleted")
                        sys.exit(0)
                final_output = merge_master_gist_updates(
                    latest_master_data,
                    final_output,
                    touched_users=touched_users or None,
                )
                if latest_filename:
                    gist_filename = latest_filename
                validation_base = {
                    u: get_gist_id_from_entry(e)
                    for u, e in latest_master_data.get("user_gists", {}).items()
                }

            ok, err_msg = validate_master_gist_update(validation_base, final_output, platform=platform)
            if not ok:
                print(f"🚨 ABORTED Master Gist update: {err_msg}", file=sys.stderr)
                sys.exit(1)
            reason = (
                "User Gist ID changed"
                if gists_changed
                else (
                    f"Cleared unavailable flag for @{args.user}"
                    if unavailable_changed and args.user and not tweets_changed and not media_updated_changed
                    else (
                        f"Latest thumbnail updated for @{args.user}"
                        if tweets_changed and args.user
                        else (
                            f"Media timestamp updated for @{args.user}"
                            if media_updated_changed and args.user
                            else "Timeline batch posts updated"
                        )
                    )
                )
            )
            write_master_gist_safely(
                args.gist_id,
                gist_filename,
                final_output,
                output_file,
                touched_users=touched_users or None,
                platform=platform,
            )
            if master_cache_file:
                save_master_cache_file(master_cache_file, args.gist_id, gist_filename, final_output)
            print(f"✅ Master Gist updated! ({reason})")
            if isinstance(pending_master_file, str) and pending_master_file and touched_users:
                remove_users_from_pending_master_file(pending_master_file, touched_users)
            if deferred_child_updates:
                # Master Gist が新 Gist ID を指してから移行元の旧共有 Gist からユーザーを除去する
                flush_child_gist_updates(deferred_child_updates)
    else:
        print(f"ℹ️ User Gist ID and latest thumbnail unchanged. Skipped Master Gist update.")

    write_fetch_result(
        args.user or f"{platform}_batch",
        len(new_tweets),
        status="success" if new_tweets else "no_new_tweets",
    )

if __name__ == "__main__":
    try:
        main()
    except RuntimeError as e:
        if is_github_auth_error(str(e)):
            print(
                f"🚨 GitHub API authentication failed (HTTP 401 / Bad credentials): {e}\n"
                "   Check GH_TOKEN / GITHUB_TOKEN in .env or shell environment (`gh auth status`).",
                file=sys.stderr,
            )
            sys.exit(GITHUB_AUTH_EXIT_CODE)
        raise
