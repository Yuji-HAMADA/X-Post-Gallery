"""
[JA] classify_media.py と prune_dead_media.py で共有する軽量ユーティリティ群
     （標準ライブラリ + requests のみ。numpy / onnxruntime / Pillow に依存しないため低スペックPCでも動作）
[EN] Lightweight shared utilities for classify_media.py and prune_dead_media.py
     (stdlib + requests only; no numpy / onnxruntime / Pillow dependencies).
"""

from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
from urllib.parse import parse_qsl, urlencode, urlparse, urlunparse

from append_to_gist import get_gist_id_from_entry, normalize_platform

CATEGORIES = ("real", "anime", "other")
MIN_ACCOUNT_CAT_RATIO = 0.10
MIN_ACCOUNT_CAT_COUNT = 3


def load_env_defaults():
    """プロジェクト直下の .env を既存環境変数を上書きせずに読み込む"""
    env_path = Path(__file__).resolve().parent.parent / ".env"
    if not env_path.exists():
        return
    with open(env_path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            if k:
                os.environ.setdefault(k, v)
    if os.environ.get("GITHUB_TOKEN") and not os.environ.get("GH_TOKEN"):
        os.environ["GH_TOKEN"] = os.environ["GITHUB_TOKEN"]


def resolve_platform_gists(platform):
    platform = normalize_platform(platform)
    if platform == "instagram":
        return (
            os.environ.get("IG_MASTER_GIST_ID") or os.environ.get("MASTER_GIST_ID"),
            os.environ.get("IG_FAVORITE_GIST_ID") or os.environ.get("FAVORITE_GIST_ID"),
        )
    if platform == "tiktok":
        return (
            os.environ.get("TIKTOK_MASTER_GIST_ID") or os.environ.get("MASTER_GIST_ID"),
            os.environ.get("TIKTOK_FAVORITE_GIST_ID") or os.environ.get("FAVORITE_GIST_ID"),
        )
    return os.environ.get("MASTER_GIST_ID"), os.environ.get("FAVORITE_GIST_ID")


def to_fast_thumbnail_url(url):
    """X 画像 URL を軽量サイズ (name=small) へ変換して転送量を削減する"""
    if not url:
        return ""
    try:
        parsed = urlparse(url)
        if "pbs.twimg.com" in parsed.netloc and "/media/" in parsed.path:
            qs = dict(parse_qsl(parsed.query, keep_blank_values=True))
            qs["name"] = "small"
            if "format" not in qs:
                m = re.search(r"\.(jpg|jpeg|png|webp)$", parsed.path, re.IGNORECASE)
                if m:
                    ext = m.group(1).lower()
                    qs["format"] = "jpg" if ext == "jpeg" else ext
            return urlunparse(parsed._replace(query=urlencode(qs)))
    except Exception:
        pass
    return url


def create_http_session(pool_size=24):
    import requests
    from requests.adapters import HTTPAdapter

    sess = requests.Session()
    adapter = HTTPAdapter(pool_connections=pool_size, pool_maxsize=pool_size)
    sess.mount("https://", adapter)
    sess.mount("http://", adapter)
    sess.headers.update({"User-Agent": "Mozilla/5.0 (compatible; PostGalleryBot/1.0)"})
    return sess


def fetch_favorites_json(fav_gist_id):
    res = subprocess.run(
        ["gh", "gist", "view", fav_gist_id, "-f", "favorites.json"],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(f"Failed to read favorites.json: {res.stderr.strip()}")
    return json.loads(res.stdout)


def resolve_target_accounts(
    master_data,
    fav_data=None,
    scope="pinned",
    skip_classified=False,
):
    ug = master_data.get("user_gists", {}) or {}
    ug_lower = {k.lower(): (k, v) for k, v in ug.items()}

    if scope == "users":
        # Flutter の Users ギャラリー準拠: 取得不可・候補アカウントを除外した全ユーザー
        raw_targets = [
            str(k)
            for k, v in ug.items()
            if not (isinstance(v, dict) and v.get("is_candidate") is True)
        ]
    else:
        fav_data = fav_data or {}
        fav_users = fav_data.get("favorite_users", []) or []
        fav_set = {str(u).lower() for u in fav_users if u}
        pinned_users = fav_data.get("pinned_users", []) or []
        if scope == "pinned":
            raw_targets = [str(u) for u in pinned_users if str(u).lower() in fav_set]
        else:
            raw_targets = [str(u) for u in fav_users if u]

    targets = []
    seen = set()
    for u in raw_targets:
        ul = u.lower()
        if ul in seen:
            continue
        info = ug_lower.get(ul)
        if not info:
            continue
        canon, entry = info
        if isinstance(entry, dict):
            if entry.get("is_unavailable") is True:
                continue
            if skip_classified and entry.get("cats"):
                continue
        gid = get_gist_id_from_entry(entry)
        if gid:
            seen.add(ul)
            targets.append((canon, gid))
    return targets


def compute_account_category_metadata(tweets, post_results):
    """
    アカウント単位のカテゴリ一覧 (cats) とカテゴリ別代表サムネイル (cat_thumbs) を算出する。
    誤分類や少数ノイズ投稿による他タブ混入を防ぐため、主要カテゴリに加えて
    「10%以上 かつ 3件以上」のカテゴリのみを cats に含める。
    """
    cat_counts = Counter()
    cat_candidates = {k: [] for k in CATEGORIES}

    for t in tweets:
        tid = str(t.get("id_str") or t.get("id") or "")
        res = post_results.get(tid)
        cat = res["cat"] if res else t.get("cat")
        if cat not in CATEGORIES:
            continue
        cat_counts[cat] += 1
        media_urls = t.get("media_urls") or []
        if media_urls:
            margin = float(res.get("margin", 0.0)) if res else 0.0
            cat_candidates[cat].append((media_urls[0], margin))

    total = sum(cat_counts.values())
    if total == 0:
        return [], {}

    dominant_cat = cat_counts.most_common(1)[0][0]
    qualified = []
    for cat in CATEGORIES:
        cnt = cat_counts.get(cat, 0)
        if cnt == 0:
            continue
        if cat == dominant_cat or (
            cnt >= MIN_ACCOUNT_CAT_COUNT and (cnt / total) >= MIN_ACCOUNT_CAT_RATIO
        ):
            qualified.append(cat)

    cat_thumbs = {}
    for cat in qualified:
        cands = cat_candidates.get(cat) or []
        if not cands:
            continue
        # 最新5件の中で高マージン (>=0.01) のサムネイルを優先、無ければ最新1件
        chosen = next((u for u, m in cands[:5] if m >= 0.01), cands[0][0])
        cat_thumbs[cat] = chosen

    return qualified, cat_thumbs
