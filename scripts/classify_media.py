#!/usr/bin/env python3
"""
[JA] Gist に保存されている投稿を SigLIP 2 (ONNX GPU/CPU) でポスト単位に 3 分類するスクリプト。
     分類カテゴリ:
       - "real"  : 実写系人物
       - "anime" : アニメ・イラスト系人物
       - "other" : どちらでもない（風景・物・動物・文字など）
[EN] Classifies Gist posts into 3 categories (real / anime / other) at post granularity
     using SigLIP 2 ONNX (CUDA / CPU).
"""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import parse_qsl, urlencode, urlparse, urlunparse

import numpy as np
import onnxruntime as ort
from PIL import Image
import requests
from requests.adapters import HTTPAdapter

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from append_to_gist import (
    fetch_gist_data,
    find_user_gist_entry,
    get_master_asset_path_for_platform,
    get_user_tweets,
    normalize_platform,
    validate_master_gist_update,
    write_master_gist_safely,
)
from gist_media_utils import (
    CATEGORIES,
    MIN_ACCOUNT_CAT_COUNT,
    MIN_ACCOUNT_CAT_RATIO,
    compute_account_category_metadata,
    create_http_session,
    fetch_favorites_json,
    load_env_defaults,
    resolve_platform_gists,
    resolve_target_accounts,
    to_fast_thumbnail_url,
)

MODEL_REPO = "onnx-community/siglip2-base-patch16-384-ONNX"
IMAGE_SIZE = 384
TEXT_MAX_LEN = 64

# SigLIP 2 向け小文字プロンプトアンサンブル
# 否定語 ("with no people") は SigLIP/CLIP で逆効果になるため使用せず、
# other はサブ概念ごとに同義プロンプト群を分けて最大値を取ることで fair なスコア比較を行う
PROMPT_GROUPS = {
    "real": [
        "a photo of a real person",
        "a portrait photograph of a real woman or man",
        "a real life photo of a person",
        "a selfie photo of a person",
        "a candid photograph of people",
    ],
    "anime": [
        "a 2d anime illustration of a character",
        "a 2d manga drawing of an anime character",
        "a cel shaded digital anime artwork of a character",
        "a 2d anime style character drawing",
        "a hand drawn 2d cartoon or comic character illustration",
    ],
    "other_scenery": [
        "a photograph of a landscape, nature, sky, or scenery",
        "a photo of a building, street view, or interior room",
        "an outdoor architecture or cityscape photograph",
    ],
    "other_food_object": [
        "a photograph of food, drinks, or a meal on a table",
        "a product photo of an object, gadget, or merchandise",
        "a still life photograph of everyday objects",
    ],
    "other_animal": [
        "a photograph of a dog, cat, or cute pet animal",
        "a wildlife photo of an animal or bird",
        "a close up photo of a pet animal",
    ],
    "other_text_ui": [
        "a screenshot of text, a document, or a written announcement",
        "a chart, infographic, financial graph, or presentation slide",
        "a screenshot of a website, app screen, or social media text",
        "a graphic banner, logo, or typography poster",
    ],
    "other_art_bg": [
        "an illustrated anime background scenery landscape",
        "a 2d digital painting of nature, sky, or architecture",
        "an abstract graphic artwork or pattern illustration",
    ],
}


def preprocess_pil_image(img):
    """PIL Image を SigLIP 2 用 (3, 384, 384) float32 [-1, 1] へ変換する"""
    if img.mode == "P":
        img = img.convert("RGBA")
    rgb = img.convert("RGB").resize((IMAGE_SIZE, IMAGE_SIZE), Image.Resampling.BILINEAR)
    arr = np.asarray(rgb, dtype=np.float32)
    arr = (arr / 255.0 - 0.5) / 0.5
    return np.transpose(arr, (2, 0, 1))


def score_embedding_batch(image_embs, group_text_embs):
    """
    正規化済み画像埋め込み [B, D] と各プロンプト群の正規化済みテキスト埋め込みから
    (category, margin, scores_dict) のリストを返す。
    """
    img_norm = image_embs / np.maximum(np.linalg.norm(image_embs, axis=-1, keepdims=True), 1e-8)

    group_scores = {}
    for gname, t_embs in group_text_embs.items():
        sims = img_norm @ t_embs.T  # [B, P]
        # 上位2プロンプト平均でサブタイプ多様性とノイズ耐性を両立
        k = min(2, sims.shape[1])
        topk = np.partition(sims, -k, axis=1)[:, -k:]
        group_scores[gname] = np.mean(topk, axis=1)

    s_real = group_scores["real"]
    s_anime = group_scores["anime"]
    other_keys = [k for k in group_scores if k.startswith("other")]
    s_other = np.max(np.stack([group_scores[k] for k in other_keys], axis=0), axis=0)

    stacked = np.stack([s_real, s_anime, s_other], axis=1)  # [B, 3]
    results = []
    for row in stacked:
        order = np.argsort(row)[::-1]
        best_idx = int(order[0])
        margin = float(row[order[0]] - row[order[1]])
        results.append({
            "cat": CATEGORIES[best_idx],
            "margin": round(margin, 4),
            "scores": {
                "real": round(float(row[0]), 4),
                "anime": round(float(row[1]), 4),
                "other": round(float(row[2]), 4),
            },
        })
    return results


class Siglip2OnnxClassifier:
    """SigLIP 2 (ONNX fp16) を用いた画像3分類器"""

    def __init__(self, repo_id=MODEL_REPO):
        from huggingface_hub import hf_hub_download
        from tokenizers import Tokenizer

        if hasattr(ort, "preload_dlls"):
            try:
                ort.preload_dlls()
            except Exception:
                pass

        tok_path = hf_hub_download(repo_id, "tokenizer.json", token=False)
        vis_path = hf_hub_download(repo_id, "onnx/vision_model_fp16.onnx", token=False)
        txt_path = hf_hub_download(repo_id, "onnx/text_model_fp16.onnx", token=False)

        opts = ort.SessionOptions()
        opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_BASIC
        providers = ["CUDAExecutionProvider", "CPUExecutionProvider"]

        # テキストプロンプト埋め込みを起動時に1回だけ算出してテキストモデルを解放
        tokenizer = Tokenizer.from_file(tok_path)
        pad_id = tokenizer.token_to_id("<pad>")
        eos_id = tokenizer.token_to_id("<eos>")
        if pad_id is None:
            pad_id = 0
        if eos_id is None:
            eos_id = 1

        txt_sess = ort.InferenceSession(txt_path, sess_options=opts, providers=providers)
        self.group_text_embs = {}
        for gname, prompts in PROMPT_GROUPS.items():
            batch_ids = []
            for p in prompts:
                ids = list(tokenizer.encode(p.lower()).ids)
                if len(ids) > TEXT_MAX_LEN:
                    ids = ids[: TEXT_MAX_LEN - 1] + [eos_id]
                elif eos_id not in ids:
                    ids = ids[: TEXT_MAX_LEN - 1] + [eos_id]
                if len(ids) < TEXT_MAX_LEN:
                    ids = ids + [pad_id] * (TEXT_MAX_LEN - len(ids))
                batch_ids.append(ids)
            arr = np.asarray(batch_ids, dtype=np.int64)
            embs = txt_sess.run(["pooler_output"], {"input_ids": arr})[0].astype(np.float32)
            embs = embs / np.maximum(np.linalg.norm(embs, axis=-1, keepdims=True), 1e-8)
            self.group_text_embs[gname] = embs
        del txt_sess

        self.vis_sess = ort.InferenceSession(vis_path, sess_options=opts, providers=providers)
        self.active_providers = self.vis_sess.get_providers()

    def classify_batch(self, pixel_batch):
        """pixel_batch: float32 ndarray [B, 3, 384, 384] -> 分類結果リスト"""
        embs = self.vis_sess.run(["pooler_output"], {"pixel_values": pixel_batch})[0].astype(np.float32)
        return score_embedding_batch(embs, self.group_text_embs)


def download_and_preprocess(session, post_id, url, timeout=10):
    thumb_url = to_fast_thumbnail_url(url)
    for target_url in (thumb_url, url) if thumb_url != url else (url,):
        try:
            r = session.get(target_url, timeout=timeout)
            if r.status_code == 200 and r.content:
                with Image.open(io.BytesIO(r.content)) as img:
                    return post_id, preprocess_pil_image(img), None
        except Exception as e:
            last_err = str(e)
            continue
        last_err = f"HTTP {r.status_code}"
    return post_id, None, last_err


def load_cache(path):
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def save_cache(path, cache):
    if not path:
        return
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cache, f, ensure_ascii=False)
    os.replace(tmp, path)


def evaluate_grouping_quality(account_cat_counts, margins):
    """グルーピング妥当性・分離度・アカウント純度の統計を集計する"""
    total_posts = sum(sum(c.values()) for c in account_cat_counts.values())
    global_counts = Counter()
    for c in account_cat_counts.values():
        global_counts.update(c)

    pure_accounts = 0       # 単一カテゴリが 90% 以上
    dominant_accounts = 0   # 単一カテゴリが 75% 以上 90% 未満
    mixed_accounts = 0      # 単一カテゴリが 75% 未満
    dominant_by_cat = Counter()
    presence_by_cat = Counter()
    presence_ge10pct_by_cat = Counter()

    for user, c in account_cat_counts.items():
        n = sum(c.values())
        if n == 0:
            continue
        top_cat, top_n = c.most_common(1)[0]
        purity = top_n / n
        dominant_by_cat[top_cat] += 1
        if purity >= 0.90:
            pure_accounts += 1
        elif purity >= 0.75:
            dominant_accounts += 1
        else:
            mixed_accounts += 1
        for cat, cnt in c.items():
            if cnt > 0:
                presence_by_cat[cat] += 1
            if (cnt / n) >= 0.10:
                presence_ge10pct_by_cat[cat] += 1

    margins_arr = np.asarray(margins, dtype=np.float32) if margins else np.asarray([0.0])
    low_margin = int(np.sum(margins_arr < 0.01))
    med_margin = int(np.sum((margins_arr >= 0.01) & (margins_arr < 0.03)))
    high_margin = int(np.sum(margins_arr >= 0.03))

    return {
        "total_accounts": len(account_cat_counts),
        "total_posts_classified": total_posts,
        "post_counts": {k: global_counts.get(k, 0) for k in CATEGORIES},
        "post_ratios": {
            k: round(global_counts.get(k, 0) / max(total_posts, 1) * 100, 1)
            for k in CATEGORIES
        },
        "account_purity": {
            "pure_ge90pct": pure_accounts,
            "dominant_75_90pct": dominant_accounts,
            "mixed_lt75pct": mixed_accounts,
        },
        "dominant_category_accounts": {k: dominant_by_cat.get(k, 0) for k in CATEGORIES},
        "any_post_presence_accounts": {k: presence_by_cat.get(k, 0) for k in CATEGORIES},
        "ge10pct_presence_accounts": {k: presence_ge10pct_by_cat.get(k, 0) for k in CATEGORIES},
        "margin_stats": {
            "p10": round(float(np.percentile(margins_arr, 10)), 4),
            "p50": round(float(np.percentile(margins_arr, 50)), 4),
            "p90": round(float(np.percentile(margins_arr, 90)), 4),
            "low_lt_0_01": low_margin,
            "mid_0_01_to_0_03": med_margin,
            "high_ge_0_03": high_margin,
        },
    }


def apply_categories_to_gists(
    platform,
    master_gist_id,
    master_filename,
    master_data,
    gist_cache,
    targets,
    post_results,
):
    """分類結果を子 Gist の各投稿 (cat) と Master Gist の user_gists (cats, cat_thumbs) へ安全に書き込む"""
    # 対象子Gistごとにユーザー一覧をまとめる
    gid_to_users = {}
    for username, gid in targets:
        gid_to_users.setdefault(gid, []).append(username)

    user_meta_map = {}
    updated_child_count = 0
    total_gids = len(gid_to_users)
    print(f"☁️ Re-fetching & patching {total_gids} child Gist(s) safely...")

    for idx, (gid, usernames) in enumerate(gid_to_users.items(), 1):
        # 長時間推論中にクロールされた新規ポストを消さないよう、書き込み直前に最新の子Gistを再取得する
        try:
            fresh_fn, fresh_data = fetch_gist_data(gid)
        except Exception as e:
            print(f"⚠️ Failed re-fetching child Gist {gid}: {e}", file=sys.stderr)
            ginfo = gist_cache.get(gid)
            if not ginfo:
                continue
            fresh_fn, fresh_data = ginfo["filename"], ginfo["data"]

        changed = False
        for username in usernames:
            tweets = get_user_tweets(fresh_data, username)
            if not tweets:
                continue
            for t in tweets:
                tid = str(t.get("id_str") or t.get("id") or "")
                res = post_results.get(tid)
                cat = res["cat"] if res else t.get("cat")
                if cat in CATEGORIES and t.get("cat") != cat:
                    t["cat"] = cat
                    changed = True
            cats, cat_thumbs = compute_account_category_metadata(tweets, post_results)
            if cats:
                user_meta_map[username] = (cats, cat_thumbs)

        if changed:
            fd, tmp = tempfile.mkstemp(suffix=".json")
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    json.dump(fresh_data, f, ensure_ascii=False, indent=2)
                res = subprocess.run(
                    ["gh", "gist", "edit", gid, "-f", fresh_fn, tmp],
                    capture_output=True,
                    text=True,
                )
                if res.returncode != 0:
                    print(f"⚠️ Failed to update child Gist {gid}: {res.stderr.strip()}", file=sys.stderr)
                else:
                    updated_child_count += 1
            finally:
                if os.path.exists(tmp):
                    os.unlink(tmp)
        if idx % 20 == 0 or idx == total_gids:
            print(f"  [{idx}/{total_gids}] child Gists processed (updated={updated_child_count}).")

    # Master Gist の user_gists に cats / cat_thumbs を反映（最新 Master を再フェッチして競合防止）
    fresh_filename, fresh_master = fetch_gist_data(master_gist_id)
    initial_user_gists = dict(fresh_master.get("user_gists", {}))
    ug = fresh_master.get("user_gists", {})
    master_changed = False
    for username, (cats, cat_thumbs) in user_meta_map.items():
        canon, entry = find_user_gist_entry(ug, username)
        if not canon or entry is None:
            continue
        if isinstance(entry, dict):
            if entry.get("cats") != cats or entry.get("cat_thumbs") != cat_thumbs:
                updated = dict(entry)
                updated["cats"] = cats
                if cat_thumbs:
                    updated["cat_thumbs"] = cat_thumbs
                else:
                    updated.pop("cat_thumbs", None)
                ug[canon] = updated
                master_changed = True
        else:
            new_entry = {"gist_id": str(entry), "priority_updated_at": 0, "cats": cats}
            if cat_thumbs:
                new_entry["cat_thumbs"] = cat_thumbs
            ug[canon] = new_entry
            master_changed = True

    if master_changed:
        ok, err = validate_master_gist_update(initial_user_gists, fresh_master, platform=platform)
        if not ok:
            print(f"🚨 ABORTED Master Gist update: {err}", file=sys.stderr)
            sys.exit(1)
        write_master_gist_safely(
            master_gist_id,
            fresh_filename,
            fresh_master,
            get_master_asset_path_for_platform(platform),
        )
        print("✅ Master Gist updated with category metadata (cats & cat_thumbs).")
    else:
        print("ℹ️ Master Gist category metadata unchanged.")


def parse_args():
    p = argparse.ArgumentParser(
        description="Classify Gist posts into real / anime / other using SigLIP 2 ONNX"
    )
    p.add_argument("--platform", default="x", choices=["x", "instagram", "tiktok"])
    p.add_argument("--scope", default="pinned", choices=["pinned", "favorites"])
    p.add_argument("--sample-per-account", type=int, default=0, help="Limit posts per account (0 = all)")
    p.add_argument("--max-accounts", type=int, default=0, help="Limit number of accounts (0 = all)")
    p.add_argument("--batch-size", type=int, default=32)
    p.add_argument("--workers", type=int, default=16)
    p.add_argument("--cache-file", default=None)
    p.add_argument("--report-json", default=None)
    p.add_argument("--force", action="store_true", help="Ignore existing cat / cache and re-classify")
    p.add_argument("--apply", action="store_true", help="Write classifications back to child/Master Gists (default: dry-run)")
    p.add_argument("--sync-master-only", action="store_true", help="Skip inference & child Gist writes; rebuild Master Gist cats/cat_thumbs from existing child Gist cat tags")
    return p.parse_args()


def main():
    args = parse_args()
    load_env_defaults()
    platform = normalize_platform(args.platform)
    master_id, fav_id = resolve_platform_gists(platform)
    if not master_id or not fav_id:
        print("❌ Error: MASTER_GIST_ID and FAVORITE_GIST_ID are required.", file=sys.stderr)
        sys.exit(1)

    cache_path = args.cache_file or os.path.join("data", f"classify_cache_{platform}.json")
    cache = {} if args.force else load_cache(cache_path)

    print(f"🚀 Loading Master Gist & Favorites (platform={platform}, scope={args.scope}, apply={args.apply})...")
    master_filename, master_data = fetch_gist_data(master_id)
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
        done = 0
        for fut in as_completed(futs):
            gid = futs[fut]
            done += 1
            try:
                fn, data = fut.result()
                gist_cache[gid] = {"filename": fn, "data": data}
            except Exception as e:
                print(f"⚠️ Failed fetching child Gist {gid}: {e}", file=sys.stderr)
            if done % 25 == 0 or done == len(unique_gids):
                print(f"  [{done}/{len(unique_gids)}] child Gists fetched.")

    # 分類対象ポストの収集（均等サンプリング対応）
    work_items = []  # (username, post_id, media_url)
    account_posts = {}
    reused_count = 0
    for username, gid in targets:
        ginfo = gist_cache.get(gid)
        if not ginfo:
            continue
        tweets = get_user_tweets(ginfo["data"], username)
        media_tweets = [t for t in tweets if (t.get("media_urls") or [])]
        if args.sample_per_account > 0 and len(media_tweets) > args.sample_per_account:
            step = len(media_tweets) / args.sample_per_account
            media_tweets = [media_tweets[int(i * step)] for i in range(args.sample_per_account)]

        account_posts[username] = []
        for t in media_tweets:
            tid = str(t.get("id_str") or t.get("id") or "")
            if not tid:
                continue
            account_posts[username].append(tid)
            if not args.force and (tid in cache or t.get("cat") in CATEGORIES):
                if tid not in cache and t.get("cat") in CATEGORIES:
                    cache[tid] = {"cat": t["cat"], "margin": 0.0, "scores": {}}
                reused_count += 1
                continue
            work_items.append((username, tid, t["media_urls"][0]))

    print(f"🖼️ Posts to classify: {len(work_items)} (reused from cache/Gist: {reused_count})")

    if args.sync_master_only:
        print("🔄 Syncing Master Gist cats & cat_thumbs from existing child Gist cat tags (no inference)...")
        user_meta_map = {}
        for username, gid in targets:
            ginfo = gist_cache.get(gid)
            if not ginfo:
                continue
            tweets = get_user_tweets(ginfo["data"], username)
            cats, cat_thumbs = compute_account_category_metadata(tweets, cache)
            if cats:
                user_meta_map[username] = (cats, cat_thumbs)
        fresh_filename, fresh_master = fetch_gist_data(master_id)
        initial_user_gists = dict(fresh_master.get("user_gists", {}))
        ug = fresh_master.get("user_gists", {})
        master_changed = False
        for username, (cats, cat_thumbs) in user_meta_map.items():
            canon, entry = find_user_gist_entry(ug, username)
            if not canon or entry is None:
                continue
            if isinstance(entry, dict):
                if entry.get("cats") != cats or entry.get("cat_thumbs") != cat_thumbs:
                    updated = dict(entry)
                    updated["cats"] = cats
                    if cat_thumbs:
                        updated["cat_thumbs"] = cat_thumbs
                    else:
                        updated.pop("cat_thumbs", None)
                    ug[canon] = updated
                    master_changed = True
            else:
                new_entry = {"gist_id": str(entry), "priority_updated_at": 0, "cats": cats}
                if cat_thumbs:
                    new_entry["cat_thumbs"] = cat_thumbs
                ug[canon] = new_entry
                master_changed = True
        print(f"📋 Computed category metadata for {len(user_meta_map)} account(s).")
        if not args.apply:
            print("🔍 Dry-run mode: pass --apply with --sync-master-only to write Master Gist.")
            return
        if master_changed:
            ok, err = validate_master_gist_update(initial_user_gists, fresh_master, platform=platform)
            if not ok:
                print(f"🚨 ABORTED Master Gist update: {err}", file=sys.stderr)
                sys.exit(1)
            write_master_gist_safely(
                master_id,
                fresh_filename,
                fresh_master,
                get_master_asset_path_for_platform(platform),
            )
            print("✅ Master Gist synced with category metadata (cats & cat_thumbs).")
        else:
            print("ℹ️ Master Gist category metadata already up-to-date.")
        return

    t_start = time.time()
    failed_downloads = 0
    if work_items:
        print("🧠 Initializing SigLIP 2 ONNX model...")
        clf = Siglip2OnnxClassifier()
        print(f"✅ Model ready. Providers: {clf.active_providers}")

        http_sess = create_http_session(pool_size=max(args.workers + 4, 16))
        processed = 0
        chunk_size = max(args.batch_size * 4, 64)

        for offset in range(0, len(work_items), chunk_size):
            chunk = work_items[offset : offset + chunk_size]
            downloaded = []
            with ThreadPoolExecutor(max_workers=args.workers) as ex:
                futs = [
                    ex.submit(download_and_preprocess, http_sess, tid, url)
                    for _, tid, url in chunk
                ]
                for fut in as_completed(futs):
                    tid, arr, err = fut.result()
                    if arr is not None:
                        downloaded.append((tid, arr))
                    else:
                        failed_downloads += 1

            for b in range(0, len(downloaded), args.batch_size):
                sub = downloaded[b : b + args.batch_size]
                batch_arr = np.stack([x[1] for x in sub], axis=0)
                preds = clf.classify_batch(batch_arr)
                for (tid, _), pred in zip(sub, preds):
                    cache[tid] = pred

            processed += len(chunk)
            elapsed = max(time.time() - t_start, 0.001)
            rate = processed / elapsed
            if processed % (chunk_size * 2) == 0 or processed == len(work_items):
                print(f"  [{processed}/{len(work_items)}] {rate:.1f} posts/s (failed={failed_downloads})")
                save_cache(cache_path, cache)

        save_cache(cache_path, cache)

    # 集計・品質評価
    account_cat_counts = {}
    margins = []
    for username, tids in account_posts.items():
        c = Counter()
        for tid in tids:
            entry = cache.get(tid)
            if entry and entry.get("cat") in CATEGORIES:
                c[entry["cat"]] += 1
                if entry.get("margin", 0.0) > 0:
                    margins.append(entry["margin"])
        account_cat_counts[username] = c

    summary = evaluate_grouping_quality(account_cat_counts, margins)
    summary["failed_downloads"] = failed_downloads
    summary["elapsed_seconds"] = round(time.time() - t_start, 1)

    print("\n================ CLASSIFICATION SUMMARY ================")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    print("========================================================")

    if args.report_json:
        with open(args.report_json, "w", encoding="utf-8") as f:
            json.dump(summary, f, ensure_ascii=False, indent=2)

    if args.apply:
        apply_categories_to_gists(
            platform,
            master_id,
            master_filename,
            master_data,
            gist_cache,
            targets,
            cache,
        )
    else:
        print("🔍 Dry-run mode: no Gists were modified. Pass --apply to write results.")


if __name__ == "__main__":
    main()
