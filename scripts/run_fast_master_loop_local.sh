#!/bin/bash
set -euo pipefail

# ==============================================================================
# run_fast_master_loop_local.sh
# 1巡時間を短縮するための高速巡回マスター制御スクリプト
#
# 【1巡のフロー】
#   Step 1/4: タイムラインから「新規アカウントのみ」を抽出（上限件数またはスクロール上限の早い方で終了）
#   Step 2/4: アプリ手動リクエスト枠 (Slot 1) の即時処理（未指定または --slot 1 時）
#   Step 3/4: Favorites 同期 & 最終メディア更新から指定日数以上経過したアカウントのみ
#             Adaptive Skip を適用して巡回 (Slot 0)（未指定または --slot 0 時）
#   Step 4/4: Master ギャラリー軽量ソート（子Gist通信なし）
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

show_usage() {
  cat <<'EOF'
Usage: run_fast_master_loop_local.sh [OPTIONS] [EXPAND_TIMELINE_OPTIONS...]

Fast Master Loop Options:
  -h, --help                 Show this help message and exit
  --platform <x|instagram|tiktok>
                             Target platform (default: $PLATFORM or x)
  --max-cycles <N>           Stop loop after N full cycles (0 = unlimited)
  --max-new-accounts <N>        Max brand-new accounts to collect from timeline per cycle (default: 20)
  --min-stale-days <DAYS>       Only crawl Favorites whose last media update is >= DAYS old (default: 7)
  --unfavorite-stale-days <DAYS>
                                Remove Favorite if 0 new posts found and last media update >= DAYS old (default: 90, 0 = disable)
  --num-existing <N>            Fetch count per existing Favorite account (forwarded to Slot 0)
  --rate-limit-wait <SEC>    Seconds to wait on rate limit (exit 42, default: 900)
  --account-cooldown <SEC>   Cooldown seconds between accounts (forwarded to timeline & queue steps)
  --following-sync-interval <HOURS>
                             Minimum hours between X following syncs (default: 0 = sync every cycle)
  --slot <0|1|auto>          Queue slot mode: auto (Slot 1 + Favorites Slot 0), 0 (Favorites only), 1 (Manual only)

Inherited options from run_master_loop_local.sh (e.g., -n/--num, --scroll-batch-size,
--timeline-url, --no-headless, -g/--gist-id) are forwarded to run_expand_timeline_local.sh.
EOF
}

EXPAND_ARGS=()
SCHED_COMMON_ARGS=()
FAV_SCHED_ARGS=()

MAX_CYCLES=0
MAX_NEW_ACCOUNTS=20
MIN_STALE_DAYS=7
UNFAVORITE_STALE_DAYS=90
RATE_LIMIT_WAIT="${RATE_LIMIT_WAIT:-900}"
FOLLOWING_SYNC_MIN_INTERVAL_HOURS="${FOLLOWING_SYNC_MIN_INTERVAL_HOURS:-0}"
TARGET_SLOT="auto"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_usage
      exit 0
      ;;
    --platform)
      export PLATFORM="$2"
      shift 2
      ;;
    --platform=*)
      export PLATFORM="${1#*=}"
      shift
      ;;
    --max-cycles)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --max-cycles requires a numeric argument." >&2
        exit 1
      fi
      MAX_CYCLES="$2"
      shift 2
      ;;
    --max-cycles=*)
      MAX_CYCLES="${1#*=}"
      shift
      ;;
    --max-new-accounts)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --max-new-accounts requires a numeric argument." >&2
        exit 1
      fi
      MAX_NEW_ACCOUNTS="$2"
      shift 2
      ;;
    --max-new-accounts=*)
      MAX_NEW_ACCOUNTS="${1#*=}"
      shift
      ;;
    --min-stale-days)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --min-stale-days requires a numeric argument." >&2
        exit 1
      fi
      MIN_STALE_DAYS="$2"
      shift 2
      ;;
    --min-stale-days=*)
      MIN_STALE_DAYS="${1#*=}"
      shift
      ;;
    --unfavorite-stale-days)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --unfavorite-stale-days requires a numeric argument." >&2
        exit 1
      fi
      UNFAVORITE_STALE_DAYS="$2"
      shift 2
      ;;
    --unfavorite-stale-days=*)
      UNFAVORITE_STALE_DAYS="${1#*=}"
      shift
      ;;
    --num-existing)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --num-existing requires a numeric argument." >&2
        exit 1
      fi
      FAV_SCHED_ARGS+=("--num-existing" "$2")
      shift 2
      ;;
    --num-existing=*)
      FAV_SCHED_ARGS+=("--num-existing" "${1#*=}")
      shift
      ;;
    --rate-limit-wait)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --rate-limit-wait requires a numeric argument." >&2
        exit 1
      fi
      RATE_LIMIT_WAIT="$2"
      EXPAND_ARGS+=("--rate-limit-wait" "$2")
      shift 2
      ;;
    --rate-limit-wait=*)
      RATE_LIMIT_WAIT="${1#*=}"
      EXPAND_ARGS+=("--rate-limit-wait" "${1#*=}")
      shift
      ;;
    --following-sync-interval)
      FOLLOWING_SYNC_MIN_INTERVAL_HOURS="$2"
      shift 2
      ;;
    --following-sync-interval=*)
      FOLLOWING_SYNC_MIN_INTERVAL_HOURS="${1#*=}"
      shift
      ;;
    --account-cooldown)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --account-cooldown requires a numeric argument." >&2
        exit 1
      fi
      EXPAND_ARGS+=("--account-cooldown" "$2")
      SCHED_COMMON_ARGS+=("--account-cooldown" "$2")
      shift 2
      ;;
    --account-cooldown=*)
      EXPAND_ARGS+=("--account-cooldown" "${1#*=}")
      SCHED_COMMON_ARGS+=("--account-cooldown" "${1#*=}")
      shift
      ;;
    --account-cooldown-jitter)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --account-cooldown-jitter requires a numeric argument." >&2
        exit 1
      fi
      EXPAND_ARGS+=("--account-cooldown-jitter" "$2")
      SCHED_COMMON_ARGS+=("--account-cooldown-jitter" "$2")
      shift 2
      ;;
    --account-cooldown-jitter=*)
      EXPAND_ARGS+=("--account-cooldown-jitter" "${1#*=}")
      SCHED_COMMON_ARGS+=("--account-cooldown-jitter" "${1#*=}")
      shift
      ;;
    --max-accounts-per-cycle)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --max-accounts-per-cycle requires a numeric argument." >&2
        exit 1
      fi
      SCHED_COMMON_ARGS+=("--max-accounts-per-cycle" "$2")
      shift 2
      ;;
    --max-accounts-per-cycle=*)
      SCHED_COMMON_ARGS+=("--max-accounts-per-cycle" "${1#*=}")
      shift
      ;;
    --slot)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --slot requires an argument (0|1|auto)." >&2
        exit 1
      fi
      TARGET_SLOT="$2"
      shift 2
      ;;
    --slot=*)
      TARGET_SLOT="${1#*=}"
      shift
      ;;
    *)
      EXPAND_ARGS+=("$1")
      shift
      ;;
  esac
done

if ! [[ "$MAX_CYCLES" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --max-cycles must be a non-negative integer (got: '$MAX_CYCLES')." >&2
  exit 1
fi
if ! [[ "$MAX_NEW_ACCOUNTS" =~ ^[1-9][0-9]*$ ]]; then
  echo "❌ Error: --max-new-accounts must be a positive integer (got: '$MAX_NEW_ACCOUNTS')." >&2
  exit 1
fi
if ! [[ "$MIN_STALE_DAYS" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  echo "❌ Error: --min-stale-days must be a non-negative number (got: '$MIN_STALE_DAYS')." >&2
  exit 1
fi
if ! [[ "$UNFAVORITE_STALE_DAYS" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  echo "❌ Error: --unfavorite-stale-days must be a non-negative number (got: '$UNFAVORITE_STALE_DAYS')." >&2
  exit 1
fi
if ! [[ "$RATE_LIMIT_WAIT" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --rate-limit-wait must be a non-negative integer (got: '$RATE_LIMIT_WAIT')." >&2
  exit 1
fi

source "$SCRIPT_DIR/platform_env.sh"
resolve_venv_python "$PROJECT_DIR"
load_project_env "$PROJECT_DIR"
resolve_platform_env "$PROJECT_DIR"

CYCLE=0

handle_step_exit() {
  local step_name="$1"
  local rc="$2"
  if [[ "$rc" -eq 41 ]]; then
    echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Auth session expired for $PLATFORM_LABEL in $step_name (exit 41). Stopping fast master loop immediately." >&2
    exit 41
  elif [[ "$rc" -eq 45 ]]; then
    echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] GitHub API authentication failed (HTTP 401 / exit 45) in $step_name. Check GH_TOKEN/GITHUB_TOKEN in .env or shell environment. Stopping fast master loop immediately." >&2
    exit 45
  elif [[ "$rc" -eq 42 ]]; then
    echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Rate limit detected in $step_name (exit 42). Waiting ${RATE_LIMIT_WAIT}s..."
    sleep "$RATE_LIMIT_WAIT"
  fi
}

trap 'echo -e "\n🛑 Fast master loop stopped."; exit 0' INT TERM

while true; do
  CYCLE=$((CYCLE + 1))
  echo ""
  echo "=================================================="
  if [[ "$MAX_CYCLES" -gt 0 ]]; then
    echo "⚡ [$(date '+%Y-%m-%d %H:%M:%S')] Starting Fast Loop Cycle #$CYCLE/$MAX_CYCLES (Platform: $PLATFORM_LABEL, MaxNew: $MAX_NEW_ACCOUNTS, MinStaleDays: ${MIN_STALE_DAYS}d, UnfavDays: ${UNFAVORITE_STALE_DAYS}d)"
  else
    echo "⚡ [$(date '+%Y-%m-%d %H:%M:%S')] Starting Fast Loop Cycle #$CYCLE (Platform: $PLATFORM_LABEL, MaxNew: $MAX_NEW_ACCOUNTS, MinStaleDays: ${MIN_STALE_DAYS}d, UnfavDays: ${UNFAVORITE_STALE_DAYS}d)"
  fi
  echo "=================================================="

  # 1. タイムラインから新規アカウントのみ抽出（件数上限またはスクロール上限の早い方で終了）
  echo "▶️ [Step 1/4] Running run_expand_timeline_local.sh (--new-accounts-only --max-new-accounts $MAX_NEW_ACCOUNTS)..."
  set +e
  "$SCRIPT_DIR/run_expand_timeline_local.sh" --max-cycles 1 --new-accounts-only --max-new-accounts "$MAX_NEW_ACCOUNTS" "${EXPAND_ARGS[@]}"
  STEP1_RC=$?
  set -e
  handle_step_exit "Step 1" "$STEP1_RC"

  # 2. アプリ手動リクエスト枠 (Slot 1) の処理
  if [[ "$TARGET_SLOT" != "0" ]]; then
    echo "▶️ [Step 2/4] Running run_scheduled_fetch_local.sh --slot 1 (App Manual Queue)..."
    set +e
    "$SCRIPT_DIR/run_scheduled_fetch_local.sh" --slot 1 "${SCHED_COMMON_ARGS[@]}"
    STEP2_RC=$?
    set -e
    handle_step_exit "Step 2" "$STEP2_RC"
  fi

  # 3. Favorites 同期・反映 & 最終更新経過日数フィルタ + Adaptive Skip 巡回 (Slot 0)
  if [[ "$TARGET_SLOT" != "1" ]]; then
    echo "▶️ [Step 3/4] Syncing Favorites & running filtered Slot 0 crawl (--min-stale-days $MIN_STALE_DAYS)..."
    set +e
    "$PYTHON_BIN" "$SCRIPT_DIR/sync_favorites.py"
    SYNC_RC=$?
    set -e
    if [[ "$SYNC_RC" -ne 0 ]]; then
      echo "⚠️ Warning: sync_favorites.py exited with code $SYNC_RC. Proceeding with existing Slot 0 queue."
    fi

    # X フォロー中アカウント一覧の自動同期（デフォルト毎サイクル = 0h、別ファイル following.json のみ更新）
    if [[ "${PLATFORM:-x}" == "x" ]]; then
      set +e
      "$PYTHON_BIN" "$SCRIPT_DIR/sync_x_following.py" --min-interval-hours "$FOLLOWING_SYNC_MIN_INTERVAL_HOURS"
      FOLLOW_RC=$?
      set -e
      if [[ "$FOLLOW_RC" -ne 0 ]]; then
        echo "⚠️ Warning: sync_x_following.py exited with code $FOLLOW_RC. Proceeding with crawl."
      fi
    fi

    UNFAV_ARGS=()
    if [[ "$UNFAVORITE_STALE_DAYS" != "0" && "$UNFAVORITE_STALE_DAYS" != "0.0" ]]; then
      UNFAV_ARGS=(--unfavorite-stale-days "$UNFAVORITE_STALE_DAYS")
    fi

    set +e
    "$SCRIPT_DIR/run_scheduled_fetch_local.sh" --slot 0 --min-stale-days "$MIN_STALE_DAYS" "${UNFAV_ARGS[@]}" "${SCHED_COMMON_ARGS[@]}" "${FAV_SCHED_ARGS[@]}"
    STEP3_RC=$?
    set -e
    handle_step_exit "Step 3" "$STEP3_RC"
  fi

  # 4. Master ギャラリー軽量ソート
  echo "▶️ [Step 4/4] Running run_sort_master_local.sh (Sorting Master Gallery)..."
  "$SCRIPT_DIR/run_sort_master_local.sh" || echo "⚠️ Warning: Master gallery sort encountered an error."

  if [[ "$MAX_CYCLES" -gt 0 && "$CYCLE" -ge "$MAX_CYCLES" ]]; then
    echo "🏁 Completed Fast Loop Cycle #$CYCLE/$MAX_CYCLES (Platform: $PLATFORM_LABEL). Stopping fast master loop."
    break
  fi

  echo "✅ Completed Fast Loop Cycle #$CYCLE (Platform: $PLATFORM_LABEL). Repeating cycle..."
done
