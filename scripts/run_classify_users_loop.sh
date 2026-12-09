#!/bin/bash
# ==============================================================================
# run_classify_users_loop.sh
# X Users ギャラリーの未分類アカウントをバッチ分割で全量分類＆Gist反映するループ。
# GitHub の Gist 編集二次レート制限（約 100 件/時間）を尊重し、1 時間ウィンドウ内の
# 累計更新数が MAX_CHILD_GISTS (デフォルト 60) に達した時だけ残り時間を自動待機する。
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

source "$SCRIPT_DIR/platform_env.sh"

MAX_ACCOUNTS="${MAX_ACCOUNTS:-80}"
MAX_CHILD_GISTS="${MAX_CHILD_GISTS:-60}"
APPLY_DELAY="${APPLY_DELAY:-2.0}"
SKIP_REFETCH="${SKIP_REFETCH:-0}"
MIN_API_REMAINING="${MIN_API_REMAINING:-500}"
WINDOW_SECONDS="${WINDOW_SECONDS:-3720}" # 62分（GitHub 60分ローリング枠の安全マージン込み）
SAMPLE_PER_ACCOUNT="${SAMPLE_PER_ACCOUNT:-0}"
BATCH_SIZE="${BATCH_SIZE:-}"
WORKERS="${WORKERS:-}"

show_usage() {
  cat <<'EOF'
Usage: run_classify_users_loop.sh [OPTIONS]

Options:
  -h, --help                     Show this help message and exit
  --max-accounts <N>             Max accounts per batch (default: 80)
  --max-child-gists <N>          Max child Gist PATCHes per rolling hour (default: 60)
  --apply-delay <SEC>            Delay seconds between child Gist PATCHes (default: 2.0)
  --sample-per-account <N>       Max media posts classified per account (default: 0 = all)
  --batch-size <N>               ONNX inference batch size (default: classify_media.py default)
  --workers <N>                  Image download/preprocess worker threads (default: classify_media.py default)
  --skip-refetch                 Skip re-fetching child Gists before patching (ONLY when crawler is stopped)
  --no-skip-refetch              Always re-fetch child Gists before patching (default; safe with running crawler)
  --window-seconds <SEC>         Rolling budget window in seconds (default: 3720)
  --min-api-remaining <N>        Minimum GitHub Core API remaining before waiting (default: 500)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_usage
      exit 0
      ;;
    --max-accounts)
      MAX_ACCOUNTS="$2"
      shift 2
      ;;
    --max-accounts=*)
      MAX_ACCOUNTS="${1#*=}"
      shift
      ;;
    --max-child-gists)
      MAX_CHILD_GISTS="$2"
      shift 2
      ;;
    --max-child-gists=*)
      MAX_CHILD_GISTS="${1#*=}"
      shift
      ;;
    --apply-delay)
      APPLY_DELAY="$2"
      shift 2
      ;;
    --apply-delay=*)
      APPLY_DELAY="${1#*=}"
      shift
      ;;
    --sample-per-account)
      SAMPLE_PER_ACCOUNT="$2"
      shift 2
      ;;
    --sample-per-account=*)
      SAMPLE_PER_ACCOUNT="${1#*=}"
      shift
      ;;
    --batch-size)
      BATCH_SIZE="$2"
      shift 2
      ;;
    --batch-size=*)
      BATCH_SIZE="${1#*=}"
      shift
      ;;
    --workers)
      WORKERS="$2"
      shift 2
      ;;
    --workers=*)
      WORKERS="${1#*=}"
      shift
      ;;
    --skip-refetch)
      SKIP_REFETCH=1
      shift
      ;;
    --no-skip-refetch)
      SKIP_REFETCH=0
      shift
      ;;
    --window-seconds)
      WINDOW_SECONDS="$2"
      shift 2
      ;;
    --window-seconds=*)
      WINDOW_SECONDS="${1#*=}"
      shift
      ;;
    --min-api-remaining)
      MIN_API_REMAINING="$2"
      shift 2
      ;;
    --min-api-remaining=*)
      MIN_API_REMAINING="${1#*=}"
      shift
      ;;
    *)
      echo "❌ Error: Unknown option '$1'. Run with --help for usage." >&2
      exit 1
      ;;
  esac
done

load_project_env "$PROJECT_DIR"
export GH_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

echo "🚀 Starting X Users classification loop: max_accounts=$MAX_ACCOUNTS, max_child_gists=$MAX_CHILD_GISTS, apply_delay=${APPLY_DELAY}s, skip_refetch=$SKIP_REFETCH, sample_per_account=$SAMPLE_PER_ACCOUNT, batch_size=${BATCH_SIZE:-default}, workers=${WORKERS:-default}"

PREV_REM=-1
BATCH=0
WINDOW_START_TS=0
WINDOW_UPDATED=0

trap 'echo -e "\n🛑 Classification loop interrupted (cache preserved at data/classify_cache_x.json)."; exit 0' INT TERM

while true; do
  BATCH=$((BATCH + 1))
  NOW_TS=$(date +%s)

  # 62分ウィンドウが既に経過していればカウンタをリセット
  if [ "$WINDOW_START_TS" -gt 0 ] && [ $(( NOW_TS - WINDOW_START_TS )) -ge "$WINDOW_SECONDS" ]; then
    WINDOW_START_TS=0
    WINDOW_UPDATED=0
  fi

  REMAINING_BUDGET=$(( MAX_CHILD_GISTS - WINDOW_UPDATED ))
  if [ "$REMAINING_BUDGET" -le 0 ]; then
    SLEEP_SEC=$(( WINDOW_START_TS + WINDOW_SECONDS - NOW_TS ))
    [ "$SLEEP_SEC" -lt 10 ] && SLEEP_SEC=10
    echo "⏳ Reached hourly Gist-edit budget (${WINDOW_UPDATED}/${MAX_CHILD_GISTS}). Sleeping ${SLEEP_SEC}s (~$((SLEEP_SEC / 60))m) until window resets..."
    sleep "$SLEEP_SEC"
    WINDOW_START_TS=0
    WINDOW_UPDATED=0
    REMAINING_BUDGET="$MAX_CHILD_GISTS"
  fi

  read -r REM RESET < <(gh api rate_limit --jq '.resources.core | "\(.remaining) \(.reset)"' | tr -d '\r')
  echo "📊 [Batch #$BATCH | $(date '+%Y-%m-%d %H:%M:%S')] GitHub API remaining: $REM | Hourly Gist budget: ${REMAINING_BUDGET}/${MAX_CHILD_GISTS}"
  if [ "$REM" -lt "$MIN_API_REMAINING" ]; then
    WAIT=$(( RESET - $(date +%s) + 15 ))
    [ "$WAIT" -lt 60 ] && WAIT=60
    echo "⏳ Core rate limit low ($REM). Sleeping ${WAIT}s until reset..."
    sleep "$WAIT"
  fi

  EXTRA_ARGS=()
  if [ "$SKIP_REFETCH" = "1" ]; then
    EXTRA_ARGS+=(--skip-refetch)
  fi
  if [ "${SAMPLE_PER_ACCOUNT:-0}" -gt 0 ]; then
    EXTRA_ARGS+=(--sample-per-account "$SAMPLE_PER_ACCOUNT")
  fi
  if [ -n "$BATCH_SIZE" ]; then
    EXTRA_ARGS+=(--batch-size "$BATCH_SIZE")
  fi
  if [ -n "$WORKERS" ]; then
    EXTRA_ARGS+=(--workers "$WORKERS")
  fi

  PATCH_TS_BEFORE=$(date +%s)
  resolve_venv_python "$PROJECT_DIR"
  LOG=$(mktemp)
  set +e
  "$PYTHON_BIN" -u scripts/classify_media.py \
    --platform x \
    --scope users \
    --skip-classified \
    "${EXTRA_ARGS[@]}" \
    --max-accounts "$MAX_ACCOUNTS" \
    --max-child-gists "$REMAINING_BUDGET" \
    --apply-workers 1 \
    --apply-delay "$APPLY_DELAY" \
    --apply \
    2>&1 | tee "$LOG"
  RC=${PIPESTATUS[0]}
  set -e

  if [ "$RC" -ne 0 ]; then
    echo "❌ Batch #$BATCH failed (exit $RC). Stopping loop (cache preserved for resume)."
    rm -f "$LOG"
    exit "$RC"
  fi

  CUR_REM=$(tr -d '\r' < "$LOG" | sed -nE 's/.*remaining in scope: ([0-9]+).*/\1/p' | head -n1 || true)
  TARGET_CNT=$(tr -d '\r' < "$LOG" | sed -nE 's/.*Target accounts: ([0-9]+).*/\1/p' | head -n1 || true)
  UPDATED_GISTS=$(tr -d '\r' < "$LOG" | sed -nE 's/.*Child Gist summary: updated=([0-9]+).*/\1/p' | head -n1 || true)
  UPDATED_GISTS="${UPDATED_GISTS:-0}"
  HIT_RL=0
  if grep -q "rate_limit_stopped=True" "$LOG"; then
    HIT_RL=1
  fi
  rm -f "$LOG"

  if [ "$UPDATED_GISTS" -gt 0 ]; then
    if [ "$WINDOW_START_TS" -eq 0 ]; then
      WINDOW_START_TS="$PATCH_TS_BEFORE"
    fi
    WINDOW_UPDATED=$(( WINDOW_UPDATED + UPDATED_GISTS ))
  fi

  if [ "${TARGET_CNT:-0}" -eq 0 ] || [ "${CUR_REM:-0}" -eq 0 ]; then
    echo "🎉 All classifiable X Users accounts finished!"
    break
  fi
  if [ "$CUR_REM" = "$PREV_REM" ] && [ "$HIT_RL" -eq 0 ] && [ "$UPDATED_GISTS" -eq 0 ]; then
    echo "🎉 Finished! (remaining unclassifiable accounts: ${CUR_REM:-0})"
    break
  fi

  if [ "$HIT_RL" -eq 1 ]; then
    echo "⏳ Hit GitHub Gist-edit hourly limit (window_updated=${WINDOW_UPDATED}). Keeping cache & sleeping 20m before retry..."
    sleep 1200
    continue
  fi

  PREV_REM="$CUR_REM"
  # 予算上限で途中打ち切りされた場合は未消化分のキャッシュを保持、全消化できたバッチはキャッシュ解放
  if [ "$UPDATED_GISTS" -lt "$REMAINING_BUDGET" ]; then
    rm -f data/classify_cache_x.json
  fi
done
