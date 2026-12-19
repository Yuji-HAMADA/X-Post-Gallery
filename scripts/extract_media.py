import asyncio
import json
import os
import random
import re
import signal
import sys
import time
import argparse
from datetime import datetime, timezone, timedelta
from urllib.parse import urlsplit, urlunsplit, parse_qs, urlencode
from playwright.async_api import async_playwright

_SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from shared_browser import (
    DEFAULT_X_USER_AGENT,
    LIGHTWEIGHT_CHROMIUM_ARGS,
    connect_shared_cdp_context,
    enable_native_cdp_resource_blocking,
)
from adaptive_cooldown import (
    normalize_x_endpoint_name,
    update_x_rate_limit_state,
)

# 非TTY（リダイレクト・パイプ・サブプロセス）実行時でも進捗ログを即時出力する
if hasattr(sys.stdout, "reconfigure"):
    try:
        sys.stdout.reconfigure(line_buffering=True)
    except Exception:
        pass

# --- 設定・定数 ---
DATA_DIR = "data"
OUTPUT_FILE = os.path.join(DATA_DIR, "tweets.js")
AUTH_PATH = os.path.join(DATA_DIR, "auth.json")
RESULT_FILE = os.path.join(DATA_DIR, ".last_fetch_result.json")
RESUME_DIR = os.path.join(DATA_DIR, "resume")
RESUME_TTL_SECONDS = 24 * 3600  # 再開データの有効期限（24時間）
JST = timezone(timedelta(hours=9))

BLOCKED_RESOURCE_TYPES = frozenset({"image", "media", "font"})

CORE_X_RATE_LIMIT_ENDPOINTS = (
    "/usertweets",
    "/usertweetsandreplies",
    "/useroriginalstimeline",
    "/usermedia",
    "/userbyscreenname",
    "/tweetdetail",
    "/hometimeline",
    "/homelatesttimeline",
    "/searchtimeline",
)

IGNORED_X_REST_RATE_LIMIT_TOKENS = (
    "badge_count",
    "notifications/",
    "dm/",
    "onboarding/",
    "fleets/",
    "live_pipeline",
)


def is_core_x_rate_limit_url(url):
    """ツイート・プロフィール取得に必須の X API エンドポイントか判定する（ViewerBadgeCounts 等の周辺APIは除外）"""
    res_url = (url or "").split("?", 1)[0].lower()
    if not any(d in res_url for d in ("api.twitter.com", "api.x.com", "x.com/i/api/", "twitter.com/i/api/")):
        return False
    if "/i/api/graphql/" in res_url:
        return any(res_url.endswith(ep) for ep in CORE_X_RATE_LIMIT_ENDPOINTS)
    if any(tok in res_url for tok in IGNORED_X_REST_RATE_LIMIT_TOKENS):
        return False
    return True

def to_jst_timestamp(ts_str):
    """タイムスタンプ文字列（ISO-8601 または Twitter RFC 2822 形式）を東京ローカルタイム（JST: YYYY-MM-DD HH:mm:ss JST）に変換"""
    if not ts_str:
        return ts_str
    cleaned = ts_str.strip()
    if cleaned.endswith("JST"):
        return cleaned
    try:
        dt = datetime.fromisoformat(cleaned.replace("Z", "+00:00"))
        return dt.astimezone(JST).strftime("%Y-%m-%d %H:%M:%S JST")
    except Exception:
        pass
    try:
        dt = datetime.strptime(cleaned, "%a %b %d %H:%M:%S %z %Y")
        return dt.astimezone(JST).strftime("%Y-%m-%d %H:%M:%S JST")
    except Exception:
        return ts_str


async def enable_fast_resource_blocking(context):
    """帯域・CPU・RAM削減のため、画像・動画・フォント実バイナリのDLを遮断する"""
    async def _route_handler(route):
        try:
            if route.request.resource_type in BLOCKED_RESOURCE_TYPES:
                await route.abort()
            else:
                await route.continue_()
        except Exception:
            pass

    await context.route("**/*", _route_handler)

def write_crawl_result(user, tweets_saved, status="ok", pinned_ids=None, x_media_count=None):
    """クローラーの取得結果（保存ツイート数・観測した固定ツイートID・X側総メディア投稿数等）をメタデータファイルに書き出す"""
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        payload = {
            "user": user,
            "tweets_saved": tweets_saved,
            "status": status,
            "timestamp": int(time.time()),
        }
        if pinned_ids is not None:
            payload["pinned_ids"] = [str(pid) for pid in pinned_ids if pid]
        if isinstance(x_media_count, int) and x_media_count >= 0:
            payload["x_media_count"] = x_media_count
        with open(RESULT_FILE, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
    except Exception as e:
        print(f"⚠️ Warning: Failed to write crawl result: {e}", file=sys.stderr)

def write_tweets_output(tweets):
    """取得したツイート配列を window.YTD.tweets.part0 形式で書き出す"""
    os.makedirs(DATA_DIR, exist_ok=True)
    with open(OUTPUT_FILE, 'w', encoding='utf-8') as f:
        f.write("window.YTD.tweets.part0 = ")
        # 空リスト [] でも書き込むことで、Flutter側のエラーを防ぐ
        json.dump(tweets if tweets else [], f, ensure_ascii=False, indent=2)

# --- 再開（Resume）チェックポイント & GraphQL カーソル処理 ---

def get_resume_file_path(user):
    """ユーザーごとの再開状態ファイルパスを返す"""
    safe_user = re.sub(r'[^a-z0-9_.-]', '_', (user or "").strip().lower()).lstrip('.') or "unknown"
    return os.path.join(RESUME_DIR, f"{safe_user}.json")

def save_resume_state(user, tweets, seen_ids, cursor=None, target_num=None):
    """レート制限等で中断した際の取得済みデータ・カーソルをアトミックに保存する"""
    if not user:
        return
    if not tweets and not cursor:
        return
    try:
        os.makedirs(RESUME_DIR, exist_ok=True)
        path = get_resume_file_path(user)
        tmp_path = f"{path}.tmp.{os.getpid()}"
        payload = {
            "user": user,
            "target_num": target_num,
            "tweets": list(tweets),
            "seen_ids": sorted(str(x) for x in seen_ids if x),
            "cursor": cursor,
            "saved_at": int(time.time()),
        }
        with open(tmp_path, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
        os.replace(tmp_path, path)
    except Exception as e:
        print(f"⚠️ Warning: Failed to save resume state: {e}", file=sys.stderr)

def load_resume_state(user, ttl_seconds=RESUME_TTL_SECONDS, now=None):
    """有効な再開状態ファイルが存在すれば読み込む（期限切れ・破損時は破棄して None）"""
    if not user:
        return None
    path = get_resume_file_path(user)
    if not os.path.exists(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            state = json.load(f)
        if not isinstance(state, dict):
            clear_resume_state(user)
            return None
        if str(state.get("user", "")).lower() != user.lower():
            return None
        saved_at = state.get("saved_at")
        current_time = time.time() if now is None else now
        if ttl_seconds is not None and saved_at is not None:
            if (current_time - float(saved_at)) > ttl_seconds:
                clear_resume_state(user)
                return None
        tweets = state.get("tweets")
        if not isinstance(tweets, list):
            clear_resume_state(user)
            return None
        return {
            "user": state.get("user", user),
            "target_num": state.get("target_num"),
            "tweets": tweets,
            "seen_ids": state.get("seen_ids") if isinstance(state.get("seen_ids"), list) else [],
            "cursor": state.get("cursor") if isinstance(state.get("cursor"), str) and state.get("cursor") else None,
            "saved_at": saved_at,
        }
    except Exception:
        clear_resume_state(user)
        return None

def clear_resume_state(user):
    """再開状態ファイルを削除する"""
    if not user:
        return
    path = get_resume_file_path(user)
    try:
        if os.path.exists(path):
            os.unlink(path)
    except Exception as e:
        print(f"⚠️ Warning: Failed to clear resume state: {e}", file=sys.stderr)

def apply_resume_state(resume_state, skip_ids):
    """再開状態から (restored_tweets, resumed_ids, resume_cursor) を復元する"""
    if not resume_state:
        return [], set(), None

    restored_tweets = []
    restored_tweet_ids = set()
    resumed_ids = {str(x) for x in resume_state.get("seen_ids", []) if x}

    for item in resume_state.get("tweets", []):
        if not isinstance(item, dict):
            continue
        tid = str(item.get("tweet", {}).get("id_str") or item.get("id_str") or "")
        if not tid:
            continue
        resumed_ids.add(tid)
        if tid in skip_ids or tid in restored_tweet_ids:
            continue
        restored_tweet_ids.add(tid)
        restored_tweets.append(item)

    resume_cursor = resume_state.get("cursor")
    return restored_tweets, resumed_ids, resume_cursor

USER_TIMELINE_GRAPHQL_ENDPOINTS = ("/UserTweets", "/UserOriginalsTimeline")


def is_user_by_screen_name_graphql_url(url):
    """X のプロフィールメタデータ GraphQL (UserByScreenName) かどうかを判定する"""
    if not url or "/i/api/graphql/" not in url:
        return False
    base = url.split("?", 1)[0]
    return base.endswith("/UserByScreenName")


def extract_x_media_count_from_user_payload(payload, expected_user=None):
    """
    UserByScreenName GraphQL 応答から X 側の総メディア付きポスト数を抽出する。
    新スキーマ (tweet_counts.media_tweets) と旧スキーマ (legacy.media_count) の両方に対応。
    """
    if not isinstance(payload, dict):
        return None
    user_res = (payload.get("data") or {}).get("user", {}).get("result")
    if not isinstance(user_res, dict):
        return None
    if expected_user:
        screen_name = (
            (user_res.get("core") or {}).get("screen_name")
            or (user_res.get("legacy") or {}).get("screen_name")
        )
        if screen_name and str(screen_name).strip().lower() != str(expected_user).strip().lstrip("@").lower():
            return None
    tweet_counts = user_res.get("tweet_counts")
    raw_val = None
    if isinstance(tweet_counts, dict) and tweet_counts.get("media_tweets") is not None:
        raw_val = tweet_counts.get("media_tweets")
    else:
        legacy = user_res.get("legacy")
        if isinstance(legacy, dict) and legacy.get("media_count") is not None:
            raw_val = legacy.get("media_count")
    if raw_val is None:
        return None
    try:
        val = int(raw_val)
        return val if val >= 0 else None
    except (TypeError, ValueError):
        return None

def is_user_tweets_graphql_url(url):
    """X のプロフィール投稿 GraphQL エンドポイント (UserTweets / UserOriginalsTimeline) かどうかを判定する"""
    if not url:
        return False
    try:
        parsed = urlsplit(url)
        path = parsed.path.rstrip("/")
        return "/i/api/graphql/" in path and any(path.endswith(ep) for ep in USER_TIMELINE_GRAPHQL_ENDPOINTS)
    except Exception:
        return False

def extract_cursor_from_graphql_url(url):
    """GraphQL リクエスト URL の variables パラメータから cursor 値を抽出する"""
    try:
        qs = parse_qs(urlsplit(url).query, keep_blank_values=True)
        raw_vars = qs.get("variables", [None])[0]
        if not raw_vars:
            return None
        variables = json.loads(raw_vars)
        cursor = variables.get("cursor")
        return str(cursor) if cursor else None
    except Exception:
        return None

def inject_cursor_into_graphql_url(url, cursor):
    """初期 UserTweets GraphQL リクエスト URL の variables に再開用 cursor を注入する"""
    if not url or not cursor:
        return None
    try:
        parsed = urlsplit(url)
        qs = parse_qs(parsed.query, keep_blank_values=True)
        raw_vars = qs.get("variables", [None])[0]
        if not raw_vars:
            return None
        variables = json.loads(raw_vars)
        if not isinstance(variables, dict):
            return None
        # 既に cursor を含む後続ページリクエストは変更しない
        if variables.get("cursor"):
            return None
        variables["cursor"] = cursor
        qs["variables"] = [json.dumps(variables, separators=(",", ":"))]
        new_query = urlencode(qs, doseq=True)
        return urlunsplit((parsed.scheme, parsed.netloc, parsed.path, new_query, parsed.fragment))
    except Exception:
        return None

def extract_user_tweets_page_info(payload):
    """UserTweets GraphQL レスポンスから (tweet_ids, bottom_cursor) を抽出する"""
    if not isinstance(payload, dict):
        return [], None

    user_result = payload.get("data", {}).get("user", {}).get("result", {})
    if not isinstance(user_result, dict):
        return [], None
    timeline_obj = (
        user_result.get("timeline_v2", {}).get("timeline")
        or user_result.get("timeline", {}).get("timeline")
        or {}
    )
    instructions = timeline_obj.get("instructions", [])
    if not isinstance(instructions, list):
        return [], None

    tweet_ids = []
    bottom_cursor = None

    for inst in instructions:
        if not isinstance(inst, dict) or inst.get("type") != "TimelineAddEntries":
            continue
        entries = inst.get("entries", [])
        if not isinstance(entries, list):
            continue
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            entry_id = str(entry.get("entryId", ""))
            content = entry.get("content", {})
            if not isinstance(content, dict):
                continue

            if content.get("cursorType") == "Bottom" and content.get("value"):
                bottom_cursor = str(content["value"])
                continue

            # プロモーション投稿は除外
            if entry_id.startswith("promoted-tweet-") or content.get("itemContent", {}).get("promotedMetadata"):
                continue

            if entry_id.startswith("tweet-"):
                tid = entry_id[len("tweet-"):]
                if tid.isdigit():
                    tweet_ids.append(tid)
                    continue

            tweet_res = content.get("itemContent", {}).get("tweet_results", {}).get("result", {})
            if isinstance(tweet_res, dict):
                rest_id = tweet_res.get("rest_id") or tweet_res.get("tweet", {}).get("rest_id")
                if rest_id and str(rest_id).isdigit():
                    tweet_ids.append(str(rest_id))
                    continue

            # スレッドモジュール（TimelineTimelineModule）内のツイートも収集
            items = content.get("items")
            if isinstance(items, list):
                for sub in items:
                    if not isinstance(sub, dict):
                        continue
                    sub_res = sub.get("item", {}).get("itemContent", {}).get("tweet_results", {}).get("result", {})
                    if isinstance(sub_res, dict):
                        rest_id = sub_res.get("rest_id") or sub_res.get("tweet", {}).get("rest_id")
                        if rest_id and str(rest_id).isdigit():
                            tweet_ids.append(str(rest_id))

    return tweet_ids, bottom_cursor

def _build_archive_item_from_graphql_result(tweet_res, is_pinned=False, fallback_user=""):
    """
    UserTweets / UserOriginalsTimeline の tweet_results.result から
    (tid, is_pinned, archive_item_or_None) を構築する。
    リポスト・プロモーションは None を返す。動画MP4 URLも GraphQL JSON から直接抽出する。
    """
    if not isinstance(tweet_res, dict):
        return None
    if tweet_res.get("__typename") == "TweetWithVisibilityResults" and isinstance(tweet_res.get("tweet"), dict):
        tweet_res = tweet_res["tweet"]

    legacy = tweet_res.get("legacy")
    if not isinstance(legacy, dict):
        return None

    # リポストは除外（post_only 固定仕様）
    if legacy.get("retweeted_status_result") or legacy.get("retweeted_status_id_str"):
        return None

    tid = str(tweet_res.get("rest_id") or legacy.get("id_str") or "")
    if not tid or not tid.isdigit():
        return None

    user_res = tweet_res.get("core", {}).get("user_results", {}).get("result", {})
    origin_user = (
        (user_res.get("core", {}).get("screen_name") if isinstance(user_res, dict) else None)
        or (user_res.get("legacy", {}).get("screen_name") if isinstance(user_res, dict) else None)
        or fallback_user
        or "unknown"
    )
    raw_text = legacy.get("full_text") or ""
    created_at = to_jst_timestamp(legacy.get("created_at") or "")

    raw_media = (
        legacy.get("extended_entities", {}).get("media")
        or legacy.get("entities", {}).get("media")
        or []
    )
    media_urls = []
    vid_index = 0
    for m in raw_media:
        if not isinstance(m, dict):
            continue
        m_type = m.get("type")
        if m_type == "photo":
            src = m.get("media_url_https") or ""
            if not src or "name=120x120" in src or "name=240x240" in src:
                continue
            src = src.split("&name=")[0]
            media_urls.append({
                "media_url_https": src,
                "type": "photo",
                "expanded_url": m.get("expanded_url") or f"https://x.com/{origin_user}/status/{tid}/photo/1",
            })
        elif m_type in ("video", "animated_gif"):
            variants = m.get("video_info", {}).get("variants", [])
            mp4_variants = [
                v for v in variants
                if isinstance(v, dict) and (v.get("content_type") == "video/mp4" or v.get("type") == "video/mp4")
            ]
            if mp4_variants:
                best_mp4 = max(
                    mp4_variants,
                    key=lambda x: int(x.get("bitrate", 0) if x.get("bitrate") is not None else 0),
                )
                best_url = best_mp4.get("url") or best_mp4.get("src")
                if best_url:
                    vid_index += 1
                    media_urls.append({
                        "media_url_https": (m.get("media_url_https") or "").split("&name=")[0],
                        "type": "video",
                        "video_info": {
                            "variants": [{
                                "url": best_url,
                                "content_type": "video/mp4",
                                "bitrate": best_mp4.get("bitrate", 0),
                            }]
                        },
                        "expanded_url": m.get("expanded_url") or f"https://x.com/{origin_user}/status/{tid}/video/{vid_index}",
                    })

    if not media_urls:
        return (tid, is_pinned, None)

    archive_item = {
        "tweet": {
            "id_str": tid,
            "full_text": f"@{origin_user}: {raw_text}",
            "created_at": created_at,
            "entities": {"media": media_urls},
            "extended_entities": {"media": media_urls},
        },
        "is_pinned": is_pinned,
    }
    return (tid, is_pinned, archive_item)


def extract_tweets_from_graphql_payload(payload, fallback_user=""):
    """
    UserTweets / UserOriginalsTimeline レスポンスから
    (records: list[(tid, is_pinned, archive_item_or_None)], tweet_ids: list[str], bottom_cursor: str|None)
    を一括抽出する（DOM評価・Syndication API 呼び出し不要）。
    """
    if not isinstance(payload, dict):
        return [], [], None

    user_result = payload.get("data", {}).get("user", {}).get("result", {})
    if not isinstance(user_result, dict):
        return [], [], None
    timeline_obj = (
        user_result.get("timeline_v2", {}).get("timeline")
        or user_result.get("timeline", {}).get("timeline")
        or {}
    )
    instructions = timeline_obj.get("instructions", [])
    if not isinstance(instructions, list):
        return [], [], None

    records = []
    tweet_ids = []
    bottom_cursor = None

    for inst in instructions:
        if not isinstance(inst, dict):
            continue
        inst_type = inst.get("type")

        # 1. 固定ツイート (TimelinePinEntry)
        if inst_type == "TimelinePinEntry":
            entry = inst.get("entry")
            if isinstance(entry, dict):
                content = entry.get("content", {})
                if isinstance(content, dict) and not content.get("itemContent", {}).get("promotedMetadata"):
                    tr = content.get("itemContent", {}).get("tweet_results", {}).get("result", {})
                    rec = _build_archive_item_from_graphql_result(tr, is_pinned=True, fallback_user=fallback_user)
                    if rec:
                        records.append(rec)
            continue

        if inst_type == "TimelineReplaceEntry":
            entry = inst.get("entry")
            if isinstance(entry, dict):
                content = entry.get("content", {})
                if isinstance(content, dict) and content.get("cursorType") == "Bottom" and content.get("value"):
                    bottom_cursor = str(content["value"])
            continue

        if inst_type != "TimelineAddEntries":
            continue

        entries = inst.get("entries", [])
        if not isinstance(entries, list):
            continue
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            entry_id = str(entry.get("entryId", ""))
            content = entry.get("content", {})
            if not isinstance(content, dict):
                continue

            if content.get("cursorType") == "Bottom" and content.get("value"):
                bottom_cursor = str(content["value"])
                continue

            # プロモーション投稿は除外
            if entry_id.startswith("promoted-tweet-") or content.get("itemContent", {}).get("promotedMetadata"):
                continue

            # 通常ツイート
            tr = content.get("itemContent", {}).get("tweet_results", {}).get("result")
            if isinstance(tr, dict):
                rec = _build_archive_item_from_graphql_result(tr, is_pinned=False, fallback_user=fallback_user)
                if rec:
                    records.append(rec)
                    tweet_ids.append(rec[0])
                continue

            # entryId フォールバック（モック等の最小ペイロード向け）
            if entry_id.startswith("tweet-"):
                tid = entry_id[len("tweet-"):]
                if tid.isdigit():
                    tweet_ids.append(tid)
                    continue

            # スレッドモジュール（TimelineTimelineModule）内のツイート
            items = content.get("items")
            if isinstance(items, list):
                for sub in items:
                    if not isinstance(sub, dict):
                        continue
                    sub_ic = sub.get("item", {}).get("itemContent", {})
                    if not isinstance(sub_ic, dict) or sub_ic.get("promotedMetadata"):
                        continue
                    sub_res = sub_ic.get("tweet_results", {}).get("result")
                    if isinstance(sub_res, dict):
                        rec = _build_archive_item_from_graphql_result(sub_res, is_pinned=False, fallback_user=fallback_user)
                        if rec:
                            records.append(rec)
                            tweet_ids.append(rec[0])
                        else:
                            rest_id = sub_res.get("rest_id") or sub_res.get("tweet", {}).get("rest_id")
                            if rest_id and str(rest_id).isdigit():
                                tweet_ids.append(str(rest_id))

    return records, tweet_ids, bottom_cursor


def select_resume_cursor(last_non_pinned_id, tweet_page_cursor, fallback_cursor=None):
    """中断直前の非固定ツイートが含まれていたページの要求カーソルを選択する（取りこぼし防止）"""
    if last_non_pinned_id and last_non_pinned_id in tweet_page_cursor:
        return tweet_page_cursor[last_non_pinned_id]
    return fallback_cursor

MAX_FETCH_ALL_TWEETS = 20000


def effective_target_limit(target_num):
    """実効取得件数上限を返す（target_num <= 0 の全件取得でも保存上限 MAX_FETCH_ALL_TWEETS で停止）。"""
    return target_num if target_num > 0 else MAX_FETCH_ALL_TWEETS


def has_reached_target(collected_count, target_num):
    """取得件数が上限に達したか判定する（target_num <= 0 は全件取得上限 MAX_FETCH_ALL_TWEETS を適用）。"""
    return collected_count >= effective_target_limit(target_num)


def format_target_num(target_num):
    return "all" if target_num <= 0 else str(target_num)


def next_no_new_scrolls(
    current_no_new_scrolls,
    *,
    added_new_count,
    saw_resumed=False,
    saw_skipped_known=False,
    stop_on_existing=False,
):
    """
    新規メディア追加・再開済み範囲通過・スキップモードでの既知投稿通過中は
    連続空振りスクロールカウンタをリセットする。
    """
    if added_new_count > 0 or saw_resumed or (not stop_on_existing and saw_skipped_known):
        return 0
    return current_no_new_scrolls + 1


def parse_args():
    parser = argparse.ArgumentParser()
    parser.add_argument("-n", "--num", type=int, default=500)
    parser.add_argument("-u", "--user", type=str, required=True, help="Target user ID")
    parser.add_argument("--mode", type=str, default="post_only", help="(deprecated, ignored: always post_only)")
    parser.add_argument("--skip-ids-file", type=str, default=None, help="File with IDs to skip (one per line)")
    parser.add_argument("--stop-on-existing", action="store_true", help="Stop when hitting a known ID (for user-specific append)")
    parser.add_argument("--max-no-new-scrolls", type=int, default=40, help="Safety guard: maximum consecutive scrolls without new media (default: 40)")
    parser.add_argument("--max-runtime", type=int, default=7200, help="Safety guard: maximum execution runtime in seconds (default: 7200)")
    parser.add_argument("--no-resume", action="store_true", help="Ignore saved resume checkpoint and start from scratch")
    parser.add_argument(
        "--min-page-interval",
        type=float,
        default=1.6,
        help="Minimum interval (seconds) between GraphQL timeline page fetches for rate-limit pacing (default: 1.6, 0=disable)",
    )
    parser.add_argument(
        "--cdp-url",
        type=str,
        default=os.environ.get("CRAWLER_CDP_URL") or None,
        help="Optional CDP WebSocket/HTTP URL of an existing shared Chromium instance to reuse",
    )
    return parser.parse_args()

def build_url(user):
    return f"https://x.com/{user}"

def parse_syndication_video(data, origin_user, origin_status_id):
    """Syndication API のレスポンス (data) から動画メディアオブジェクトのリストを抽出する"""
    extracted = []
    
    # 1. mediaDetails (公式API同等の詳細構造: bitrate情報付き) を優先
    media_details = data.get('mediaDetails', []) if isinstance(data, dict) else []
    for md in media_details:
        if md.get('type') == 'video':
            vinfo = md.get('video_info', {})
            variants = vinfo.get('variants', [])
            mp4_variants = [v for v in variants if v.get('content_type') == 'video/mp4' or v.get('type') == 'video/mp4']
            if mp4_variants:
                best_mp4 = max(mp4_variants, key=lambda x: int(x.get('bitrate', 0) if x.get('bitrate') is not None else 0))
                best_url = best_mp4.get('url') or best_mp4.get('src')
                if best_url:
                    vid_index = len(extracted) + 1
                    extracted.append({
                        "media_url_https": md.get('media_url_https', ''),
                        "type": "video",
                        "video_info": {
                            "variants": [{"url": best_url, "content_type": "video/mp4", "bitrate": best_mp4.get('bitrate', 0)}]
                        },
                        "expanded_url": md.get('expanded_url') or f"https://x.com/{origin_user}/status/{origin_status_id}/video/{vid_index}"
                    })

    if extracted:
        return extracted

    # 2. フォールバック: data['video'] から抽出
    if isinstance(data, dict) and 'video' in data:
        video_obj = data['video']
        poster = video_obj.get('poster', '')
        variants = video_obj.get('variants', [])
        mp4_variants = [v for v in variants if v.get('type') == 'video/mp4' or v.get('content_type') == 'video/mp4']
        if mp4_variants:
            def _quality_score(v):
                bitrate = v.get('bitrate')
                if bitrate is not None:
                    return int(bitrate)
                url_str = v.get('src', '') or v.get('url', '')
                m = re.search(r'/(\d+)x(\d+)/', url_str)
                if m:
                    return int(m.group(1)) * int(m.group(2))
                return 0

            best_mp4 = max(mp4_variants, key=_quality_score)
            best_url = best_mp4.get('src') or best_mp4.get('url')
            if best_url:
                extracted.append({
                    "media_url_https": poster,
                    "type": "video",
                    "video_info": {
                        "variants": [{"url": best_url, "content_type": "video/mp4"}]
                    },
                    "expanded_url": f"https://x.com/{origin_user}/status/{origin_status_id}/video/1"
                })

    return extracted

EXTRACT_ARTICLE_JS = """(el) => {
    // --- 広告（プロモーションポスト）の除外チェック ---
    // テキストによる判定: ポスト要素内のテキストに「プロモーション」または「Promoted」が含まれる場合はスキップ
    // ※ [data-testid="placementTracking"] はXの動画プレイヤーラッパー要素にも付与されるため、動画除外バグ防止のため属性単体では除外しない
    const elText = (el.innerText || "").toLowerCase();
    if (elText.includes("プロモーション") || elText.includes("promoted")) {
        return null;
    }

    let origin_user = "unknown";
    let origin_status_id = "";

    // 1. time リンクを最優先探索
    const timeEl = el.querySelector('time');
    const timeLink = timeEl ? timeEl.closest('a') : el.querySelector('a:has(time)');
    if (timeLink) {
        const href = timeLink.getAttribute('href') || "";
        const m = href.match(/\\/([^\\/]+)\\/status\\/(\\d+)/);
        if (m) {
            origin_user = m[1];
            origin_status_id = m[2];
        }
    }

    // 2. フォールバック: time リンクがない場合は引用ツイート外のステータスリンクを探索
    if (!origin_status_id) {
        const links = el.querySelectorAll('a[href*="/status/"]');
        for (const link of links) {
            if (link.closest('[data-testid="quotedTweet"]')) continue;
            const href = link.getAttribute('href') || "";
            const m = href.match(/\\/([^\\/]+)\\/status\\/(\\d+)/);
            if (m) {
                origin_user = m[1];
                origin_status_id = m[2];
                break;
            }
        }
    }

    if (!origin_status_id) return null;

    // 3. ソーシャルコンテキスト（リポスト・固定ツイート判定）
    const scEl = el.querySelector('[data-testid="socialContext"]');
    const socialText = scEl ? (scEl.innerText || "").trim() : "";
    const isRepost = /リポスト|reposted/i.test(socialText);
    if (isRepost) return null;

    const pinnedKeywords = [
        "固定されたポスト", "固定されたツイート", "固定ツイート",
        "ピン留めされたポスト", "ピン留め",
        "Pinned", "Pinned Tweet", "Pinned Post", "Pinned post"
    ];
    let isPinned = pinnedKeywords.some(kw => socialText.includes(kw));
    if (!isPinned && scEl) {
        const scHtml = scEl.innerHTML.toLowerCase();
        if (scHtml.includes("pin") || socialText.includes("固定") || socialText.includes("ピン")) {
            isPinned = true;
        }
    }

    // 4. ツイートテキスト
    const textEl = el.querySelector('[data-testid="tweetText"]');
    const rawText = textEl ? (textEl.innerText || "") : "";

    // 5. 画像
    const imgEls = el.querySelectorAll('[data-testid="tweetPhoto"] img');
    const photoUrls = [];
    for (const img of imgEls) {
        if (img.closest('[data-testid="quotedTweet"]')) continue;
        let src = img.getAttribute('src');
        if (!src || src.includes("name=120x120") || src.includes("name=240x240")) continue;
        src = src.split('&name=')[0];
        photoUrls.push(src);
    }

    // 6. 動画要素（videoPlayer, videoComponent, または video タグ）
    const vidEls = el.querySelectorAll('[data-testid="videoPlayer"], [data-testid="videoComponent"], video');
    let hasVideo = false;
    for (const vid of vidEls) {
        if (!vid.closest('[data-testid="quotedTweet"]')) {
            hasVideo = true;
            break;
        }
    }

    // 7. タイムスタンプ
    const timestamp = timeEl ? (timeEl.getAttribute('datetime') || "") : "";

    return {
        origin_user: origin_user,
        origin_status_id: origin_status_id,
        is_pinned: isPinned,
        raw_text: rawText,
        photo_urls: photoUrls,
        has_video: hasVideo,
        timestamp: timestamp
    };
}"""

async def build_tweet_data_from_raw(page, raw_info):
    """ブラウザJS側で一括抽出された raw_info から完全なツイートデータを構築"""
    origin_user = raw_info["origin_user"]
    origin_status_id = raw_info["origin_status_id"]
    full_text = f"@{origin_user}: {raw_info['raw_text']}"

    media_urls = [
        {
            "media_url_https": src,
            "type": "photo",
            "expanded_url": f"https://x.com/{origin_user}/status/{origin_status_id}/photo/1"
        }
        for src in raw_info["photo_urls"]
    ]

    if raw_info["has_video"] and origin_status_id:
        try:
            token = await page.evaluate(f"({origin_status_id} / 1e15 * Math.PI).toString(36).replace(/(0+|\\\\.)/g, '')")
            resp = await page.context.request.get(f"https://cdn.syndication.twimg.com/tweet-result?id={origin_status_id}&token={token}")
            if resp.ok:
                data = await resp.json()
                video_items = parse_syndication_video(data, origin_user, origin_status_id)
                media_urls.extend(video_items)
        except Exception as e:
            print(f"⚠️ Failed to fetch video info for {origin_status_id}: {e}")

    if not media_urls:
        return None

    return {
        "tweet": {
            "id_str": origin_status_id,
            "full_text": full_text,
            "created_at": to_jst_timestamp(raw_info.get("timestamp", "")),
            "entities": {"media": media_urls},
            "extended_entities": {"media": media_urls}
        },
        "is_pinned": raw_info["is_pinned"]
    }

async def extract_tweet_data(page, article):
    """1つのarticle要素からツイート情報を抽出するロジック（後方互換用）"""
    try:
        raw_info = await article.evaluate(EXTRACT_ARTICLE_JS)
        if not raw_info:
            return None
        return await build_tweet_data_from_raw(page, raw_info)
    except Exception:
        return None

async def dismiss_modals(page, click_timeout_ms=2000):
    """ログインダイアログ、センシティブ警告、シートダイアログ等を自動解除する"""
    try:
        # 1. センシティブ警告・プロファイル閲覧確認ボタンの自動クリック（可視要素のみ・短いタイムアウト）
        sensitive_btn_texts = [
            "プロフィールを表示", "表示する", "プロフィールを見る",
            "View profile", "Yes, view profile", "Show profile", "Show warning",
        ]
        for txt in sensitive_btn_texts:
            btn = await page.query_selector(f'div[role="button"]:has-text("{txt}"), button:has-text("{txt}")')
            if btn:
                try:
                    if not await btn.is_visible():
                        continue
                    await btn.click(timeout=click_timeout_ms)
                    print(f"🔓 Dismissed profile warning banner: '{txt}'")
                    await asyncio.sleep(1)
                    break
                except Exception:
                    pass

        # "表示", "Show", "View" 単体テキストのボタン（Show more / Show this thread などの誤爆を防ぐため完全一致）
        for txt in ["表示", "Show", "View"]:
            btn = await page.query_selector(f'div[role="button"]:text-is("{txt}"), button:text-is("{txt}")')
            if btn:
                try:
                    if not await btn.is_visible():
                        continue
                    await btn.click(timeout=click_timeout_ms)
                    print(f"🔓 Dismissed profile warning banner: '{txt}'")
                    await asyncio.sleep(1)
                    break
                except Exception:
                    pass

        # 2. 閉じるボタンのクリック（ダイアログの「×」）
        close_btn = await page.query_selector('div[role="dialog"] [aria-label="閉じる"], div[role="dialog"] [aria-label="Close"], [data-testid="app-bar-close"]')
        if close_btn:
            try:
                if await close_btn.is_visible():
                    await close_btn.click(timeout=click_timeout_ms)
                    print("🔓 Clicked dialog close button.")
                    await asyncio.sleep(0.5)
            except Exception:
                pass

        # 3. Escape キー送信
        await page.keyboard.press("Escape")

        # 4. ログインオーバーレイ等の除去
        await page.evaluate("""() => {
            const selectors = ['[data-testid="sheetDialog"]', '[data-testid="mask"]', 'div[role="dialog"]'];
            selectors.forEach(sel => {
                document.querySelectorAll(sel).forEach(el => {
                    const text = el.innerText || "";
                    if (text.includes("ログイン") || text.includes("Log in") || text.includes("Sign in") || text.includes("アカウントを作成")) {
                        el.remove();
                    }
                });
            });
        }""")
    except Exception:
        pass


class GraphQLTimelineTracker:
    """UserTweets / UserOriginalsTimeline のページネーション状態・カーソル・終端を追跡する。"""

    def __init__(self):
        self.responses_count = 0
        self.http_error_count = 0
        self.last_http_status = None
        self.last_bottom_cursor = None
        self.consecutive_empty_pages = 0
        self.cursor_repeated_count = 0
        self.consecutive_no_cursor = 0
        self.inflight_requests = 0
        self.all_seen_page_tids = set()

    def on_request_start(self):
        self.inflight_requests += 1

    def on_request_failed(self):
        self.inflight_requests = max(0, self.inflight_requests - 1)

    def on_http_error(self, status):
        self.inflight_requests = max(0, self.inflight_requests - 1)
        self.http_error_count += 1
        self.last_http_status = status

    def on_response_200(self, page_tids, bottom_cursor, has_graphql_errors=False):
        self.inflight_requests = max(0, self.inflight_requests - 1)
        self.responses_count += 1
        self.last_http_status = 200

        new_tids = [t for t in (page_tids or []) if t not in self.all_seen_page_tids]
        self.all_seen_page_tids.update(new_tids)

        if has_graphql_errors:
            # GraphQL errors を含む応答は終端と誤判定しない
            self.http_error_count += 1
            return

        if len(new_tids) == 0:
            self.consecutive_empty_pages += 1
        else:
            self.consecutive_empty_pages = 0

        if bottom_cursor:
            self.consecutive_no_cursor = 0
            if bottom_cursor == self.last_bottom_cursor and len(new_tids) == 0:
                self.cursor_repeated_count += 1
            else:
                self.cursor_repeated_count = 0
            self.last_bottom_cursor = bottom_cursor
        else:
            self.consecutive_no_cursor += 1
            self.last_bottom_cursor = None

    def confirmed_end_reason(self, stall_count=0):
        """GraphQL 応答からタイムラインの真の終端が確定している場合に理由文字列を返す。"""
        if self.responses_count == 0:
            return None
        if self.consecutive_empty_pages >= 2:
            return "empty_pages"
        if self.cursor_repeated_count >= 2:
            return "cursor_unchanged"
        if self.consecutive_no_cursor >= 1 and stall_count >= 1:
            return "no_bottom_cursor"
        return None

    def summary(self):
        return (
            f"responses={self.responses_count}, "
            f"has_bottom_cursor={'yes' if self.last_bottom_cursor else 'no'}, "
            f"inflight={self.inflight_requests}, "
            f"gql_errors={self.http_error_count}, "
            f"last_status={self.last_http_status if self.last_http_status is not None else 'none'}, "
            f"empty_pages={self.consecutive_empty_pages}"
        )


class AdaptiveRateLimitPacer:
    """
    X GraphQL (UserTweets / UserOriginalsTimeline) のレスポンスヘッダ
    (x-rate-limit-limit / x-rate-limit-remaining / x-rate-limit-reset) と
    実測のページ取得間隔をもとに、429 到達前にスクロール間隔を自動調整するペーサー。
    """

    def __init__(
        self,
        min_page_interval=1.6,
        slowdown_threshold=60,
        pause_threshold=5,
        safety_buffer=10,
        max_step_delay=12.0,
        reset_padding_sec=5.0,
        max_reset_wait_sec=960.0,
        jitter_enabled=True,
    ):
        self.min_page_interval = max(0.0, float(min_page_interval or 0.0))
        self.slowdown_threshold = int(slowdown_threshold)
        self.pause_threshold = int(pause_threshold)
        self.safety_buffer = int(safety_buffer)
        self.max_step_delay = float(max_step_delay)
        self.reset_padding_sec = float(reset_padding_sec)
        self.max_reset_wait_sec = float(max_reset_wait_sec)
        self.jitter_enabled = bool(jitter_enabled)

        self.limit = None
        self.remaining = None
        self.reset_ts = None
        self.last_response_monotonic = None
        self.recent_intervals = []
        self.slowdown_log_count = 0

    @staticmethod
    def _parse_int(val):
        if val is None:
            return None
        try:
            return int(str(val).strip())
        except (TypeError, ValueError):
            return None

    def update_from_headers(self, headers, mono_now=None):
        """200 OK の GraphQL 応答ヘッダからレート制限残枠と実測間隔を更新する。"""
        now_m = time.monotonic() if mono_now is None else float(mono_now)
        if self.last_response_monotonic is not None:
            delta = max(0.0, now_m - self.last_response_monotonic)
            self.recent_intervals.append(delta)
            if len(self.recent_intervals) > 10:
                self.recent_intervals = self.recent_intervals[-10:]
        self.last_response_monotonic = now_m

        if not isinstance(headers, dict):
            return
        lower_h = {str(k).lower(): v for k, v in headers.items()}
        lim = self._parse_int(lower_h.get("x-rate-limit-limit"))
        rem = self._parse_int(lower_h.get("x-rate-limit-remaining"))
        rst = self._parse_int(lower_h.get("x-rate-limit-reset"))
        if lim is not None and lim > 0:
            self.limit = lim
        if rem is not None and rem >= 0:
            self.remaining = rem
        if rst is not None and rst > 0:
            self.reset_ts = rst

    def compute_delay(self, now_ts=None, mono_now=None):
        """
        次回スクロール前に必要な待機秒数・モード・詳細を返す:
          (delay_sec: float, mode: str | None, detail: str | None)
        mode は None / 'min_interval' / 'slowdown' / 'reset_wait' のいずれか。
        """
        now_t = time.time() if now_ts is None else float(now_ts)
        now_m = time.monotonic() if mono_now is None else float(mono_now)
        elapsed = (
            max(0.0, now_m - self.last_response_monotonic)
            if self.last_response_monotonic is not None
            else self.min_page_interval
        )

        # 1. 枯渇直前 (remaining <= pause_threshold): 429 を踏む前にウィンドウリセットまでスマート待機
        if (
            self.remaining is not None
            and self.reset_ts is not None
            and self.remaining <= self.pause_threshold
        ):
            sec_until_reset = self.reset_ts - now_t
            if sec_until_reset > 0:
                wait_sec = min(sec_until_reset + self.reset_padding_sec, self.max_reset_wait_sec)
                return (
                    wait_sec,
                    "reset_wait",
                    f"remaining={self.remaining}/{self.limit}, reset_in={int(sec_until_reset)}s",
                )

        # 2. 残枠低下 (remaining <= effective_slowdown): リセット時刻までの残時間で適正間隔へ減速
        effective_slowdown = self.slowdown_threshold
        if self.limit is not None and self.limit > 0:
            effective_slowdown = min(
                self.slowdown_threshold,
                max(int(self.limit * 0.35), self.pause_threshold + 1),
            )
        if (
            self.remaining is not None
            and self.reset_ts is not None
            and self.remaining <= effective_slowdown
        ):
            sec_until_reset = self.reset_ts - now_t
            if sec_until_reset > 0:
                usable = max(self.remaining - self.safety_buffer, 1)
                target_interval = min(
                    max(sec_until_reset / usable, self.min_page_interval),
                    self.max_step_delay,
                )
                needed = max(0.0, target_interval - elapsed)
                if needed > 0.05:
                    return (
                        needed,
                        "slowdown",
                        f"remaining={self.remaining}/{self.limit}, reset_in={int(sec_until_reset)}s, target={target_interval:.1f}s",
                    )
                return (0.0, None, None)

        # 3. 通常時 / ヘッダ欠損時: 実測インターバルが速すぎる場合だけ下限インターバルまで待機
        if self.min_page_interval > 0 and self.last_response_monotonic is not None:
            needed = max(0.0, self.min_page_interval - elapsed)
            if needed > 0.05:
                return (needed, "min_interval", f"elapsed={elapsed:.2f}s<{self.min_page_interval:.1f}s")

        return (0.0, None, None)

    async def sleep_if_needed(self, is_rate_limited_fn=None):
        """必要な場合のみスクロール前ペーシング待機を実行する。"""
        delay, mode, detail = self.compute_delay()
        if delay <= 0.0 or mode is None:
            return 0.0

        if mode in ("slowdown", "min_interval") and self.jitter_enabled:
            delay += random.uniform(0.05, 0.35)

        if mode == "reset_wait":
            print(
                f"⏳ Rate-limit buffer reached ({detail}). "
                f"Waiting {int(round(delay))}s until window reset to avoid HTTP 429..."
            )
            remaining_sleep = delay
            while remaining_sleep > 0:
                if is_rate_limited_fn and is_rate_limited_fn():
                    break
                chunk = min(1.0, remaining_sleep)
                await asyncio.sleep(chunk)
                remaining_sleep -= chunk
            # リセット待機完了後は新ウィンドウへ移行するため残枠キャッシュをクリア
            self.remaining = None
            return delay

        if mode == "slowdown":
            self.slowdown_log_count += 1
            if self.slowdown_log_count == 1 or self.slowdown_log_count % 5 == 0:
                print(f"🐢 Rate-limit pacing ({detail}) -> sleeping {delay:.1f}s")

        await asyncio.sleep(delay)
        return delay


TIMELINE_RETRY_BUTTON_TEXTS = (
    "やり直す",
    "再読み込み",
    "もう一度試す",
    "Retry",
    "Try again",
    "Reload",
)


async def click_timeline_retry_button(page, click_timeout_ms=2000):
    """タイムライン内に表示された『やり直す / Retry』ボタンを検出してクリックする。"""
    for txt in TIMELINE_RETRY_BUTTON_TEXTS:
        try:
            btn = await page.query_selector(
                f'main button:text-is("{txt}"), main div[role="button"]:text-is("{txt}")'
            )
            if not btn:
                continue
            if not await btn.is_visible():
                continue
            await btn.click(timeout=click_timeout_ms)
            print(f"🔄 Clicked timeline retry button: '{txt}'")
            return True
        except Exception:
            continue
    return False


async def perform_timeline_scroll(page, stall_count, graphql_mode_active):
    """
    タイムラインの次ページ取得用スクロールを実行する。
    ストール時 (stall_count >= 1) はモーダル解除・Retryボタン押下に加え、
    一度上へ戻してから最下部へ再スクロールする『揺さぶりスクロール』で
    IntersectionObserver / 仮想リストの次ページ取得を再発火させる。
    """
    clicked_retry = False
    if stall_count > 0:
        await dismiss_modals(page)
        clicked_retry = await click_timeline_retry_button(page)

        # 上方向へ戻してから最下部へ再スクロール（最下部固定による無反応を打破）
        up_offsets = (600, 1200, 1800, 900)
        up_px = up_offsets[(stall_count - 1) % len(up_offsets)]
        try:
            await page.evaluate(f"window.scrollBy(0, -{up_px})")
            await asyncio.sleep(0.35)
            await page.evaluate("window.scrollTo(0, document.body.scrollHeight)")
        except Exception:
            try:
                await page.mouse.wheel(0, -up_px)
                await asyncio.sleep(0.35)
                await page.mouse.wheel(0, up_px + 1600)
            except Exception:
                pass
        try:
            await page.mouse.wheel(0, 1600)
        except Exception:
            pass
        if stall_count >= 4 and stall_count % 2 == 0:
            try:
                await page.keyboard.press("End")
            except Exception:
                pass
        return clicked_retry

    # 通常スクロール: GraphQL直接抽出時は最下部へ一気に移動、DOMフォールバック時は1000px刻み
    try:
        if graphql_mode_active:
            await page.evaluate("window.scrollTo(0, document.body.scrollHeight)")
        else:
            await page.evaluate("window.scrollBy(0, 1000)")
    except Exception:
        await page.mouse.wheel(0, 2000 if graphql_mode_active else 1000)
    return False


async def wait_after_scroll(
    page,
    stall_count,
    graphql_mode_active,
    gql_tracker,
    prev_responses,
    has_queued_records_fn,
    is_rate_limited_fn,
    poll_interval=0.2,
):
    """
    スクロール後に次ページの到着を待機する。
    - GraphQL 応答到着・キュー追加・レート制限検知時は即座に復帰する。
    - 進行中リクエストやローディングスピナーがある場合は最大 4.0s まで延長待機する。
    - ストール時はバックオフ（1.5s -> 2.0s -> 2.5s -> 3.0s）して遅い応答を取りこぼさない。
    """
    if stall_count > 0:
        base_wait = min(1.0 + 0.5 * stall_count, 3.0)
        min_wait = 0.0
    else:
        base_wait = 0.9 if graphql_mode_active else 1.2
        min_wait = 0.7 if graphql_mode_active else base_wait
    max_wait = max(base_wait, 4.0)

    loop = asyncio.get_event_loop()
    start = loop.time()
    while True:
        if is_rate_limited_fn():
            return
        elapsed = loop.time() - start
        if elapsed >= min_wait and (
            has_queued_records_fn() or gql_tracker.responses_count > prev_responses
        ):
            return

        if elapsed >= max_wait:
            return

        if elapsed >= base_wait:
            spinner_visible = False
            if gql_tracker.inflight_requests <= 0:
                try:
                    spinner = await page.query_selector('div[role="progressbar"]')
                    if spinner:
                        spinner_visible = await spinner.is_visible()
                except Exception:
                    spinner_visible = False
            if gql_tracker.inflight_requests <= 0 and not spinner_visible:
                return

        await asyncio.sleep(poll_interval)

async def wait_for_timeline(page, timeout=25, is_ready_fn=None):
    """タイムライン（GraphQL応答・article・空状態）が揃うまでモーダル解除や微小スクロールを挟みながら待機"""
    tweet_selectors = ['article', '[data-testid="tweet"]']
    empty_selectors = ['[data-testid="emptyState"]', '[data-testid="empty_timeline"]']
    empty_phrases = [
        "まだポストはありません",
        "No posts yet",
        "ポストはまだありません",
        "Nothing to see here — yet",
        "Nothing to see here",
        "posts aren't available",
    ]

    start_time = asyncio.get_event_loop().time()
    scrolled = False

    while asyncio.get_event_loop().time() - start_time < timeout:
        # 0. GraphQL 直接抽出が既にデータ受信済みなら DOM 描画待ちをスキップして即時返却
        if is_ready_fn is not None and is_ready_fn():
            return "ready"

        # 1. 記事要素の確認
        for sel in tweet_selectors:
            el = await page.query_selector(sel)
            if el:
                return "ready"

        # 2. 空タイムライン要素・文言の確認
        for sel in empty_selectors:
            el = await page.query_selector(sel)
            if el:
                return "empty"

        try:
            body_text = await page.inner_text("body", timeout=3000)
            if any(phrase in body_text for phrase in empty_phrases):
                return "empty"
        except Exception:
            body_text = ""

        # 3. モーダル・センシティブバナーの解除
        await dismiss_modals(page)

        # 4. 数秒経過しても出ない場合、微小スクロールで動的レンダリングを促進
        elapsed = asyncio.get_event_loop().time() - start_time
        if elapsed > 4 and not scrolled:
            try:
                await page.evaluate("window.scrollBy(0, 150)")
                await asyncio.sleep(0.3)
                await page.evaluate("window.scrollBy(0, -150)")
                scrolled = True
            except Exception:
                pass

        await asyncio.sleep(0.5)

    # タイムアウト後の最終チェック
    if is_ready_fn is not None and is_ready_fn():
        return "ready"
    for sel in tweet_selectors:
        if await page.query_selector(sel):
            return "ready"
    for sel in empty_selectors:
        if await page.query_selector(sel):
            return "empty"

    return "timeout"

async def check_account_status(page):
    """アカウントが存在しない、凍結、非公開、閲覧制限（年齢制限等）、認証エラー、またはサーバ障害かを早期チェック"""
    try:
        current_url = page.url
        body_text = (await page.inner_text("body", timeout=3000)).strip()
        page_title = await page.title()
    except Exception:
        return None

    # 1. 認証エラー・セッション切れ
    if "/i/flow/login" in current_url or "login" in current_url.lower():
        return "auth_error"
    if "/account/access" in current_url:
        return "auth_error"

    has_login_button = await page.query_selector('[data-testid="loginButton"]') is not None
    has_account_switcher = await page.query_selector('[data-testid="SideNav_AccountSwitcher_Button"]') is not None
    login_phrases = ["ログインして続行", "Log in to X", "Sign in to X", "アカウントを作成", "Create account"]
    if has_login_button and not has_account_switcher and any(lp in body_text for lp in login_phrases):
        return "auth_error"

    # 2. アカウント不在・凍結・非公開・ブロック・年齢制限
    dead_phrases = [
        "このアカウントは存在しません",
        "This account doesn’t exist",
        "This account does not exist",
        "該当するアカウントは見つかりませんでした",
        "アカウントは凍結されています",
        "Account suspended",
        "ポストは非公開です",
        "These posts are protected",
        "ブロックされています",
        "You are blocked",
        # 年齢制限 / 生年月日未登録等による閲覧ブロック
        "Age-restricted account",
        "Age-restricted adult content",
        "add your birthdate",
        "年齢制限のあるアカウント",
        "年齢制限のある成人向けコンテンツ",
        "生年月日を追加",
    ]
    for phrase in dead_phrases:
        if phrase in body_text or phrase in page_title:
            return "account_dead"

    # 3. サーバ側の一時エラー
    server_error_phrases = [
        "Something went wrong",
        "問題が発生しました",
        "Cannot retrieve posts at this time",
        "ポストを読み込めません",
    ]
    for phrase in server_error_phrases:
        if phrase in body_text:
            return "server_error"

    return None

class NetworkDiagnostics:
    """初期ロードやリロード失敗時の原因切り分け用に、メインHTTPステータスと直近のX/CDNエラーを記録する。"""

    _TRACKED_HOSTS = ("x.com", "twitter.com", "twimg.com")

    def __init__(self, max_errors=5):
        self.max_errors = max_errors
        self.initial_status = None
        self.reload_status = None
        self.initial_error = None
        self.reload_error = None
        self.recent_errors = []

    @classmethod
    def _is_tracked_url(cls, url):
        if not url:
            return False
        try:
            host = (urlsplit(url).hostname or "").lower()
        except Exception:
            return False
        return any(host == h or host.endswith("." + h) for h in cls._TRACKED_HOSTS)

    @staticmethod
    def _short_url(url):
        base = (url or "").split("?", 1)[0]
        return base if len(base) <= 100 else base[:97] + "..."

    def record_navigation(self, phase, response=None, error=None):
        status = getattr(response, "status", None) if response is not None else None
        err_str = str(error).splitlines()[0][:120] if error is not None else None
        if phase == "initial":
            if status is not None:
                self.initial_status = status
            if err_str:
                self.initial_error = err_str
        elif phase == "reload":
            if status is not None:
                self.reload_status = status
            if err_str:
                self.reload_error = err_str

    def record_http_error(self, status, url):
        if status is None or int(status) < 400 or not self._is_tracked_url(url):
            return
        entry = f"HTTP {int(status)} {self._short_url(url)}"
        if not self.recent_errors or self.recent_errors[-1] != entry:
            self.recent_errors.append(entry)
            if len(self.recent_errors) > self.max_errors:
                self.recent_errors = self.recent_errors[-self.max_errors:]

    def record_request_failed(self, url, failure_text, resource_type=None):
        if not self._is_tracked_url(url):
            return
        # enable_fast_resource_blocking が意図的に route.abort() で遮断したリソース (image/media/font) は除外
        if resource_type and str(resource_type).lower() in BLOCKED_RESOURCE_TYPES:
            return
        fail = str(failure_text or "").strip()
        # キャンセル系 (ERR_ABORTED) は除外
        if not fail or "ERR_ABORTED" in fail:
            return
        entry = f"FAIL({fail}) {self._short_url(url)}"
        if not self.recent_errors or self.recent_errors[-1] != entry:
            self.recent_errors.append(entry)
            if len(self.recent_errors) > self.max_errors:
                self.recent_errors = self.recent_errors[-self.max_errors:]

    def format_lines(self, gql_summary=None):
        lines = []
        parts = [f"initial={self.initial_status if self.initial_status is not None else 'none'}"]
        if self.initial_error:
            parts.append(f"initial_err={self.initial_error}")
        if self.reload_status is not None or self.reload_error:
            parts.append(f"reload={self.reload_status if self.reload_status is not None else 'none'}")
            if self.reload_error:
                parts.append(f"reload_err={self.reload_error}")
        lines.append(f"  📡 Main HTTP status: {', '.join(parts)}")
        if gql_summary:
            lines.append(f"  📊 GraphQL summary: {gql_summary}")
        if self.recent_errors:
            lines.append(f"  ⚠️ Recent X/CDN errors ({len(self.recent_errors)}): " + " | ".join(self.recent_errors))
        return lines


async def diagnose_empty_state(
    page,
    seen_ids_count,
    skipped_count,
    total_articles_detected,
    nav_diag=None,
    gql_summary=None,
):
    """0件終了時にページ状態を解析し、状態文字列を返す"""
    # 1. スキップ実績または走査実績がある場合は正常な0件終了（バーチャルスクロールによるDOM消去を考慮）
    if skipped_count > 0:
        print(f"  ℹ️ All {skipped_count} parsed posts were already known. No new tweets to save.")
        return "ok"

    if seen_ids_count > 0 or total_articles_detected > 0:
        print(f"  ℹ️ Found {seen_ids_count or total_articles_detected} posts, but none contained new valid media images.")
        return "ok"

    print("\n🔍 Diagnosing reason for 0 saved tweets:")
    current_url = page.url
    page_title = await page.title()
    print(f"  🌐 Current URL: {current_url}")
    print(f"  📄 Page Title: {page_title}")
    if nav_diag is not None:
        for line in nav_diag.format_lines(gql_summary=gql_summary):
            print(line)
    elif gql_summary:
        print(f"  📊 GraphQL summary: {gql_summary}")
    try:
        body_text = (await page.inner_text("body")).strip()
    except Exception:
        body_text = ""

    # ログイン画面リダイレクト
    if "/i/flow/login" in current_url or "login" in current_url.lower():
        print("  ❌ Cause: Redirected to login flow. Session in auth.json has expired or is blocked.")
        return "auth_error"

    # アカウントアクセス認証（CAPTCHA等）
    if "/account/access" in current_url:
        print("  ❌ Cause: Redirected to account access verification (CAPTCHA/Challenge).")
        return "auth_error"

    # 2. ログイン壁
    has_login_button = await page.query_selector('[data-testid="loginButton"]') is not None
    has_account_switcher = await page.query_selector('[data-testid="SideNav_AccountSwitcher_Button"]') is not None
    login_phrases = ["ログインして続行", "Log in to X", "Sign in to X", "アカウントを作成", "Create account", "いまどうしてる？"]
    if has_login_button and not has_account_switcher and any(lp in body_text for lp in login_phrases):
        print("  ❌ Cause: Login wall detected. Session in auth.json may be expired, logged out, or restricted.")
        return "auth_error"

    # 3. アカウント状態（不在・凍結・非公開・ブロック・年齢制限）
    dead_phrases = [
        "このアカウントは存在しません",
        "This account doesn’t exist",
        "This account does not exist",
        "該当するアカウントは見つかりませんでした",
        "アカウントは凍結されています",
        "Account suspended",
        "ポストは非公開です",
        "These posts are protected",
        "ブロックされています",
        "You are blocked",
        "Age-restricted account",
        "Age-restricted adult content",
        "add your birthdate",
        "年齢制限のあるアカウント",
        "年齢制限のある成人向けコンテンツ",
        "生年月日を追加",
    ]
    for m in dead_phrases:
        if m in body_text or m in page_title:
            print(f"  ❌ Cause: Account is inaccessible, suspended, non-existent, or age-restricted ({m}).")
            return "account_dead"

    # 4. センシティブ警告ブロック（ボタン解除不能な場合）
    if any(m in body_text for m in ["センシティブな内容", "Potentially sensitive content", "プロフィールを表示"]):
        print("  ❌ Cause: Profile warning / sensitive content banner blocked timeline rendering.")
        return "account_dead"

    # 5. 投稿なし
    empty_phrases = [
        "まだポストはありません",
        "No posts yet",
        "ポストはまだありません",
        "Nothing to see here — yet",
        "Nothing to see here",
        "posts aren't available",
    ]
    if any(m in body_text for m in empty_phrases):
        print("  ❌ Cause: User has no posts on this timeline.")
        return "ok"

    # 6. サーバ側エラー
    server_error_phrases = [
        "Something went wrong",
        "問題が発生しました",
        "Cannot retrieve posts at this time",
        "ポストを読み込めません",
    ]
    if any(m in body_text for m in server_error_phrases):
        print("  ❌ Cause: Server error or timeline failed to load on X side.")
        return "server_error"

    # 7. プロファイル正常表示（実在確認済み）かつエラー文言なしのフォールバック
    has_user_name = await page.query_selector('[data-testid="UserName"]') is not None
    if has_user_name:
        print("  ℹ️ User profile loaded successfully, but no posts available on this timeline.")
        return "ok"

    # 8. DOM / レンダリング失敗（スクロール全体を通して一度も記事が現れなかった場合）
    body_preview = body_text.replace('\n', ' ')[:200]
    print(f"  ❌ Cause: Timeline articles failed to load into DOM. Body snippet: {repr(body_preview)}")
    return "server_error"

async def run():
    args = parse_args()
    if not os.path.exists(AUTH_PATH):
        print(f"❌ Error: {AUTH_PATH} not found."); return

    os.makedirs(DATA_DIR, exist_ok=True)
    mode = "post_only"  # 固定
    url = build_url(args.user)
    target_label = f"@{args.user}"
    print(f"🚀 Mode: {mode} | Target: {target_label} | URL: {url}")

    # 既知IDの読み込み（スキップ対象）
    skip_ids = set()
    if args.skip_ids_file and os.path.exists(args.skip_ids_file):
        with open(args.skip_ids_file, 'r') as f:
            skip_ids = {line.strip() for line in f if line.strip()}
        print(f"⏭️ Skipping {len(skip_ids)} known IDs.")

    # 中断チェックポイントの復元（--no-resume 指定時は破棄して最初から取得）
    new_tweets = []
    resumed_ids = set()
    active_resume_cursor = None
    if args.no_resume:
        clear_resume_state(args.user)
    else:
        resume_state = load_resume_state(args.user)
        if resume_state:
            new_tweets, resumed_ids, active_resume_cursor = apply_resume_state(resume_state, skip_ids)
            print(
                f"🔄 Resuming {target_label}: {len(new_tweets)}/{format_target_num(args.num)} tweets restored from checkpoint "
                f"(cursor={'yes' if active_resume_cursor else 'no'})."
            )
            # 復元時点で既に目標件数（または全件取得の保存上限）に達している場合はブラウザ起動せず即完了
            if has_reached_target(len(new_tweets), args.num):
                final_tweets = new_tweets[:effective_target_limit(args.num)]
                write_tweets_output(final_tweets)
                clear_resume_state(args.user)
                write_crawl_result(args.user, len(final_tweets), status="ok")
                print(f"\n✅ Done: {len(final_tweets)} tweets saved (completed from checkpoint).")
                return

    t_run_start = time.monotonic()
    async with async_playwright() as p:
        reused_browser = False
        cdp_url = (getattr(args, "cdp_url", None) or "").strip() or None
        browser = None
        context = None
        if cdp_url:
            try:
                browser, context = await connect_shared_cdp_context(
                    p,
                    cdp_url,
                    auth_path=AUTH_PATH,
                )
                reused_browser = True
                print("♻️ Reusing shared Chromium session via CDP.")
            except Exception as e:
                print(f"⚠️ Failed to connect to shared Chromium CDP ({e}). Falling back to standalone launch...")
                browser = None
                context = None

        if browser is None:
            browser = await p.chromium.launch(
                headless=True,
                args=list(LIGHTWEIGHT_CHROMIUM_ARGS),
            )
            context = await browser.new_context(
                storage_state=AUTH_PATH,
                user_agent=DEFAULT_X_USER_AGENT,
                viewport={"width": 1280, "height": 900},
            )

        page = await context.new_page()
        if reused_browser:
            try:
                await page.set_viewport_size({"width": 1280, "height": 900})
            except Exception:
                pass
        # CDP ネイティブ遮断を優先し、失敗時のみ従来の Python route 遮断へフォールバック
        cdp_blocker = await enable_native_cdp_resource_blocking(context, page)
        if cdp_blocker is None:
            await enable_fast_resource_blocking(page if reused_browser else context)
        t_after_init = time.monotonic()

        async def _cleanup_browser():
            if cdp_blocker is not None:
                try:
                    await cdp_blocker.detach()
                except Exception:
                    pass
            try:
                await page.unroute_all(behavior="ignoreErrors")
            except Exception:
                pass
            try:
                await page.close()
            except Exception:
                pass
            if not reused_browser:
                try:
                    _close_browser = browser.close
                    await _close_browser()
                except Exception:
                    pass

        # navigator.webdriver を隠蔽
        await page.add_init_script("""
            Object.defineProperty(navigator, 'webdriver', {
                get: () => undefined
            });
        """)

        rate_limit_hit = False
        injected_resume_cursor = False
        first_user_tweets_resp_seen = False
        cursor_injection_failed = False
        tweet_page_cursor = {}
        graphql_records_queue = []
        graphql_mode_active = False
        observed_x_media_count = None
        gql_tracker = GraphQLTimelineTracker()
        net_diag = NetworkDiagnostics()
        rate_pacer = AdaptiveRateLimitPacer(
            min_page_interval=getattr(args, "min_page_interval", 1.6)
        )

        def handle_request(request):
            if is_user_tweets_graphql_url(request.url):
                gql_tracker.on_request_start()

        def handle_request_failed(request):
            if is_user_tweets_graphql_url(request.url):
                gql_tracker.on_request_failed()
            try:
                failure_obj = request.failure
                failure_text = failure_obj.get("errorText") if isinstance(failure_obj, dict) else failure_obj
            except Exception:
                failure_text = None
            try:
                res_type = request.resource_type
            except Exception:
                res_type = None
            net_diag.record_request_failed(request.url, failure_text, resource_type=res_type)

        async def handle_user_tweets_route(route):
            nonlocal injected_resume_cursor
            req_url = route.request.url
            if active_resume_cursor and not injected_resume_cursor and is_user_tweets_graphql_url(req_url):
                new_url = inject_cursor_into_graphql_url(req_url, active_resume_cursor)
                if new_url:
                    injected_resume_cursor = True
                    print("⏩ Injecting saved GraphQL cursor to resume timeline.")
                    await route.continue_(url=new_url)
                    return
            await route.continue_()

        if active_resume_cursor:
            await page.route("**/i/api/graphql/**/User*", handle_user_tweets_route)

        async def _extract_response_headers(response):
            try:
                if hasattr(response, "all_headers") and callable(response.all_headers):
                    maybe_hdrs = response.all_headers()
                    if hasattr(maybe_hdrs, "__await__"):
                        hdrs = await maybe_hdrs
                    elif isinstance(maybe_hdrs, dict):
                        hdrs = maybe_hdrs
                    else:
                        hdrs = None
                    if isinstance(hdrs, dict):
                        return hdrs
            except Exception:
                pass
            raw_h = getattr(response, "headers", None)
            return raw_h if isinstance(raw_h, dict) else {}

        def _persist_rate_limit_headers(url_str, headers, *, requests_used=None, force_remaining_zero=False):
            if not isinstance(headers, dict):
                return None
            lower_h = {str(k).lower(): v for k, v in headers.items()}
            lim = AdaptiveRateLimitPacer._parse_int(lower_h.get("x-rate-limit-limit"))
            rem = AdaptiveRateLimitPacer._parse_int(lower_h.get("x-rate-limit-remaining"))
            rst = AdaptiveRateLimitPacer._parse_int(lower_h.get("x-rate-limit-reset"))
            if force_remaining_zero and rem is None and rst is not None:
                rem = 0
            if rem is not None and rst is not None:
                update_x_rate_limit_state(
                    normalize_x_endpoint_name(url_str),
                    limit=lim,
                    remaining=rem,
                    reset_ts=rst,
                    requests_used=requests_used,
                )
            return rst

        async def handle_response(response):
            nonlocal rate_limit_hit, first_user_tweets_resp_seen, cursor_injection_failed, graphql_mode_active, observed_x_media_count
            if response.status >= 400:
                net_diag.record_http_error(response.status, response.url)
            if response.status == 429:
                is_timeline_gql = is_user_tweets_graphql_url(response.url)
                if is_timeline_gql:
                    gql_tracker.on_http_error(429)
                # ツイート・プロフィール取得に必須のコア API（および全タイムライン GraphQL）の 429 を対象にする
                # ViewerBadgeCounts 等の通知バッジAPIやサードパーティの 429 は無視する
                if is_timeline_gql or is_core_x_rate_limit_url(response.url):
                    resp_headers = await _extract_response_headers(response)
                    rst = _persist_rate_limit_headers(
                        response.url, resp_headers, force_remaining_zero=True
                    )
                    rst_note = (
                        f" (reset_in={max(0, int(rst - time.time()))}s)"
                        if rst is not None
                        else ""
                    )
                    print(f"⚠️ X API Rate limit (429) hit on: {response.url.split('?')[0]}{rst_note}")
                    rate_limit_hit = True
                return

            if is_user_by_screen_name_graphql_url(response.url) and response.status == 200:
                try:
                    resp_headers = await _extract_response_headers(response)
                    _persist_rate_limit_headers(response.url, resp_headers, requests_used=1)
                    mc = extract_x_media_count_from_user_payload(
                        await response.json(),
                        expected_user=args.user,
                    )
                    if mc is not None:
                        observed_x_media_count = mc
                except Exception:
                    pass
                return

            if is_user_tweets_graphql_url(response.url):
                is_first = not first_user_tweets_resp_seen
                first_user_tweets_resp_seen = True
                if response.status >= 400:
                    gql_tracker.on_http_error(response.status)
                    print(f"⚠️ X GraphQL timeline HTTP {response.status} on: {response.url.split('?')[0]}")
                    if injected_resume_cursor and is_first:
                        cursor_injection_failed = True
                    return
                if response.status == 200:
                    try:
                        payload = await response.json()
                        req_cursor = extract_cursor_from_graphql_url(response.url)
                        if req_cursor is None and injected_resume_cursor and is_first:
                            req_cursor = active_resume_cursor
                        gql_records, page_tids, bottom_cursor = extract_tweets_from_graphql_payload(
                            payload,
                            fallback_user=args.user,
                        )
                        has_gql_errors = bool(isinstance(payload, dict) and payload.get("errors"))
                        gql_tracker.on_response_200(
                            page_tids,
                            bottom_cursor,
                            has_graphql_errors=has_gql_errors,
                        )
                        resp_headers = await _extract_response_headers(response)
                        rate_pacer.update_from_headers(resp_headers)
                        _persist_rate_limit_headers(
                            response.url,
                            resp_headers,
                            requests_used=max(1, gql_tracker.responses_count),
                        )
                        for ptid in page_tids:
                            tweet_page_cursor[ptid] = req_cursor
                        if gql_records:
                            graphql_mode_active = True
                            graphql_records_queue.extend(gql_records)
                    except Exception:
                        gql_tracker.on_request_failed()

        page.on("request", handle_request)
        page.on("requestfailed", handle_request_failed)
        page.on("response", handle_response)
        
        try:
            init_resp = await page.goto(url, wait_until="domcontentloaded")
            net_diag.record_navigation("initial", response=init_resp)
        except Exception as e:
            net_diag.record_navigation("initial", error=e)
            print(f"⚠️ Initial page.goto failed or timed out: {e}")
        t_after_goto = time.monotonic()
        # GraphQL 応答がすでに到着していればモーダル解除や body 全文チェックの DOM 往復を省略
        if not graphql_mode_active:
            await dismiss_modals(page)

        # ユーザー指定時、早期にアカウント存在・凍結・認証チェック
        if args.user and not graphql_mode_active:
            early_status = await check_account_status(page)
            if early_status == "account_dead":
                print(f"❌ Account @{args.user} is dead/suspended/inaccessible. Exiting with code 44.")
                clear_resume_state(args.user)
                await _cleanup_browser()
                sys.exit(44)
            elif early_status == "auth_error":
                print("❌ Auth session error (login required). Exiting with code 41.")
                await _cleanup_browser()
                sys.exit(41)

        # タイムラインの初期記事（または GraphQL 応答）が現れるまで待機
        articles_ready = False
        timeline_empty = False
        status = await wait_for_timeline(
            page, timeout=25, is_ready_fn=lambda: graphql_mode_active or rate_limit_hit
        )
        t_after_wait = time.monotonic()
        if status == "ready":
            articles_ready = True
        elif status == "empty":
            timeline_empty = True

        # カーソル注入での再開が空/失敗した場合は先頭からの通常スクロールへフォールバック（取得済みツイートは保持）
        if injected_resume_cursor and not rate_limit_hit and (cursor_injection_failed or timeline_empty or not articles_ready):
            print("⚠️ Resuming with GraphQL cursor yielded no timeline. Falling back to top-of-timeline scroll...")
            try:
                await page.unroute("**/i/api/graphql/**/User*", handle_user_tweets_route)
            except Exception:
                pass
            active_resume_cursor = None
            injected_resume_cursor = False
            first_user_tweets_resp_seen = False
            cursor_injection_failed = False
            articles_ready = False
            timeline_empty = False
            try:
                await page.goto(url, wait_until="domcontentloaded")
                await dismiss_modals(page)
                status = await wait_for_timeline(
                    page, timeout=25, is_ready_fn=lambda: graphql_mode_active
                )
                if status == "ready":
                    articles_ready = True
                elif status == "empty":
                    timeline_empty = True
            except Exception as e:
                print(f"⚠️ Fallback reload failed or timed out: {e}")

        # 初期ロード時点でレート制限(429)を検知した場合はチェックポイントを保持したまま exit 42
        if rate_limit_hit:
            if new_tweets or active_resume_cursor:
                save_resume_state(args.user, new_tweets, resumed_ids, cursor=active_resume_cursor, target_num=args.num)
                print(f"💾 Preserved resume checkpoint for {target_label}: {len(new_tweets)}/{format_target_num(args.num)} tweets.")
            write_crawl_result(args.user, len(new_tweets), status="rate_limit")
            print("🚨 Rate limit detected from X! Exiting with code 42.")
            await _cleanup_browser()
            sys.exit(42)

        # 初期タイムアウト時、アカウント状態を再確認
        if not articles_ready and not timeline_empty and args.user:
            status_check = await check_account_status(page)
            if status_check == "account_dead":
                print(f"❌ Account @{args.user} is dead/suspended/inaccessible (e.g. age-restricted). Exiting with code 44.")
                clear_resume_state(args.user)
                await _cleanup_browser()
                sys.exit(44)
            elif status_check == "auth_error":
                print("❌ Auth session error (login required). Exiting with code 41.")
                await _cleanup_browser()
                sys.exit(41)

        # 初期タイムアウト時、一度リロードして再試行
        if not articles_ready and not timeline_empty:
            print("🔄 Initial load timed out with 0 articles. Attempting page reload...")
            try:
                reload_resp = await page.reload(wait_until="domcontentloaded")
                net_diag.record_navigation("reload", response=reload_resp)
                await dismiss_modals(page)
                status = await wait_for_timeline(
                    page, timeout=20, is_ready_fn=lambda: graphql_mode_active
                )
                if status == "ready":
                    articles_ready = True
                elif status == "empty":
                    timeline_empty = True
                else:
                    print("⚠️ Page reload finished; articles still not detected in DOM.")
            except Exception as e:
                net_diag.record_navigation("reload", error=e)
                print(f"⚠️ Page reload failed or timed out: {e}")

        # 空タイムライン確定時の即時終了
        if timeline_empty:
            write_tweets_output(new_tweets)
            clear_resume_state(args.user)
            write_crawl_result(
                args.user,
                len(new_tweets),
                status="empty" if not new_tweets else "ok",
                x_media_count=observed_x_media_count,
            )
            print(f"\n✅ Done: {len(new_tweets)} tweets saved (empty timeline).")
            await _cleanup_browser()
            sys.exit(0)

        # リロード後も記事が検出されない場合は無駄なスクロールをスキップして即時診断・終了
        if not articles_ready:
            if rate_limit_hit:
                if new_tweets or active_resume_cursor:
                    save_resume_state(args.user, new_tweets, resumed_ids, cursor=active_resume_cursor, target_num=args.num)
                write_crawl_result(args.user, len(new_tweets), status="rate_limit")
                print("🚨 Rate limit detected from X! Exiting with code 42.")
                await _cleanup_browser()
                sys.exit(42)
            diag_status = await diagnose_empty_state(
                page, 0, 0, 0, nav_diag=net_diag, gql_summary=gql_tracker.summary()
            )
            if diag_status in ("account_dead", "auth_error", "server_error"):
                debug_screen = os.path.join(DATA_DIR, "debug_screen.png")
                try:
                    await page.screenshot(path=debug_screen, full_page=False)
                    print(f"  📸 Debug screenshot saved to: {debug_screen}")
                except Exception:
                    pass

                await _cleanup_browser()
                if diag_status == "account_dead":
                    clear_resume_state(args.user)
                    print(f"🚨 Account @{args.user} is dead/suspended/inaccessible. Exiting with code 44.")
                    sys.exit(44)
                elif diag_status == "auth_error":
                    print("🚨 Auth session error. Exiting with code 41.")
                    sys.exit(41)
                else:
                    print("🚨 Server error or timeline DOM failure. Exiting with code 43.")
                    sys.exit(43)
            elif diag_status == "ok":
                # 投稿なしなど正常な0件
                write_tweets_output(new_tweets)
                clear_resume_state(args.user)
                write_crawl_result(args.user, len(new_tweets), status="empty" if not new_tweets else "ok")
                print(f"\n✅ Done: {len(new_tweets)} tweets saved (empty timeline).")
                await _cleanup_browser()
                sys.exit(0)

        if not graphql_mode_active:
            await asyncio.sleep(0.5)
            await dismiss_modals(page)

        # ページ全体のテキストからレート制限をチェック
        try:
            body_text = await page.inner_text("body", timeout=3000)
            if any(msg in body_text for msg in ["Rate limit exceeded", "レート制限", "レート制限を超えました"]):
                rate_limit_hit = True
        except Exception:
            pass

        seen_ids = set()
        stall_count = 0
        scroll_count = 0
        total_articles_detected = 0
        MAX_STALLS = 8
        skipped_count = 0
        last_skipped_progress_milestone = 0
        hit_existing = False
        no_new_scrolls = 0
        last_non_pinned_seen_id = None
        observed_pinned_ids = set()
        start_time = time.time()
        interrupted = False
        installed_loop_signals = []
        prev_sync_handlers = {}

        def _on_interrupt(sig_name="SIGINT"):
            nonlocal interrupted
            if not interrupted:
                interrupted = True
                print(f"\n🛑 Received {sig_name}. Stopping crawl and saving resume checkpoint...")

        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, _on_interrupt, sig.name)
                installed_loop_signals.append(sig)
            except (NotImplementedError, RuntimeError, ValueError):
                try:
                    prev_sync_handlers[sig] = signal.getsignal(sig)
                    signal.signal(sig, lambda _s, _f, _name=sig.name: _on_interrupt(_name))
                except (ValueError, OSError):
                    pass

        while not has_reached_target(len(new_tweets), args.num) and not hit_existing and not rate_limit_hit and not interrupted:
            prev_new_count = len(new_tweets)
            saw_resumed_in_scroll = False
            saw_skipped_known_in_scroll = False
            prev_seen = len(seen_ids)

            if graphql_mode_active:
                # --- 高速経路: GraphQL レスポンス直接抽出（DOM評価 & Syndication API 不要） ---
                while graphql_records_queue and not has_reached_target(len(new_tweets), args.num) and not hit_existing and not interrupted:
                    tid, is_pinned, data = graphql_records_queue.pop(0)
                    total_articles_detected += 1
                    if is_pinned and tid:
                        observed_pinned_ids.add(str(tid))
                    if tid in seen_ids:
                        continue
                    seen_ids.add(tid)

                    if tid in resumed_ids:
                        saw_resumed_in_scroll = True
                        if not is_pinned and injected_resume_cursor:
                            last_non_pinned_seen_id = tid
                        continue

                    if not is_pinned:
                        last_non_pinned_seen_id = tid

                    if is_pinned:
                        if tid in skip_ids:
                            skipped_count += 1
                        elif data:
                            new_tweets.append(data)
                            print(f"  [{len(new_tweets)}] Saved (Pinned): @{tid}")
                        continue

                    if tid in skip_ids:
                        skipped_count += 1
                        saw_skipped_known_in_scroll = True
                        if args.stop_on_existing:
                            print(f"🛑 Existing tweet ID detected (@{tid}). Stopping.")
                            hit_existing = True
                            break
                        continue

                    if not data:
                        continue

                    new_tweets.append(data)
                    print(f"  [{len(new_tweets)}] Saved: @{tid}")
            else:
                # --- フォールバック経路: DOM (article) 抽出 ---
                articles = await page.query_selector_all('article')
                if not articles:
                    articles = await page.query_selector_all('[data-testid="tweet"]')
                if articles:
                    total_articles_detected += len(articles)
                for article in articles:
                    try:
                        raw_info = await article.evaluate(EXTRACT_ARTICLE_JS)
                    except Exception:
                        continue
                    if not raw_info: continue

                    tid = raw_info["origin_status_id"]
                    is_pinned = raw_info.get("is_pinned", False)
                    if is_pinned and tid:
                        observed_pinned_ids.add(str(tid))
                    if tid in seen_ids: continue
                    seen_ids.add(tid)

                    # 再開チェックポイントで既に処理済みのIDはスキップ（--stop-on-existing 誤発火防止）
                    if tid in resumed_ids:
                        saw_resumed_in_scroll = True
                        if not is_pinned and injected_resume_cursor:
                            last_non_pinned_seen_id = tid
                        continue

                    if not is_pinned:
                        last_non_pinned_seen_id = tid

                    # 固定ツイート（Pinned）は重複停止判定から除外・スキップ
                    if is_pinned:
                        if tid in skip_ids:
                            skipped_count += 1
                        else:
                            data = await build_tweet_data_from_raw(page, raw_info)
                            if data:
                                new_tweets.append(data)
                                print(f"  [{len(new_tweets)}] Saved (Pinned): @{tid}")
                        continue

                    if tid in skip_ids:
                        skipped_count += 1
                        saw_skipped_known_in_scroll = True
                        # 1個の既存IDを検出した時点で即時停止
                        if args.stop_on_existing:
                            print(f"🛑 Existing tweet ID detected (@{tid}). Stopping.")
                            hit_existing = True
                            break
                        continue

                    data = await build_tweet_data_from_raw(page, raw_info)
                    if not data: continue

                    new_tweets.append(data)
                    print(f"  [{len(new_tweets)}] Saved: @{tid}")

                    if has_reached_target(len(new_tweets), args.num):
                        break

            if has_reached_target(len(new_tweets), args.num):
                if args.num <= 0:
                    print(f"\n🛑 Reached max storage cap ({MAX_FETCH_ALL_TWEETS} tweets) in fetch-all mode. Stopping.")
                break
            if hit_existing or rate_limit_hit or interrupted:
                break

            # スキップモードで既知投稿を大量に通過中の進捗を100件ごとに表示
            if not args.stop_on_existing and skipped_count >= last_skipped_progress_milestone + 100:
                last_skipped_progress_milestone = (skipped_count // 100) * 100
                print(
                    f"  ⏭️ Skipping known posts... ({skipped_count}/{len(skip_ids)} skipped, "
                    f"saved={len(new_tweets)}, scroll={scroll_count})"
                )

            # 新規メディア追加・再開済み範囲通過・スキップモードでの既知投稿通過中は no_new_scrolls をリセット
            no_new_scrolls = next_no_new_scrolls(
                no_new_scrolls,
                added_new_count=len(new_tweets) - prev_new_count,
                saw_resumed=saw_resumed_in_scroll,
                saw_skipped_known=saw_skipped_known_in_scroll,
                stop_on_existing=args.stop_on_existing,
            )

            # --- セーフティガード判定 ---
            # 1. 新規メディアなし連続スクロール上限
            if no_new_scrolls >= args.max_no_new_scrolls:
                print(f"\n🛡️ Safety Guard: No new media found for {no_new_scrolls} consecutive scrolls (limit: {args.max_no_new_scrolls}). Stopping.")
                break

            # 2. 最大実行時間上限
            elapsed_time = time.time() - start_time
            if elapsed_time >= args.max_runtime:
                print(f"\n🛡️ Safety Guard: Reached max runtime limit ({int(elapsed_time)}s / {args.max_runtime}s). Stopping.")
                break

            # スクロールしても新しいarticleが出てこなければ終端判定 / ストール回復へ
            if len(seen_ids) > prev_seen:
                stall_count = 0
            else:
                stall_count += 1

            # GraphQL 応答から真の終端が確定している場合は無駄な待機を行わず正常終了
            if graphql_mode_active and not graphql_records_queue:
                end_reason = gql_tracker.confirmed_end_reason(stall_count=stall_count)
                if end_reason:
                    print(
                        f"\n✅ Reached end of timeline (reason={end_reason}, {gql_tracker.summary()}, "
                        f"x_media_count={observed_x_media_count}, seen_ids={len(seen_ids)}, "
                        f"saved={len(new_tweets)}, skipped={skipped_count}). Stopping."
                    )
                    break

            if stall_count >= MAX_STALLS:
                print(
                    f"\n⚠️ No more posts found after {MAX_STALLS} scrolls "
                    f"({gql_tracker.summary()}, x_media_count={observed_x_media_count}, "
                    f"seen_ids={len(seen_ids)}, saved={len(new_tweets)}, skipped={skipped_count}). Stopping."
                )
                break

            scroll_count += 1
            if graphql_mode_active and stall_count == 0 and not rate_limit_hit and not interrupted:
                await rate_pacer.sleep_if_needed(is_rate_limited_fn=lambda: rate_limit_hit or interrupted)
                if rate_limit_hit or interrupted:
                    break
            prev_responses = gql_tracker.responses_count
            await perform_timeline_scroll(page, stall_count, graphql_mode_active)
            await wait_after_scroll(
                page,
                stall_count,
                graphql_mode_active,
                gql_tracker,
                prev_responses,
                has_queued_records_fn=lambda: bool(graphql_records_queue),
                is_rate_limited_fn=lambda: rate_limit_hit or interrupted,
            )

        for sig in installed_loop_signals:
            try:
                loop.remove_signal_handler(sig)
            except (NotImplementedError, RuntimeError, ValueError):
                pass
        for sig, prev_h in prev_sync_handlers.items():
            try:
                signal.signal(sig, prev_h)
            except (ValueError, OSError):
                pass

        if skipped_count:
            print(f"⏭️ Skipped {skipped_count} already-known posts.")

        # Ctrl-C (SIGINT/SIGTERM) 中断時: 取得済みデータ・カーソルをチェックポイント保存して exit 130
        if interrupted and not rate_limit_hit:
            checkpoint_cursor = select_resume_cursor(
                last_non_pinned_seen_id,
                tweet_page_cursor,
                fallback_cursor=active_resume_cursor,
            )
            all_seen_ids = resumed_ids | seen_ids
            if new_tweets or checkpoint_cursor:
                save_resume_state(
                    args.user,
                    new_tweets,
                    all_seen_ids,
                    cursor=checkpoint_cursor,
                    target_num=args.num,
                )
                print(
                    f"💾 Saved resume checkpoint on interrupt for {target_label}: "
                    f"{len(new_tweets)}/{format_target_num(args.num)} tweets "
                    f"(cursor={'yes' if checkpoint_cursor else 'no'})."
                )
            write_crawl_result(args.user, len(new_tweets), status="interrupted")
            await _cleanup_browser()
            sys.exit(130)

        # レート制限検知時: 取得済みデータ・カーソルをチェックポイント保存して exit 42
        if rate_limit_hit:
            checkpoint_cursor = select_resume_cursor(
                last_non_pinned_seen_id,
                tweet_page_cursor,
                fallback_cursor=active_resume_cursor,
            )
            all_seen_ids = resumed_ids | seen_ids
            if new_tweets or checkpoint_cursor:
                save_resume_state(
                    args.user,
                    new_tweets,
                    all_seen_ids,
                    cursor=checkpoint_cursor,
                    target_num=args.num,
                )
                print(
                    f"💾 Saved resume checkpoint for {target_label}: {len(new_tweets)}/{format_target_num(args.num)} tweets "
                    f"(cursor={'yes' if checkpoint_cursor else 'no'})."
                )
            write_crawl_result(args.user, len(new_tweets), status="rate_limit")
            print("🚨 Rate limit detected from X! Exiting with code 42.")
            await _cleanup_browser()
            sys.exit(42)

        # 0件で終了した場合の原因診断とスクリーンショット保存（異常検知時のみ）
        if len(new_tweets) == 0:
            diag_status = await diagnose_empty_state(
                page,
                len(seen_ids),
                skipped_count,
                total_articles_detected,
                nav_diag=net_diag,
                gql_summary=gql_tracker.summary(),
            )
            if diag_status in ("account_dead", "auth_error", "server_error", "error"):
                debug_screen = os.path.join(DATA_DIR, "debug_screen.png")
                try:
                    await page.screenshot(path=debug_screen, full_page=False)
                    print(f"  📸 Debug screenshot saved to: {debug_screen}")
                except Exception:
                    pass

                await _cleanup_browser()
                if diag_status == "account_dead":
                    clear_resume_state(args.user)
                    print(f"🚨 Account @{args.user} is dead/suspended/inaccessible. Exiting with code 44.")
                    sys.exit(44)
                elif diag_status == "auth_error":
                    print("🚨 Auth session error. Exiting with code 41.")
                    sys.exit(41)
                else:
                    print("🚨 Server error or timeline DOM failure. Exiting with code 43.")
                    sys.exit(43)

        write_tweets_output(new_tweets)
        clear_resume_state(args.user)
        # タイムライン先頭から通常取得できている場合のみ現在の固定ツイートID一覧を出力
        reported_pinned = (
            sorted(observed_pinned_ids)
            if (args.user and not injected_resume_cursor and total_articles_detected > 0)
            else None
        )
        write_crawl_result(
            args.user,
            len(new_tweets),
            status="ok",
            pinned_ids=reported_pinned,
            x_media_count=observed_x_media_count,
        )
        t_done = time.monotonic()
        print(
            f"\n✅ Done: {len(new_tweets)} tweets saved. "
            f"[Timing: init={t_after_init - t_run_start:.1f}s, "
            f"goto={t_after_goto - t_after_init:.1f}s, "
            f"wait={t_after_wait - t_after_goto:.1f}s, "
            f"scroll={t_done - t_after_wait:.1f}s]"
        )

        await _cleanup_browser()

if __name__ == "__main__":
    asyncio.run(run())