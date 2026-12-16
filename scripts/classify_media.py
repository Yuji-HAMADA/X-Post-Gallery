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
import queue
import re
import subprocess
import sys
import tempfile
import threading
import time

import numpy as np
import onnxruntime as ort
from PIL import Image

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


def extract_rate_limit_retry_after(err_str):
    """
    [JA] patch_gist_file が返す RATE_LIMIT エラー文字列から Retry-After 秒数を抽出する（未指定なら 0）。
    [EN] Extracts Retry-After seconds from a RATE_LIMIT error string (returns 0 if absent).
    """
    if not err_str:
        return 0
    m = re.search(r"retry_after=(\d+)", str(err_str))
    return int(m.group(1)) if m else 0


def append_edit_timestamp(edit_log_file, ts=None):
    """
    [JA] スライディングウィンドウ集計用に子 Gist PATCH 完了時刻 (Unix 秒) を追記する。
    [EN] Appends a Unix timestamp for each completed child Gist PATCH for sliding-window pacing.
    """
    if not edit_log_file:
        return
    try:
        parent = os.path.dirname(os.path.abspath(edit_log_file))
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(edit_log_file, "a", encoding="utf-8") as f:
            f.write(f"{int(ts if ts is not None else time.time())}\n")
    except Exception as e:
        print(f"⚠️ Failed writing edit timestamp to {edit_log_file}: {e}", file=sys.stderr)


def patch_gist_file(gid, filename, data, session=None, max_retries=2):
    """
    [JA] GitHub Gist の指定ファイルを更新する。GITHUB_TOKEN/GH_TOKEN がある場合は
         REST API PATCH (keep-alive) で更新し、一時的な 429 / 5xx はリトライする。
         Gist 編集の二次レート制限 (約100件/時間) に当たった場合は呼び出し元が即中断して
         ウィンドウ回復待ちできるようエラー文字列を返す。
    [EN] Updates a GitHub Gist file via REST API PATCH with bounded retry, falling back to gh CLI.
    """
    content_str = json.dumps(data, ensure_ascii=False, separators=(",", ":"))
    token = (os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or "").strip()
    if token:
        sess = session or create_http_session(pool_size=4)
        own_sess = session is None
        url = f"https://api.github.com/gists/{gid}"
        headers = {
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        payload = {"files": {filename: {"content": content_str}}}
        last_err = ""
        try:
            for attempt in range(max_retries + 1):
                try:
                    r = sess.patch(url, headers=headers, json=payload, timeout=60)
                    if 200 <= r.status_code < 300:
                        return True, ""
                    last_err = f"HTTP {r.status_code}: {r.text[:200]}"
                    is_rate_limit = r.status_code == 429 or (
                        r.status_code == 403 and "rate limit" in r.text.lower()
                    )
                    if is_rate_limit:
                        retry_after = r.headers.get("Retry-After")
                        retry_after_sec = (
                            int(retry_after)
                            if (retry_after and retry_after.isdigit())
                            else 0
                        )
                        wait_s = float(retry_after_sec) if retry_after_sec > 0 else 30.0
                        if attempt < max_retries:
                            print(
                                f"⏳ GitHub secondary rate limit on {gid}. Waiting {wait_s:.0f}s (retry {attempt + 1}/{max_retries})...",
                                file=sys.stderr,
                            )
                            time.sleep(wait_s)
                            continue
                        rl_tag = (
                            f"RATE_LIMIT(retry_after={retry_after_sec})"
                            if retry_after_sec > 0
                            else "RATE_LIMIT"
                        )
                        return False, f"{rl_tag}: {last_err}"
                    elif r.status_code in (500, 502, 503, 504):
                        if attempt < max_retries:
                            time.sleep(min(30.0, 2.0 ** (attempt + 1)))
                            continue
                    return False, last_err
                except Exception as e:
                    last_err = str(e)
                    if attempt < max_retries:
                        time.sleep(min(30.0, 2.0 ** (attempt + 1)))
                        continue
                    return False, last_err
        finally:
            if own_sess:
                sess.close()
        return False, last_err

    fd, tmp = tempfile.mkstemp(suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content_str)
        res = subprocess.run(
            ["gh", "gist", "edit", gid, "-f", filename, tmp],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            return False, res.stderr.strip()
        return True, ""
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def apply_categories_to_gists(
    platform,
    master_gist_id,
    master_filename,
    master_data,
    gist_cache,
    targets,
    post_results,
    apply_workers=1,
    apply_delay=1.5,
    skip_refetch=False,
    max_child_gists=0,
    edit_log_file=None,
):
    """分類結果を子 Gist の各投稿 (cat) と Master Gist の user_gists (cats, cat_thumbs) へ安全に書き込む"""
    # 対象子Gistごとにユーザー一覧をまとめる
    gid_to_users = {}
    for username, gid in targets:
        gid_to_users.setdefault(gid, []).append(username)

    user_meta_map = {}
    user_meta_lock = threading.Lock()
    updated_child_count = 0
    failed_child_count = 0
    rate_limit_stopped = False
    retry_after_sec = 0
    total_gids = len(gid_to_users)
    mode_label = "Patching (skip-refetch)" if skip_refetch else "Re-fetching & patching"
    workers = max(1, min(int(apply_workers), max(total_gids, 1)))
    cap_label = f", cap={max_child_gists}" if max_child_gists > 0 else ""
    print(f"☁️ {mode_label} {total_gids} child Gist(s) (workers={workers}, delay={apply_delay}s{cap_label})...")

    t_apply = time.time()
    api_sess = create_http_session(pool_size=max(workers + 2, 4))

    def _process_one_gist(gid, usernames):
        if skip_refetch and gid in gist_cache:
            ginfo = gist_cache[gid]
            fresh_fn, fresh_data = ginfo["filename"], ginfo["data"]
        else:
            # 長時間推論中にクロールされた新規ポストを消さないよう、書き込み直前に最新の子Gistを再取得する
            try:
                fresh_fn, fresh_data = fetch_gist_data(gid)
            except Exception as e:
                print(f"⚠️ Failed re-fetching child Gist {gid}: {e}", file=sys.stderr)
                ginfo = gist_cache.get(gid)
                if not ginfo:
                    return False, True, False, 0
                fresh_fn, fresh_data = ginfo["filename"], ginfo["data"]

        changed = False
        local_meta = {}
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
                local_meta[username] = (cats, cat_thumbs)

        if changed:
            ok, err = patch_gist_file(gid, fresh_fn, fresh_data, session=api_sess)
            if not ok:
                # 子Gist更新が失敗した場合、Master Gist に cats を登録しない（不整合防止）
                print(f"⚠️ Failed to update child Gist {gid}: {err}", file=sys.stderr)
                is_rl = err.startswith("RATE_LIMIT") or "rate limit" in err.lower()
                return False, True, is_rl, extract_rate_limit_retry_after(err)
            append_edit_timestamp(edit_log_file)
            if apply_delay > 0:
                time.sleep(apply_delay)

        if local_meta:
            with user_meta_lock:
                user_meta_map.update(local_meta)

        return changed, False, False, 0

    try:
        if workers == 1:
            for idx, (gid, usernames) in enumerate(gid_to_users.items(), 1):
                if max_child_gists > 0 and updated_child_count >= max_child_gists:
                    print(
                        f"⏸️ Reached --max-child-gists cap ({max_child_gists}) to stay within "
                        "GitHub's ~100 Gist edits/hour secondary limit. Committing progress to Master Gist."
                    )
                    break
                updated, failed, is_rl, ra_sec = _process_one_gist(gid, usernames)
                if updated:
                    updated_child_count += 1
                if failed:
                    failed_child_count += 1
                if ra_sec > retry_after_sec:
                    retry_after_sec = ra_sec
                if idx % 20 == 0 or idx == total_gids:
                    elapsed = max(time.time() - t_apply, 0.001)
                    print(
                        f"  [{idx}/{total_gids}] child Gists processed "
                        f"(updated={updated_child_count}, failed={failed_child_count}, {elapsed:.1f}s)."
                    )
                if is_rl:
                    rate_limit_stopped = True
                    print(
                        "🛑 Hit GitHub Gist-edit secondary rate limit (~100 edits/hour). "
                        "Stopping remaining child Gist PATCHes now and committing completed updates to Master Gist.",
                        file=sys.stderr,
                    )
                    break
        else:
            with ThreadPoolExecutor(max_workers=workers) as ex:
                futs = {
                    ex.submit(_process_one_gist, gid, usernames): gid
                    for gid, usernames in gid_to_users.items()
                }
                for idx, fut in enumerate(as_completed(futs), 1):
                    updated, failed, is_rl, ra_sec = fut.result()
                    if updated:
                        updated_child_count += 1
                    if failed:
                        failed_child_count += 1
                    if ra_sec > retry_after_sec:
                        retry_after_sec = ra_sec
                    if is_rl:
                        rate_limit_stopped = True
                    if idx % 20 == 0 or idx == total_gids:
                        elapsed = max(time.time() - t_apply, 0.001)
                        print(
                            f"  [{idx}/{total_gids}] child Gists processed "
                            f"(updated={updated_child_count}, failed={failed_child_count}, {elapsed:.1f}s)."
                        )
    finally:
        api_sess.close()

    print(
        f"📌 Child Gist summary: updated={updated_child_count}, "
        f"failed={failed_child_count}, rate_limit_stopped={rate_limit_stopped}, "
        f"retry_after={retry_after_sec}"
    )

    # Master Gist の user_gists に cats / cat_thumbs を反映（最新 Master を再フェッチして競合防止）
    fresh_filename, fresh_master = fetch_gist_data(master_gist_id)
    initial_user_gists = dict(fresh_master.get("user_gists", {}))
    ug = fresh_master.get("user_gists", {})
    master_changed, touched_master_users = _apply_user_meta_to_master_user_gists(
        ug, user_meta_map
    )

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
            touched_users=touched_master_users,
            platform=platform,
        )
        print("✅ Master Gist updated with category metadata (cats & cat_thumbs).")
    else:
        print("ℹ️ Master Gist category metadata unchanged.")


def make_lazy_classify_batch_fn(classifier_cls=None):
    """
    [JA] 最初の有効画像バッチが到着した時点で初めて ONNX モデルを初期化するラッパーを返す。
         全件ダウンロード失敗 (404 等) のリトライ時に不要なモデル起動・HF Hub 通信を省く。
    [EN] Returns a classify_batch wrapper that lazily instantiates the ONNX classifier on first valid batch.
    """
    cls = classifier_cls or Siglip2OnnxClassifier
    holder = [None]

    def _classify_batch(pixel_batch):
        if holder[0] is None:
            holder[0] = cls()
        return holder[0].classify_batch(pixel_batch)

    return _classify_batch


def run_classification_pipeline(
    work_items,
    classify_batch_fn,
    cache,
    *,
    batch_size=48,
    workers=32,
    download_fn=None,
    cache_path=None,
    cache_save_interval=30.0,
    log_every=500,
):
    """
    [JA] ダウンロード・前処理（複数ワーカースレッド）と GPU 推論（メインスレッド）を
         有界キューで並列パイプライン実行する。チャンク待ちバリアを排除し、キャッシュ保存も
         時間/件数ベースで間引くことで GPU 稼働率を最大化する。
    [EN] Producer-consumer pipeline overlapping HTTP download/preprocessing with GPU batch inference.
    """
    total = len(work_items)
    if total == 0:
        return 0

    t_start = time.time()
    last_save_time = t_start
    unsaved_updates = 0
    processed = 0
    failed_downloads = 0
    next_log_at = log_every

    item_iter = iter(work_items)
    iter_lock = threading.Lock()
    stop_event = threading.Event()
    result_queue = queue.Queue(maxsize=max(batch_size * 4, 128))
    sentinel = object()

    num_workers = max(1, min(int(workers), total))

    def _worker():
        sess = create_http_session(pool_size=4) if download_fn is None else None
        fn = download_fn or download_and_preprocess
        try:
            while not stop_event.is_set():
                with iter_lock:
                    try:
                        _, tid, url = next(item_iter)
                    except StopIteration:
                        break
                try:
                    res = fn(sess, tid, url)
                except Exception as e:
                    res = (tid, None, str(e))
                while not stop_event.is_set():
                    try:
                        result_queue.put(res, timeout=0.5)
                        break
                    except queue.Full:
                        continue
        finally:
            if sess is not None:
                sess.close()
            while True:
                try:
                    result_queue.put(sentinel, timeout=0.5)
                    break
                except queue.Full:
                    if stop_event.is_set():
                        break

    threads = [threading.Thread(target=_worker, daemon=True) for _ in range(num_workers)]
    for th in threads:
        th.start()

    pending = []

    def _flush_batch():
        nonlocal unsaved_updates, last_save_time
        if not pending:
            return
        batch_arr = np.stack([x[1] for x in pending], axis=0)
        preds = classify_batch_fn(batch_arr)
        for (tid, _), pred in zip(pending, preds):
            cache[tid] = pred
        unsaved_updates += len(pending)
        pending.clear()
        now = time.time()
        if cache_path and unsaved_updates > 0 and (
            unsaved_updates >= 2000 or (now - last_save_time) >= cache_save_interval
        ):
            save_cache(cache_path, cache)
            unsaved_updates = 0
            last_save_time = now

    finished_workers = 0
    try:
        while finished_workers < num_workers:
            item = result_queue.get()
            if item is sentinel:
                finished_workers += 1
                continue
            tid, arr, err = item
            processed += 1
            if arr is not None:
                pending.append((tid, arr))
                if len(pending) >= batch_size:
                    _flush_batch()
            else:
                failed_downloads += 1

            if processed >= next_log_at or processed == total:
                elapsed = max(time.time() - t_start, 0.001)
                rate = processed / elapsed
                print(
                    f"  [{processed}/{total}] {rate:.1f} posts/s "
                    f"(failed={failed_downloads}, q={result_queue.qsize()})"
                )
                while next_log_at <= processed:
                    next_log_at += log_every

        _flush_batch()
    except KeyboardInterrupt:
        stop_event.set()
        if cache_path and unsaved_updates > 0:
            save_cache(cache_path, cache)
        raise
    finally:
        stop_event.set()
        for th in threads:
            th.join(timeout=2.0)

    if cache_path and unsaved_updates > 0:
        save_cache(cache_path, cache)

    return failed_downloads


def fetch_child_gists_parallel(unique_gids, *, fetch_gist_fn=None, max_workers=6):
    """
    [JA] 一意な子 Gist ID 群を並列取得し {gid: {"filename": fn, "data": data}} を返す。
    [EN] Fetches unique child Gists in parallel and returns a {gid: {filename, data}} cache.
    """
    _fetch = fetch_gist_fn or fetch_gist_data
    print(f"📥 Fetching {len(unique_gids)} unique child Gist(s)...")
    gist_cache = {}
    with ThreadPoolExecutor(max_workers=max_workers) as ex:
        futs = {ex.submit(_fetch, gid): gid for gid in unique_gids}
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
    return gist_cache


def filter_active_user_tweets(child_data, username):
    """
    [JA] 子 Gist から指定ユーザーの投稿一覧を取得し、deleted_ids に含まれる削除済み投稿を除外して返す。
    [EN] Returns a user's tweets from child_data excluding any IDs listed in deleted_ids.
    """
    raw_tweets = get_user_tweets(child_data, username)
    deleted_ids_set = {str(x) for x in (child_data.get("deleted_ids") or []) if x}
    if not deleted_ids_set:
        return list(raw_tweets)
    return [
        t
        for t in raw_tweets
        if str(t.get("id_str") or t.get("id") or "") not in deleted_ids_set
    ]


def _apply_user_meta_to_master_user_gists(ug, user_meta_map):
    """
    [JA] Master Gist の user_gists 辞書へ cats / cat_thumbs をインプレース反映し、
         (変更有無, 更新対象ユーザー集合) を返す。
    """
    master_changed = False
    touched_users = set()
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
                touched_users.add(canon)
        else:
            new_entry = {"gist_id": str(entry), "priority_updated_at": 0, "cats": cats}
            if cat_thumbs:
                new_entry["cat_thumbs"] = cat_thumbs
            ug[canon] = new_entry
            master_changed = True
            touched_users.add(canon)
    return master_changed, touched_users


def apply_classification_and_prune_to_tweets(
    tweets,
    post_results,
    *,
    target_id_set=None,
    force=False,
):
    """
    [JA] 1アカウント分の投稿一覧へ分類結果 (post_results) を適用し、
         'other' 判定ポストを除外した結果を返す（残存 0 件になる場合は空回避のため全件保持）。
         - target_id_set=None の場合は全投稿を対象
         - target_id_set が指定された場合は該当 ID のみを分類・削除対象とする
    [EN] Applies classification results to a user's tweet list and prunes 'other' posts
         (preserving all posts if pruning would leave 0 posts).
    """
    if not tweets:
        return {
            "kept_tweets": [],
            "pruned_ids": [],
            "classified_count": 0,
            "cats": [],
            "cat_thumbs": {},
            "kept_all_to_avoid_empty": False,
            "changed": False,
            "modified": False,
        }

    candidate_kept = []
    candidate_pruned_ids = []
    all_tagged = []
    post_results_kept = {}
    post_results_all = {}
    classified_count = 0
    changed = False

    for t in tweets:
        if not isinstance(t, dict):
            candidate_kept.append(t)
            all_tagged.append(t)
            continue
        tid = str(t.get("id_str") or t.get("id") or "")
        in_scope = (target_id_set is None) or (tid in target_id_set)
        res_entry = post_results.get(tid) if tid else None
        res_cat = res_entry.get("cat") if isinstance(res_entry, dict) else None
        existing_cat = t.get("cat") if (not force and t.get("cat") in CATEGORIES) else None
        cat = res_cat if res_cat in CATEGORIES else existing_cat
        res_obj = (
            res_entry
            if (isinstance(res_entry, dict) and res_entry.get("cat") in CATEGORIES)
            else ({"cat": cat} if cat else None)
        )

        nt = dict(t)
        if in_scope and cat in CATEGORIES:
            classified_count += 1
            if nt.get("cat") != cat:
                nt["cat"] = cat
                changed = True

        all_tagged.append(nt)
        if tid and res_obj:
            post_results_all[tid] = res_obj

        if in_scope and cat == "other":
            if tid:
                candidate_pruned_ids.append(tid)
            changed = True
            continue

        candidate_kept.append(nt)
        if tid and res_obj:
            post_results_kept[tid] = res_obj

    if candidate_pruned_ids and len(candidate_kept) == 0:
        cats, cat_thumbs = compute_account_category_metadata(all_tagged, post_results_all)
        return {
            "kept_tweets": all_tagged,
            "pruned_ids": [],
            "classified_count": classified_count,
            "cats": cats,
            "cat_thumbs": cat_thumbs,
            "kept_all_to_avoid_empty": True,
            "changed": changed,
            "modified": changed,
        }

    cats, cat_thumbs = compute_account_category_metadata(candidate_kept, post_results_kept)
    any_change = changed or bool(candidate_pruned_ids)
    return {
        "kept_tweets": candidate_kept,
        "pruned_ids": candidate_pruned_ids,
        "classified_count": classified_count,
        "cats": cats,
        "cat_thumbs": cat_thumbs,
        "kept_all_to_avoid_empty": False,
        "changed": any_change,
        "modified": any_change,
    }


def classify_and_prune_user_tweets(
    tweets,
    *,
    username="",
    target_ids=None,
    platform="x",
    cache_path=None,
    classifier=None,
    download_fn=None,
    batch_size=32,
    workers=16,
    cache_dict=None,
):
    """
    [JA] 単一ユーザーの投稿リストに real / anime / other 分類を適用し、
         other に分類された投稿を自動削除する（残存 0 件になる場合は安全のため削除せず維持）。
         - target_ids=None の場合は全投稿を対象（--fetch-all 向け）
         - target_ids が指定された場合は該当 ID のみを分類・削除対象とする
    [EN] Classifies a single user's tweets into real/anime/other and auto-prunes 'other' posts
         (keeps all posts intact if pruning would leave 0 posts).
    """
    if not tweets:
        return {
            "kept_tweets": [],
            "pruned_ids": [],
            "classified_count": 0,
            "cats": [],
            "cat_thumbs": {},
            "kept_all_to_avoid_empty": False,
            "modified": False,
        }

    norm_platform = normalize_platform(platform)
    resolved_cache_path = cache_path
    if resolved_cache_path is None and cache_dict is None:
        resolved_cache_path = os.path.join(
            os.path.dirname(SCRIPT_DIR), "data", f"classify_cache_{norm_platform}.json"
        )
    cache = cache_dict if cache_dict is not None else load_cache(resolved_cache_path)

    target_id_set = (
        {str(x) for x in target_ids if x}
        if target_ids is not None
        else None
    )

    work_items = []
    seen_work_ids = set()
    for t in tweets:
        tid = str(t.get("id_str") or t.get("id") or "")
        if not tid:
            continue
        if target_id_set is not None and tid not in target_id_set:
            continue
        cached_entry = cache.get(tid)
        cached_cat = cached_entry.get("cat") if isinstance(cached_entry, dict) else None
        if cached_cat in CATEGORIES or t.get("cat") in CATEGORIES:
            continue
        media_urls = t.get("media_urls") or []
        if media_urls and tid not in seen_work_ids:
            seen_work_ids.add(tid)
            work_items.append((username, tid, media_urls[0]))

    if work_items:
        classify_fn = (
            classifier.classify_batch
            if classifier is not None
            else make_lazy_classify_batch_fn(Siglip2OnnxClassifier)
        )
        run_classification_pipeline(
            work_items,
            classify_fn,
            cache,
            batch_size=batch_size,
            workers=workers,
            download_fn=download_fn,
            cache_path=resolved_cache_path,
            log_every=200,
        )

    return apply_classification_and_prune_to_tweets(
        tweets,
        cache,
        target_id_set=target_id_set,
        force=False,
    )


def parse_args():
    p = argparse.ArgumentParser(
        description="Classify Gist posts into real / anime / other using SigLIP 2 ONNX"
    )
    p.add_argument("--platform", default="x", choices=["x", "instagram", "tiktok"])
    p.add_argument("--scope", default="pinned", choices=["pinned", "favorites", "users"])
    p.add_argument("--skip-classified", action="store_true", help="Skip accounts that already have cats in Master Gist")
    p.add_argument("--sample-per-account", type=int, default=0, help="Limit posts per account (0 = all)")
    p.add_argument("--max-accounts", type=int, default=0, help="Limit number of accounts (0 = all)")
    p.add_argument("--batch-size", type=int, default=48)
    p.add_argument("--workers", type=int, default=32)
    p.add_argument("--apply-workers", type=int, default=1, help="Parallel workers for patching child Gists (default: 1 to avoid GitHub secondary rate limits)")
    p.add_argument("--apply-delay", type=float, default=1.5, help="Delay seconds between child Gist PATCH requests (default: 1.5)")
    p.add_argument("--max-child-gists", type=int, default=0, help="Max child Gist PATCHes per run (0 = unlimited; e.g. 90 to stay under GitHub's ~100 Gist edits/hour limit)")
    p.add_argument("--edit-log-file", default=None, help="Append Unix timestamp of each completed child Gist PATCH to this file for sliding-window pacing")
    p.add_argument("--skip-refetch", action="store_true", help="Skip re-fetching child Gists before patching (safe when crawler is stopped)")
    p.add_argument("--cache-save-interval", type=float, default=30.0, help="Seconds between cache file flushes")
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
    needs_favorites = args.scope in ("pinned", "favorites")
    if not master_id or (needs_favorites and not fav_id):
        print("❌ Error: MASTER_GIST_ID (and FAVORITE_GIST_ID for pinned/favorites) are required.", file=sys.stderr)
        sys.exit(1)

    cache_path = args.cache_file or os.path.join("data", f"classify_cache_{platform}.json")
    cache = {} if args.force else load_cache(cache_path)

    print(
        f"🚀 Loading Master Gist (platform={platform}, scope={args.scope}, "
        f"skip_classified={args.skip_classified}, apply={args.apply})..."
    )
    master_filename, master_data = fetch_gist_data(master_id)
    fav_data = fetch_favorites_json(fav_id) if needs_favorites else None
    all_targets = resolve_target_accounts(
        master_data,
        fav_data,
        scope=args.scope,
        skip_classified=args.skip_classified,
    )
    total_remaining = len(all_targets)
    targets = all_targets[: args.max_accounts] if args.max_accounts > 0 else all_targets
    print(f"📋 Target accounts: {len(targets)} (remaining in scope: {total_remaining})")

    unique_gids = list(dict.fromkeys(gid for _, gid in targets))
    gist_cache = fetch_child_gists_parallel(unique_gids, fetch_gist_fn=fetch_gist_data)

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
        master_changed, touched_sync_users = _apply_user_meta_to_master_user_gists(
            ug, user_meta_map
        )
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
                touched_users=touched_sync_users,
                platform=platform,
            )
            print("✅ Master Gist synced with category metadata (cats & cat_thumbs).")
        else:
            print("ℹ️ Master Gist category metadata already up-to-date.")
        return

    t_start = time.time()
    failed_downloads = 0
    if work_items:
        failed_downloads = run_classification_pipeline(
            work_items,
            make_lazy_classify_batch_fn(Siglip2OnnxClassifier),
            cache,
            batch_size=args.batch_size,
            workers=args.workers,
            cache_path=cache_path,
            cache_save_interval=args.cache_save_interval,
        )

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
            apply_workers=args.apply_workers,
            apply_delay=args.apply_delay,
            skip_refetch=args.skip_refetch,
            max_child_gists=args.max_child_gists,
            edit_log_file=args.edit_log_file,
        )
    else:
        print("🔍 Dry-run mode: no Gists were modified. Pass --apply to write results.")


if __name__ == "__main__":
    main()
