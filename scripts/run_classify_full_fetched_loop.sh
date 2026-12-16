#!/bin/bash
# ==============================================================================
# run_classify_full_fetched_loop.sh
# オレンジバッジ（full_fetched=true, full_classified!=true）のアカウントを
# X クロールなしで GPU 分類・other prune・グリーンバッジ昇格するループスクリプト。
# GitHub の Gist 編集二次レート制限（約 100 件/時間）を尊重し、1 時間ウィンドウ内の
# 累計子 Gist 更新数が MAX_CHILD_GISTS (デフォルト 60) に達した時だけ残り時間を自動待機する。
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

source "$SCRIPT_DIR/platform_env.sh"

SCOPE="${SCOPE:-all}"
MAX_ACCOUNTS="${MAX_ACCOUNTS:-80}"
MAX_CHILD_GISTS="${MAX_CHILD_GISTS:-85}"
APPLY_DELAY="${APPLY_DELAY:-2.0}"
SKIP_REFETCH="${SKIP_REFETCH:-0}"
MIN_API_REMAINING="${MIN_API_REMAINING:-500}"
WINDOW_SECONDS="${WINDOW_SECONDS:-3660}" # 61分（スライディングウィンドウ安全マージン込み）
MIN_BATCH_BUDGET="${MIN_BATCH_BUDGET:-10}"
PRECLASSIFY_DURING_WAIT="${PRECLASSIFY_DURING_WAIT:-1}"
GIST_EDIT_LOG_FILE="${GIST_EDIT_LOG_FILE:-/tmp/x_post_gallery_gist_edits_${USER:-local}.log}"
BATCH_SIZE="${BATCH_SIZE:-}"
WORKERS="${WORKERS:-}"
FORCE_RECLASSIFY=0
DRY_RUN=0

show_usage() {
  cat <<'EOF'
Usage: run_classify_full_fetched_loop.sh [OPTIONS]

Promote orange-badge accounts (full_fetched=true, full_classified!=true)
to green-badge (full_classified=true) without crawling X.

Options:
  -h, --help                     Show this help message and exit
  --scope <all|pinned|favorites|users>
                                 Target account scope (default: all)
  --max-accounts <N>             Max accounts per batch (default: 80)
  --max-child-gists <N>          Max child Gist PATCHes per sliding hour (default: 85; 0 = unlimited)
  --apply-delay <SEC>            Initial delay seconds between child Gist PATCHes (default: 2.0; auto-adapts on 403/429)
  --min-batch-budget <N>         Min freed Gist-edit slots before resuming after sliding-window wait (default: 10)
  --no-preclassify               Disable GPU pre-classification into cache during rate-limit waits
  --batch-size <N>               ONNX inference batch size (default: classify_full_fetched.py default)
  --workers <N>                  Image download/preprocess worker threads
  --force                        Ignore existing cat tags / cache and re-classify
  --dry-run                      Run a single dry-run preview without modifying Gists
  --skip-refetch                 Skip re-fetching child Gists before patching (ONLY when crawler is stopped)
  --no-skip-refetch              Always re-fetch child Gists before patching (default; safe with running crawler)
  --window-seconds <SEC>         Sliding budget window in seconds (default: 3660)
  --min-api-remaining <N>        Minimum GitHub Core API remaining before waiting (default: 500)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_usage
      exit 0
      ;;
    --scope)
      SCOPE="$2"
      shift 2
      ;;
    --scope=*)
      SCOPE="${1#*=}"
      shift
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
    --min-batch-budget)
      MIN_BATCH_BUDGET="$2"
      shift 2
      ;;
    --min-batch-budget=*)
      MIN_BATCH_BUDGET="${1#*=}"
      shift
      ;;
    --no-preclassify)
      PRECLASSIFY_DURING_WAIT=0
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
    --force)
      FORCE_RECLASSIFY=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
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

resolve_venv_python "$PROJECT_DIR"

if [ "$DRY_RUN" = "1" ]; then
  EXTRA_ARGS=()
  [ -n "$BATCH_SIZE" ] && EXTRA_ARGS+=(--batch-size "$BATCH_SIZE")
  [ -n "$WORKERS" ] && EXTRA_ARGS+=(--workers "$WORKERS")
  [ "$FORCE_RECLASSIFY" = "1" ] && EXTRA_ARGS+=(--force)
  exec "$PYTHON_BIN" -u scripts/classify_full_fetched.py \
    --platform x \
    --scope "$SCOPE" \
    --max-accounts "$MAX_ACCOUNTS" \
    "${EXTRA_ARGS[@]}" \
    --dry-run
fi

echo "🚀 Starting orange-to-green loop: scope=$SCOPE, max_accounts=$MAX_ACCOUNTS, max_child_gists=$MAX_CHILD_GISTS (sliding ${WINDOW_SECONDS}s, min_resume=$MIN_BATCH_BUDGET), apply_delay=${APPLY_DELAY}s (adaptive), preclassify=$PRECLASSIFY_DURING_WAIT, skip_refetch=$SKIP_REFETCH, force=$FORCE_RECLASSIFY, batch_size=${BATCH_SIZE:-default}, workers=${WORKERS:-default}"

PREV_REM=-1
BATCH=0
RL_STREAK=0
CURRENT_APPLY_DELAY="$APPLY_DELAY"
PRECLASSIFIED_ALL=0

trap 'echo -e "\n🛑 Orange-to-green loop interrupted (cache preserved at data/classify_cache_x.json)."; exit 0' INT TERM

preclassify_next_batch() {
  local avail_sec="${1:-0}"
  if [ "$PRECLASSIFY_DURING_WAIT" != "1" ] || [ "$PRECLASSIFIED_ALL" = "1" ]; then
    return 0
  fi
  echo "⚡ [Pre-classify] Warming GPU classification cache for ALL remaining accounts during ~${avail_sec}s wait (no Gist writes)..."
  local pre_args=()
  [ "$FORCE_RECLASSIFY" = "1" ] && pre_args+=(--force)
  [ -n "$BATCH_SIZE" ] && pre_args+=(--batch-size "$BATCH_SIZE")
  [ -n "$WORKERS" ] && pre_args+=(--workers "$WORKERS")
  if "$PYTHON_BIN" -u scripts/classify_full_fetched.py \
    --platform x \
    --scope "$SCOPE" \
    --max-accounts 0 \
    "${pre_args[@]}" \
    --dry-run; then
    PRECLASSIFIED_ALL=1
  else
    echo "⚠️ [Pre-classify] Non-fatal error during pre-classification; continuing wait." >&2
  fi
}

while true; do
  BATCH=$((BATCH + 1))
  wait_github_gist_budget preclassify_next_batch
  wait_github_core_rate_limit "$BATCH"

  EXTRA_ARGS=()
  [ "$SKIP_REFETCH" = "1" ] && EXTRA_ARGS+=(--skip-refetch)
  [ "$FORCE_RECLASSIFY" = "1" ] && EXTRA_ARGS+=(--force)
  [ -n "$BATCH_SIZE" ] && EXTRA_ARGS+=(--batch-size "$BATCH_SIZE")
  [ -n "$WORKERS" ] && EXTRA_ARGS+=(--workers "$WORKERS")

  LOG=$(mktemp)
  set +e
  "$PYTHON_BIN" -u scripts/classify_full_fetched.py \
    --platform x \
    --scope "$SCOPE" \
    "${EXTRA_ARGS[@]}" \
    --max-accounts "$MAX_ACCOUNTS" \
    --max-child-gists "$REMAINING_BUDGET" \
    --edit-log-file "$GIST_EDIT_LOG_FILE" \
    --apply-delay "$CURRENT_APPLY_DELAY" \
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
  TARGET_CNT=$(tr -d '\r' < "$LOG" | sed -nE 's/.*Target orange accounts: ([0-9]+).*/\1/p' | head -n1 || true)
  UPDATED_GISTS=$(tr -d '\r' < "$LOG" | sed -nE 's/.*Child Gist summary: updated=([0-9]+).*/\1/p' | head -n1 || true)
  PROMOTED_CNT=$(tr -d '\r' < "$LOG" | sed -nE 's/.*promoted=([0-9]+).*/\1/p' | head -n1 || true)
  RETRY_AFTER_SEC=$(tr -d '\r' < "$LOG" | sed -nE 's/.*retry_after=([0-9]+).*/\1/p' | head -n1 || true)
  UPDATED_GISTS="${UPDATED_GISTS:-0}"
  PROMOTED_CNT="${PROMOTED_CNT:-0}"
  RETRY_AFTER_SEC="${RETRY_AFTER_SEC:-0}"
  HIT_RL=0
  if grep -q "rate_limit_stopped=True" "$LOG"; then
    HIT_RL=1
  fi
  rm -f "$LOG"

  if [ "${TARGET_CNT:-0}" -eq 0 ] || [ "${CUR_REM:-0}" -eq 0 ]; then
    echo "🎉 All orange-badge accounts promoted to green!"
    break
  fi
  if [ "$CUR_REM" = "$PREV_REM" ] && [ "$HIT_RL" -eq 0 ] && [ "$UPDATED_GISTS" -eq 0 ] && [ "$PROMOTED_CNT" -eq 0 ]; then
    echo "🎉 Finished! (remaining non-promotable orange accounts: ${CUR_REM:-0})"
    break
  fi

  PREV_REM="$CUR_REM"

  if [ "$HIT_RL" -eq 1 ]; then
    RL_STREAK=$((RL_STREAK + 1))
    BACKOFF_SEC="$(compute_rate_limit_backoff_sec "$RL_STREAK" "$RETRY_AFTER_SEC")"
    WAKE_TS=$(( $(date +%s) + BACKOFF_SEC ))
    # バッチ途中でバースト検知 (updated > 0) した時のみ apply_delay を引き上げる（時間枠満タンで 0 件弾き時は維持）
    if [ "$UPDATED_GISTS" -gt 0 ]; then
      CURRENT_APPLY_DELAY="$(bump_apply_delay "$CURRENT_APPLY_DELAY" 2.0 15.0)"
      echo "⚠️ Hit GitHub secondary rate limit mid-batch (updated=$UPDATED_GISTS, streak=$RL_STREAK, retry_after=${RETRY_AFTER_SEC}s). Raised apply_delay -> ${CURRENT_APPLY_DELAY}s."
    else
      echo "⚠️ Hit GitHub hourly Gist-edit limit (updated=0, streak=$RL_STREAK, retry_after=${RETRY_AFTER_SEC}s). Keeping apply_delay=${CURRENT_APPLY_DELAY}s."
    fi
    sleep_with_optional_preclassify \
      "$WAKE_TS" \
      "GitHub secondary rate-limit backoff (streak=$RL_STREAK)." \
      preclassify_next_batch
    continue
  fi

  RL_STREAK=0
  if [ "$UPDATED_GISTS" -gt 0 ]; then
    CURRENT_APPLY_DELAY="$(relax_apply_delay "$CURRENT_APPLY_DELAY" "$APPLY_DELAY" 0.5)"
  fi
done
