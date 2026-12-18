#!/usr/bin/env python3
"""
[JA] X GraphQL の実レスポンスヘッダ (x-rate-limit-remaining / x-rate-limit-reset) と
     GitHub Gist 編集の直近 60 分ロール実績をもとに、アカウント間のクールダウン待機秒数を
     レート制限ギリギリまで動的に最小化するモジュール。
[EN] Cross-account adaptive cooldown calculator driven by live X GraphQL rate-limit headers
     and a rolling 60-minute GitHub Gist edit budget.
"""

import argparse
import json
import os
import random
import time

DATA_DIR = "data"
X_RATE_LIMIT_STATE_FILE = os.path.join(DATA_DIR, ".x_rate_limit_state.json")
GIST_EDIT_HISTORY_FILE = os.path.join(DATA_DIR, ".gist_edit_history.json")

# GitHub Gist 編集二次レート制限（~100 PATCH/時間）に対する安全上限
DEFAULT_GIST_EDIT_LIMIT_PER_HOUR = 80
DEFAULT_GIST_EDIT_WINDOW_SECONDS = 3600
DEFAULT_X_PAUSE_THRESHOLD = 2
DEFAULT_X_SAFETY_BUFFER = 3
DEFAULT_X_RESET_PADDING_SECONDS = 5.0
DEFAULT_MAX_RESET_WAIT_SECONDS = 960.0


def _atomic_write_json(path, payload):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    tmp_path = f"{path}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
    os.replace(tmp_path, path)


def _load_json_dict(path):
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def normalize_x_endpoint_name(url):
    """X GraphQL URL からエンドポイント名（UserTweets / UserOriginalsTimeline / UserByScreenName 等）を抽出"""
    if not url:
        return "unknown"
    path = str(url).split("?", 1)[0].rstrip("/")
    name = path.rsplit("/", 1)[-1] if "/" in path else path
    return name or "unknown"


def update_x_rate_limit_state(
    endpoint,
    *,
    limit=None,
    remaining=None,
    reset_ts=None,
    requests_used=None,
    state_file=X_RATE_LIMIT_STATE_FILE,
    now_ts=None,
):
    """X GraphQL レスポンスから観測したレート制限ヘッダを共有状態ファイルへ保存する"""
    if remaining is None or reset_ts is None:
        return False
    now_t = time.time() if now_ts is None else float(now_ts)
    ep = str(endpoint or "unknown")
    state = _load_json_dict(state_file)
    endpoints = state.get("endpoints")
    if not isinstance(endpoints, dict):
        endpoints = {}

    # 期限切れの古いエンドポイント記録を掃除
    cleaned = {}
    for k, v in endpoints.items():
        if not isinstance(v, dict):
            continue
        rst = v.get("reset_ts")
        if isinstance(rst, (int, float)) and rst > now_t - 60:
            cleaned[k] = v

    entry = {
        "limit": int(limit) if isinstance(limit, (int, float)) and limit > 0 else None,
        "remaining": max(0, int(remaining)),
        "reset_ts": int(reset_ts),
        "updated_at": round(now_t, 3),
    }
    if isinstance(requests_used, (int, float)) and requests_used > 0:
        entry["last_requests"] = int(requests_used)
    cleaned[ep] = entry
    state["endpoints"] = cleaned
    state["updated_at"] = round(now_t, 3)
    try:
        _atomic_write_json(state_file, state)
        return True
    except Exception:
        return False


def record_gist_edits(count=1, *, history_file=GIST_EDIT_HISTORY_FILE, now_ts=None, window_seconds=DEFAULT_GIST_EDIT_WINDOW_SECONDS):
    """子 Gist / Master Gist の PATCH 実行時刻を直近 60 分履歴へ記録する"""
    n = int(count or 0)
    if n <= 0:
        return 0
    now_t = time.time() if now_ts is None else float(now_ts)
    cutoff = now_t - float(window_seconds)
    data = _load_json_dict(history_file)
    raw_ts = data.get("timestamps")
    timestamps = [
        float(t) for t in (raw_ts if isinstance(raw_ts, list) else [])
        if isinstance(t, (int, float)) and float(t) > cutoff
    ]
    timestamps.extend([round(now_t, 3)] * n)
    try:
        _atomic_write_json(history_file, {"timestamps": timestamps, "updated_at": round(now_t, 3)})
    except Exception:
        pass
    return len(timestamps)


def load_recent_gist_edit_timestamps(
    *,
    history_file=GIST_EDIT_HISTORY_FILE,
    now_ts=None,
    window_seconds=DEFAULT_GIST_EDIT_WINDOW_SECONDS,
):
    now_t = time.time() if now_ts is None else float(now_ts)
    cutoff = now_t - float(window_seconds)
    data = _load_json_dict(history_file)
    raw_ts = data.get("timestamps")
    if not isinstance(raw_ts, list):
        return []
    return sorted(
        float(t) for t in raw_ts
        if isinstance(t, (int, float)) and float(t) > cutoff
    )


def compute_x_rate_limit_cooldown(
    state,
    *,
    account_elapsed_sec=0.0,
    min_cooldown=1.0,
    max_cooldown=60.0,
    pause_threshold=DEFAULT_X_PAUSE_THRESHOLD,
    safety_buffer=DEFAULT_X_SAFETY_BUFFER,
    reset_padding_sec=DEFAULT_X_RESET_PADDING_SECONDS,
    max_reset_wait_sec=DEFAULT_MAX_RESET_WAIT_SECONDS,
    now_ts=None,
):
    """
    X の共有レート制限状態から次回アカウント開始までに必要な待機秒数を算出する。
    返り値: (wait_sec: float | None, mode: str | None, summary: str)
    有効なヘッダ情報が無ければ wait_sec=None を返す（呼び出し元で固定クールダウンへフォールバック）。
    """
    now_t = time.time() if now_ts is None else float(now_ts)
    endpoints = state.get("endpoints") if isinstance(state, dict) else None
    if not isinstance(endpoints, dict) or not endpoints:
        return None, None, "no_x_headers"

    elapsed = max(0.0, float(account_elapsed_sec or 0.0))
    best_wait = None
    best_mode = None
    best_summary = None

    for ep, info in endpoints.items():
        if not isinstance(info, dict):
            continue
        rem = info.get("remaining")
        rst = info.get("reset_ts")
        lim = info.get("limit")
        upd = info.get("updated_at")
        if not isinstance(rem, (int, float)) or not isinstance(rst, (int, float)):
            continue
        # 16分以上更新がない古いデータやリセット時刻経過済みはスキップ
        if isinstance(upd, (int, float)) and (now_t - upd) > 960:
            continue
        sec_until_reset = float(rst) - now_t
        if sec_until_reset <= 0:
            continue

        rem_i = max(0, int(rem))
        lim_i = int(lim) if isinstance(lim, (int, float)) and lim > 0 else None
        est_reqs = max(1, min(int(info.get("last_requests") or 1), 3))
        lim_txt = f"{rem_i}/{lim_i}" if lim_i else f"{rem_i}"

        # 1. 枯渇直前: 429 回避のためリセット時刻までスマート待機
        if rem_i <= pause_threshold:
            wait = min(sec_until_reset + reset_padding_sec, max_reset_wait_sec)
            mode = "x_reset_wait"
            summary = f"{ep} rem={lim_txt}, reset_in={int(sec_until_reset)}s"
        else:
            # 2. 残枠低下（全体の 35% 以下、または残り 12 以下）: リセットまで均等配分
            slowdown_threshold = max(int(lim_i * 0.35), 10) if lim_i else 12
            if rem_i <= slowdown_threshold:
                usable = max(rem_i - safety_buffer, 1)
                target_interval = (sec_until_reset / usable) * est_reqs
                wait = min(max(target_interval - elapsed, min_cooldown), max_cooldown)
                mode = "x_slowdown"
                summary = (
                    f"{ep} rem={lim_txt}, reset_in={int(sec_until_reset)}s, "
                    f"target={target_interval:.1f}s"
                )
            else:
                # 3. 余裕あり: 最小クールダウンで高速回転
                wait = max(0.0, float(min_cooldown))
                mode = "x_fast"
                summary = f"{ep} rem={lim_txt}, reset_in={int(sec_until_reset)}s"

        if best_wait is None or wait > best_wait:
            best_wait = wait
            best_mode = mode
            best_summary = summary

    if best_wait is None:
        return None, None, "x_window_expired"
    return best_wait, best_mode, best_summary


def compute_gist_edit_cooldown(
    edit_timestamps,
    *,
    account_elapsed_sec=0.0,
    limit_per_hour=DEFAULT_GIST_EDIT_LIMIT_PER_HOUR,
    window_seconds=DEFAULT_GIST_EDIT_WINDOW_SECONDS,
    max_cooldown=120.0,
    now_ts=None,
):
    """GitHub Gist の 60 分ロール編集回数から必要な追加待機秒数を算出する"""
    now_t = time.time() if now_ts is None else float(now_ts)
    elapsed = max(0.0, float(account_elapsed_sec or 0.0))
    used = len(edit_timestamps)
    lim = max(1, int(limit_per_hour))
    summary = f"Gist edits={used}/{lim}h"

    if used >= lim and edit_timestamps:
        # 上限到達: 最古の編集が 60 分枠から抜けるまで待機
        oldest_expires_in = max(0.0, (edit_timestamps[0] + window_seconds) - now_t) + 2.0
        return oldest_expires_in, "gist_budget_wait", f"{summary} (window full, wait {int(oldest_expires_in)}s)"

    # 75% 以上使用時は残り枠に合わせて緩やかに減速
    if used >= int(lim * 0.75) and edit_timestamps:
        remaining_edits = max(lim - used, 1)
        oldest_expires_in = max(1.0, (edit_timestamps[0] + window_seconds) - now_t)
        target_interval = oldest_expires_in / remaining_edits
        wait = min(max(target_interval - elapsed, 0.0), max_cooldown)
        if wait > 0.5:
            return wait, "gist_slowdown", f"{summary} (target={target_interval:.1f}s)"

    return 0.0, None, summary


def compute_adaptive_account_cooldown(
    *,
    account_elapsed_sec=0.0,
    fallback_cooldown=10.0,
    fallback_jitter=10.0,
    min_cooldown=1.0,
    jitter_max=1.5,
    x_state_file=X_RATE_LIMIT_STATE_FILE,
    gist_history_file=GIST_EDIT_HISTORY_FILE,
    gist_edit_limit_per_hour=DEFAULT_GIST_EDIT_LIMIT_PER_HOUR,
    now_ts=None,
    jitter_enabled=True,
):
    """
    X レート制限ヘッダ + GitHub Gist 編集枠の両方を考慮して最適なアカウント間待機秒数を返す。
    返り値: (wait_sec: float, reason_text: str)
    """
    now_t = time.time() if now_ts is None else float(now_ts)
    x_state = _load_json_dict(x_state_file)
    x_wait, x_mode, x_summary = compute_x_rate_limit_cooldown(
        x_state,
        account_elapsed_sec=account_elapsed_sec,
        min_cooldown=min_cooldown,
        now_ts=now_t,
    )
    gist_ts = load_recent_gist_edit_timestamps(history_file=gist_history_file, now_ts=now_t)
    g_wait, g_mode, g_summary = compute_gist_edit_cooldown(
        gist_ts,
        account_elapsed_sec=account_elapsed_sec,
        limit_per_hour=gist_edit_limit_per_hour,
        now_ts=now_t,
    )

    if x_wait is None:
        # ヘッダ未観測時（初回等）は設定された固定クールダウンへフォールバック
        base = max(0.0, float(fallback_cooldown))
        extra = random.uniform(0.0, max(0.0, float(fallback_jitter))) if (jitter_enabled and fallback_jitter > 0) else 0.0
        final_wait = max(base + extra, g_wait)
        mode = g_mode or "fallback"
        return round(final_wait, 2), f"{mode} ({x_summary}, {g_summary})"

    final_wait = max(x_wait, g_wait)
    active_mode = g_mode if (g_wait > x_wait and g_mode) else x_mode
    if jitter_enabled and active_mode in ("x_fast", "x_slowdown", "gist_slowdown") and jitter_max > 0:
        final_wait += random.uniform(0.0, float(jitter_max))

    return round(final_wait, 2), f"{active_mode} ({x_summary}, {g_summary})"


def main():
    parser = argparse.ArgumentParser(description="Compute adaptive inter-account cooldown")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_calc = sub.add_parser("compute", help="Print JSON with wait_sec and reason")
    p_calc.add_argument("--elapsed", type=float, default=0.0)
    p_calc.add_argument("--fallback-cooldown", type=float, default=5.0)
    p_calc.add_argument("--fallback-jitter", type=float, default=0.0)
    p_calc.add_argument("--min-cooldown", type=float, default=1.0)
    p_calc.add_argument("--x-state-file", default=X_RATE_LIMIT_STATE_FILE)
    p_calc.add_argument("--gist-history-file", default=GIST_EDIT_HISTORY_FILE)

    args = parser.parse_args()
    if args.cmd == "compute":
        wait_sec, reason = compute_adaptive_account_cooldown(
            account_elapsed_sec=args.elapsed,
            fallback_cooldown=args.fallback_cooldown,
            fallback_jitter=args.fallback_jitter,
            min_cooldown=args.min_cooldown,
            x_state_file=args.x_state_file,
            gist_history_file=args.gist_history_file,
        )
        print(json.dumps({"wait_sec": wait_sec, "reason": reason}, ensure_ascii=False))


if __name__ == "__main__":
    main()
