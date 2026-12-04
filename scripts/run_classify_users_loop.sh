#!/bin/bash
# ==============================================================================
# run_classify_users_loop.sh
# X Users ギャラリーの未分類アカウントをバッチ分割で全量分類＆Gist反映するループ。
# tmux セッション内での長時間放置実行を想定。
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

MAX_ACCOUNTS="${MAX_ACCOUNTS:-150}"
APPLY_DELAY="${APPLY_DELAY:-2.5}"
MIN_API_REMAINING="${MIN_API_REMAINING:-700}"

PREV_REM=-1
BATCH=0

trap 'echo -e "\n🛑 Classification loop interrupted (cache preserved at data/classify_cache_x.json)."; exit 0' INT TERM

while true; do
  BATCH=$((BATCH + 1))
  read -r REM RESET < <(gh api rate_limit --jq '.resources.core | "\(.remaining) \(.reset)"')
  echo "📊 [Batch #$BATCH | $(date '+%Y-%m-%d %H:%M:%S')] GitHub API remaining: $REM"
  if [ "$REM" -lt "$MIN_API_REMAINING" ]; then
    WAIT=$(( RESET - $(date +%s) + 15 ))
    [ "$WAIT" -lt 60 ] && WAIT=60
    echo "⏳ Rate limit low ($REM). Sleeping ${WAIT}s until reset..."
    sleep "$WAIT"
  fi

  LOG=$(mktemp)
  set +e
  ./venv/bin/python -u scripts/classify_media.py \
    --platform x \
    --scope users \
    --skip-classified \
    --skip-refetch \
    --max-accounts "$MAX_ACCOUNTS" \
    --apply-workers 1 \
    --apply-delay "$APPLY_DELAY" \
    --apply \
    | tee "$LOG"
  RC=${PIPESTATUS[0]}
  set -e

  if [ "$RC" -ne 0 ]; then
    echo "❌ Batch #$BATCH failed (exit $RC). Stopping loop (cache preserved for resume)."
    rm -f "$LOG"
    exit "$RC"
  fi

  CUR_REM=$(grep -oP 'remaining in scope: \K[0-9]+' "$LOG" | head -n1 || true)
  TARGET_CNT=$(grep -oP 'Target accounts: \K[0-9]+' "$LOG" | head -n1 || true)
  HAD_PATCH_FAIL=0
  if grep -q "Failed to update child Gist" "$LOG"; then
    HAD_PATCH_FAIL=1
  fi
  rm -f "$LOG"

  if [ "${TARGET_CNT:-0}" -eq 0 ] || [ "${CUR_REM:-0}" -eq 0 ] || [ "$CUR_REM" = "$PREV_REM" ]; then
    echo "🎉 All classifiable X Users accounts finished! (remaining unclassifiable: ${CUR_REM:-0})"
    break
  fi
  PREV_REM="$CUR_REM"

  if [ "$HAD_PATCH_FAIL" -eq 0 ]; then
    rm -f data/classify_cache_x.json
  else
    echo "⚠️ Some child Gist PATCHes failed (secondary rate limit). Waiting 10m & keeping cache for retry..."
    sleep 600
  fi
done
