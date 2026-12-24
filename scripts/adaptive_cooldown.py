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
import math
import os
import random
import time

DATA_DIR = "data"
X_RATE_LIMIT_STATE_FILE = os.path.join(DATA_DIR, ".x_rate_limit_state.json")
GIST_EDIT_HISTORY_FILE = os.path.join(DATA_DIR, ".gist_edit_history.json")

# GitHub Gist 編集二次レート制限（~100 PATCH/時間）に対する安全上限とペーシング設定
DEFAULT_GIST_EDIT_LIMIT_PER_HOUR = 90
DEFAULT_GIST_EDIT_WINDOW_SECONDS = 3600
DEFAULT_GIST_SLOWDOWN_RATIO = 0.50
DEFAULT_GIST_SLOWDOWN_MAX_COOLDOWN = 15.0
DEFAULT_GIST_BUDGET_MAX_WAIT_SECONDS = 30.0
DEFAULT_X_PAUSE_THRESHOLD = 2
DEFAULT_X_SLOWDOWN_RATIO = 0.60
DEFAULT_X_SLOWDOWN_MAX_COOLDOWN = 30.0
DEFAULT_X_SAFETY_BUFFER = 3
DEFAULT_X_RESET_PADDING_SECONDS = 5.0
DEFAULT_X_COOLDOWN_MAX_RESET_WAIT_SECONDS = 60.0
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
    max_cooldown=DEFAULT_X_SLOWDOWN_MAX_COOLDOWN,
    pause_threshold=DEFAULT_X_PAUSE_THRESHOLD,
    slowdown_ratio=DEFAULT_X_SLOWDOWN_RATIO,
    safety_buffer=DEFAULT_X_SAFETY_BUFFER,
    reset_padding_sec=DEFAULT_X_RESET_PADDING_SECONDS,
    max_reset_wait_sec=DEFAULT_X_COOLDOWN_MAX_RESET_WAIT_SECONDS,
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

        # 1. 枯渇直前: リセット時刻まで待機（ただし1回のクールダウン待機は max_reset_wait_sec=120s 上限で15分フリーズを防止）
        if rem_i <= pause_threshold:
            wait = min(sec_until_reset + reset_padding_sec, float(max_reset_wait_sec))
            mode = "x_reset_wait"
            summary = f"{ep} rem={lim_txt}, reset_in={int(sec_until_reset)}s"
        else:
            # 2. 残枠 60% 以下（または残り 15 以下）: 早い段階からリセットまで均等配分して枯渇・長待ち自体を防ぐ
            slowdown_threshold = max(int(lim_i * float(slowdown_ratio)), 15) if lim_i else 15
            if rem_i <= slowdown_threshold:
                usable = max(rem_i - safety_buffer, 1)
                target_interval = (sec_until_reset / usable) * est_reqs
                wait = min(max(target_interval - elapsed, min_cooldown), float(max_cooldown))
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
    slowdown_ratio=DEFAULT_GIST_SLOWDOWN_RATIO,
    max_cooldown=DEFAULT_GIST_SLOWDOWN_MAX_COOLDOWN,
    max_budget_wait=DEFAULT_GIST_BUDGET_MAX_WAIT_SECONDS,
    now_ts=None,
):
    """GitHub Gist の 60 分ロール編集回数から必要な追加待機秒数を算出する"""
    now_t = time.time() if now_ts is None else float(now_ts)
    elapsed = max(0.0, float(account_elapsed_sec or 0.0))
    used = len(edit_timestamps)
    lim = max(1, int(limit_per_hour))
    summary = f"Gist edits={used}/{lim}h"

    if not edit_timestamps:
        return 0.0, None, summary

    # 直前アカウント処理中に Gist 編集が発生していなければ（0件新着等）Gist 側の待機をスキップ
    last_edit_age = now_t - float(edit_timestamps[-1])
    edited_in_last_account = last_edit_age <= (max(elapsed, 5.0) + 5.0)
    if not edited_in_last_account:
        return 0.0, None, f"{summary} (no edit this account)"

    if used >= lim:
        # 上限到達: 最古の編集が 60 分枠から抜けるまで待機（ただし最大 max_budget_wait=120s 上限で15分フリーズを防止）
        oldest_expires_in = max(0.0, (edit_timestamps[0] + window_seconds) - now_t) + 2.0
        wait = min(oldest_expires_in, float(max_budget_wait))
        capped_note = f", capped at {int(max_budget_wait)}s" if oldest_expires_in > float(max_budget_wait) else ""
        return wait, "gist_budget_wait", f"{summary} (window full, oldest_in={int(oldest_expires_in)}s{capped_note})"

    # 50% 以上使用時は早い段階から残り枠に応じて緩やかに均等配分（バースト衝突を防止）
    slowdown_threshold = int(lim * float(slowdown_ratio))
    if used >= slowdown_threshold:
        remaining_edits = max(lim - used, 1)
        oldest_expires_in = max(1.0, (edit_timestamps[0] + window_seconds) - now_t)
        target_interval = oldest_expires_in / remaining_edits
        span = max(lim - slowdown_threshold, 1)
        ramp = min(1.0, max(0.35, (used - slowdown_threshold + 1) / span))
        scaled_target = target_interval * ramp
        wait = min(max(scaled_target - elapsed, 0.0), float(max_cooldown))
        if wait > 0.5:
            return wait, "gist_slowdown", f"{summary} (target={scaled_target:.1f}s)"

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


def compute_x_429_wait_seconds(
    fallback_wait_sec=900,
    *,
    x_state_file=X_RATE_LIMIT_STATE_FILE,
    padding_sec=DEFAULT_X_RESET_PADDING_SECONDS,
    min_wait_sec=15.0,
    max_wait_sec=DEFAULT_MAX_RESET_WAIT_SECONDS,
    fresh_sec=300.0,
    now_ts=None,
):
    """
    [JA] X の 429 レート制限発生時に data/.x_rate_limit_state.json に保存された
         最新の x-rate-limit-reset 時刻から最小待機秒数を算出する。
         有効なリセット時刻が無い場合は fallback_wait_sec (--rate-limit-wait) へフォールバックする。
    [EN] Computes the minimum wait seconds until X's x-rate-limit-reset (+ padding) after a 429,
         falling back to fallback_wait_sec when no fresh reset header is available.
    """
    fb = max(0, int(round(float(fallback_wait_sec or 0))))
    if fb == 0:
        return 0, "fallback_zero", False

    now_t = time.time() if now_ts is None else float(now_ts)
    state = _load_json_dict(x_state_file)
    endpoints = state.get("endpoints") if isinstance(state, dict) else None
    if not isinstance(endpoints, dict) or not endpoints:
        return fb, f"fallback_no_x_headers ({fb}s)", False

    best = None  # (priority_rank, updated_at, ep, rem, rst)
    for ep, info in endpoints.items():
        if not isinstance(info, dict):
            continue
        rem = info.get("remaining")
        rst = info.get("reset_ts")
        upd = info.get("updated_at")
        if not isinstance(rem, (int, float)) or not isinstance(rst, (int, float)):
            continue
        upd_f = float(upd) if isinstance(upd, (int, float)) else 0.0
        if upd_f > 0 and (now_t - upd_f) > float(fresh_sec):
            continue
        sec_until_reset = float(rst) - now_t
        # 60秒以上前に既にリセット済みの古い記録は除外
        if sec_until_reset < -60.0:
            continue
        rem_i = max(0, int(rem))
        if rem_i == 0:
            prio = 2
        elif rem_i <= DEFAULT_X_PAUSE_THRESHOLD and sec_until_reset > 0:
            prio = 1
        else:
            continue
        cand = (prio, upd_f, ep, rem_i, float(rst))
        if best is None or (cand[0], cand[1]) > (best[0], best[1]):
            best = cand

    if best is None:
        return fb, f"fallback_no_exhausted_endpoint ({fb}s)", False

    _, _, ep, rem_i, rst = best
    sec_until_reset = max(0.0, rst - now_t)
    cap = max(float(max_wait_sec), float(fb))
    wait_i = int(
        max(
            float(min_wait_sec),
            min(math.ceil(sec_until_reset + float(padding_sec)), cap),
        )
    )
    reason = f"x_429_reset ({ep} rem={rem_i}, reset_in={int(round(sec_until_reset))}s + {int(round(padding_sec))}s)"
    return wait_i, reason, True


def compute_gist_budget_wait_seconds(
    *,
    min_slots=5,
    limit_per_hour=DEFAULT_GIST_EDIT_LIMIT_PER_HOUR,
    window_seconds=DEFAULT_GIST_EDIT_WINDOW_SECONDS,
    history_file=GIST_EDIT_HISTORY_FILE,
    padding_sec=3.0,
    now_ts=None,
):
    """
    [JA] 直近 60 分の Gist 編集履歴から、少なくとも min_slots 件の空き枠が確保されるまでの
         待機秒数を返す。返り値: (wait_sec: int, available_now: int, used_now: int)
    """
    now_t = time.time() if now_ts is None else float(now_ts)
    ts_list = load_recent_gist_edit_timestamps(
        history_file=history_file,
        window_seconds=window_seconds,
        now_ts=now_t,
    )
    lim = max(1, int(limit_per_hour))
    used = len(ts_list)
    available = max(0, lim - used)
    need = max(1, min(int(min_slots), lim))
    if available >= need:
        return 0, available, used
    expire_count = used - (lim - need)
    idx = min(max(expire_count - 1, 0), len(ts_list) - 1)
    target_ts = ts_list[idx] + float(window_seconds) + float(padding_sec)
    wait_sec = max(1, int(math.ceil(target_ts - now_t)))
    return wait_sec, available, used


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

    p_rl = sub.add_parser("rate-limit-wait", help="Print JSON with minimal wait_sec after X 429")
    p_rl.add_argument("--fallback", type=int, default=900)
    p_rl.add_argument("--padding", type=float, default=DEFAULT_X_RESET_PADDING_SECONDS)
    p_rl.add_argument("--min-wait", type=float, default=15.0)
    p_rl.add_argument("--max-wait", type=float, default=DEFAULT_MAX_RESET_WAIT_SECONDS)
    p_rl.add_argument("--x-state-file", default=X_RATE_LIMIT_STATE_FILE)

    p_gb = sub.add_parser(
        "gist-budget-wait",
        help="Print JSON with seconds until at least min_slots Gist edits are free in the 60m window",
    )
    p_gb.add_argument("--min-slots", type=int, default=5)
    p_gb.add_argument("--limit", type=int, default=DEFAULT_GIST_EDIT_LIMIT_PER_HOUR)
    p_gb.add_argument("--padding", type=float, default=3.0)
    p_gb.add_argument("--gist-history-file", default=GIST_EDIT_HISTORY_FILE)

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
    elif args.cmd == "rate-limit-wait":
        wait_sec, reason, from_header = compute_x_429_wait_seconds(
            fallback_wait_sec=args.fallback,
            x_state_file=args.x_state_file,
            padding_sec=args.padding,
            min_wait_sec=args.min_wait,
            max_wait_sec=args.max_wait,
        )
        print(
            json.dumps(
                {"wait_sec": wait_sec, "reason": reason, "from_header": from_header},
                ensure_ascii=False,
            )
        )
    elif args.cmd == "gist-budget-wait":
        wait_sec, available_now, used_now = compute_gist_budget_wait_seconds(
            min_slots=args.min_slots,
            limit_per_hour=args.limit,
            history_file=args.gist_history_file,
            padding_sec=args.padding,
        )
        print(
            json.dumps(
                {
                    "wait_sec": wait_sec,
                    "available_now": available_now,
                    "used_now": used_now,
                    "limit": int(args.limit),
                },
                ensure_ascii=False,
            )
        )


if __name__ == "__main__":
    main()
