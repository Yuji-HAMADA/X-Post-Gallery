#!/bin/bash
# ==============================================================================
# run_classify_users_loop.sh
# X Users ギャラリーの未分類アカウントをバッチ分割で全量分類＆Gist反映するループ。
# GitHub の Gist 編集二次レート制限（約 100 件/時間）を尊重し、1 時間ウィンドウ内の
# 累計更新数が MAX_CHILD_GISTS (デフォルト 90) に達した時だけ残り時間を自動待機する。
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

MAX_ACCOUNTS="${MAX_ACCOUNTS:-120}"
MAX_CHILD_GISTS="${MAX_CHILD_GISTS:-90}"
APPLY_DELAY="${APPLY_DELAY:-1.5}"
MIN_API_REMAINING="${MIN_API_REMAINING:-500}"
WINDOW_SECONDS="${WINDOW_SECONDS:-3720}" # 62分（GitHub 60分ローリング枠の安全マージン込み）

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

  read -r REM RESET < <(gh api rate_limit --jq '.resources.core | "\(.remaining) \(.reset)"')
  echo "📊 [Batch #$BATCH | $(date '+%Y-%m-%d %H:%M:%S')] GitHub API remaining: $REM | Hourly Gist budget: ${REMAINING_BUDGET}/${MAX_CHILD_GISTS}"
  if [ "$REM" -lt "$MIN_API_REMAINING" ]; then
    WAIT=$(( RESET - $(date +%s) + 15 ))
    [ "$WAIT" -lt 60 ] && WAIT=60
    echo "⏳ Core rate limit low ($REM). Sleeping ${WAIT}s until reset..."
    sleep "$WAIT"
  fi

  PATCH_TS_BEFORE=$(date +%s)
  LOG=$(mktemp)
  set +e
  ./venv/bin/python -u scripts/classify_media.py \
    --platform x \
    --scope users \
    --skip-classified \
    --skip-refetch \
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

  CUR_REM=$(grep -oP 'remaining in scope: \K[0-9]+' "$LOG" | head -n1 || true)
  TARGET_CNT=$(grep -oP 'Target accounts: \K[0-9]+' "$LOG" | head -n1 || true)
  UPDATED_GISTS=$(grep -oP 'Child Gist summary: updated=\K[0-9]+' "$LOG" | head -n1 || true)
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
