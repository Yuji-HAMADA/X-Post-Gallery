#!/bin/bash
set -euo pipefail

# ==============================================================================
# run_master_loop_local.sh
# タイムライン収集 (1巡) と 個別フェッチ (キュー処理) を連続反復する統合ループスクリプト
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

source "$SCRIPT_DIR/platform_env.sh"

show_usage() {
  cat <<'EOF'
Usage: run_master_loop_local.sh [OPTIONS] [EXPAND_TIMELINE_OPTIONS...]
       run_master_loop_instagram_local.sh [OPTIONS] [EXPAND_TIMELINE_OPTIONS...]
       run_master_loop_tiktok_local.sh [OPTIONS] [EXPAND_TIMELINE_OPTIONS...]

Master Loop Options:
  -h, --help                Show this help message and exit
  --platform <x|instagram|tiktok>
                            Target platform (default: $PLATFORM or x)
  --max-cycles <N>          Stop master loop after N full cycles (0 = unlimited)
  --classify-and-prune      Classify fetched posts (real/anime/other) and auto-prune 'other' for non-Candidate accounts (Step 0 orange-to-green, Step 1, Slot 0, Slot 1)
  --orange-max-accounts <N> Max orange-badge accounts promoted in Step 0 per cycle when --classify-and-prune is set (default: 40)
  --orange-max-child-gists <N>
                            Max child Gist PATCHes in Step 0 per cycle (default: 30; 0 = skip Step 0)
  --orange-apply-delay <SEC>
                            Delay seconds between child Gist PATCHes in Step 0 (default: 3.0)
  --orange-min-shared-budget <N>
                            Skip orange-to-green pass immediately when fewer than N shared Gist slots remain (default: 5; 0 = disable)
  --no-interleave-orange    Run orange-to-green only at Step 0 instead of interleaving after Step 1 & Step 2
  --auto-full-fetch <N>     Auto full-fetch up to N unbadged accounts after Step 2 per cycle (default: 0 = disabled; orange without --classify-and-prune, green with it; defers to next cycle on 429)
  --auto-full-fetch-scope <pinned|favorites|all>
                            Gallery scope for --auto-full-fetch (default: favorites = Pinned -> Favorites)
  --auto-full-fetch-order <priority|lightest|recent>
                            Selection order for --auto-full-fetch (default: priority = group order, newest post first)
  --following-sync-interval <HOURS>
                            Minimum hours between X following syncs (default: 0 = sync every cycle)

All other options (e.g., -n, --num-existing, --scroll-batch-size, --rate-limit-wait,
--adaptive-cooldown, --slot, --no-headless) are forwarded to run_expand_timeline_local.sh / run_scheduled_fetch_local.sh.
EOF
  local help_py
  help_py="$(find_venv_python "$PROJECT_DIR")"
  if [ -n "$help_py" ] && [ -f "$PROJECT_DIR/scripts/expand_timeline_candidates.py" ]; then
    echo ""
    echo "--- expand_timeline_candidates.py options ---"
    "$help_py" "$PROJECT_DIR/scripts/expand_timeline_candidates.py" --help
  fi
}

# --platform / --max-cycles / --rate-limit-wait / --classify-and-prune / --help 引数を解析し、残りを子スクリプトへ引き継ぐ
PASS_ARGS=()
SCHEDULED_EXTRA_ARGS=()
MAX_CYCLES=0
CLASSIFY_AND_PRUNE=0
ORANGE_PROMOTE_MAX_ACCOUNTS="${ORANGE_PROMOTE_MAX_ACCOUNTS:-40}"
ORANGE_PROMOTE_MAX_CHILD_GISTS="${ORANGE_PROMOTE_MAX_CHILD_GISTS:-30}"
ORANGE_PROMOTE_APPLY_DELAY="${ORANGE_PROMOTE_APPLY_DELAY:-3.0}"
ORANGE_MIN_SHARED_BUDGET="${ORANGE_MIN_SHARED_BUDGET:-5}"
ORANGE_INTERLEAVE=1
AUTO_FULL_FETCH_LIMIT="${AUTO_FULL_FETCH_LIMIT:-0}"
AUTO_FULL_FETCH_SCOPE="${AUTO_FULL_FETCH_SCOPE:-favorites}"
AUTO_FULL_FETCH_ORDER="${AUTO_FULL_FETCH_ORDER:-priority}"
FOLLOWING_SYNC_MIN_INTERVAL_HOURS="${FOLLOWING_SYNC_MIN_INTERVAL_HOURS:-0}"
ADAPTIVE_COOLDOWN=0
ACCOUNT_COOLDOWN_VAL="5"
ACCOUNT_COOLDOWN_JITTER_VAL="10"
RATE_LIMIT_WAIT="${RATE_LIMIT_WAIT:-900}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_usage
      exit 0
      ;;
    --classify-and-prune)
      CLASSIFY_AND_PRUNE=1
      PASS_ARGS+=("--classify-and-prune")
      shift
      ;;
    --adaptive-cooldown)
      ADAPTIVE_COOLDOWN=1
      PASS_ARGS+=("--adaptive-cooldown")
      shift
      ;;
    --account-cooldown)
      ACCOUNT_COOLDOWN_VAL="$2"
      PASS_ARGS+=("$1" "$2")
      shift 2
      ;;
    --account-cooldown=*)
      ACCOUNT_COOLDOWN_VAL="${1#*=}"
      PASS_ARGS+=("$1")
      shift
      ;;
    --account-cooldown-jitter)
      ACCOUNT_COOLDOWN_JITTER_VAL="$2"
      PASS_ARGS+=("$1" "$2")
      shift 2
      ;;
    --account-cooldown-jitter=*)
      ACCOUNT_COOLDOWN_JITTER_VAL="${1#*=}"
      PASS_ARGS+=("$1")
      shift
      ;;
    --auto-full-fetch)
      AUTO_FULL_FETCH_LIMIT="$2"
      shift 2
      ;;
    --auto-full-fetch=*)
      AUTO_FULL_FETCH_LIMIT="${1#*=}"
      shift
      ;;
    --auto-full-fetch-scope)
      AUTO_FULL_FETCH_SCOPE="$2"
      shift 2
      ;;
    --auto-full-fetch-scope=*)
      AUTO_FULL_FETCH_SCOPE="${1#*=}"
      shift
      ;;
    --auto-full-fetch-order)
      AUTO_FULL_FETCH_ORDER="$2"
      shift 2
      ;;
    --auto-full-fetch-order=*)
      AUTO_FULL_FETCH_ORDER="${1#*=}"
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
    --orange-max-accounts)
      ORANGE_PROMOTE_MAX_ACCOUNTS="$2"
      shift 2
      ;;
    --orange-max-accounts=*)
      ORANGE_PROMOTE_MAX_ACCOUNTS="${1#*=}"
      shift
      ;;
    --orange-max-child-gists)
      ORANGE_PROMOTE_MAX_CHILD_GISTS="$2"
      shift 2
      ;;
    --orange-max-child-gists=*)
      ORANGE_PROMOTE_MAX_CHILD_GISTS="${1#*=}"
      shift
      ;;
    --orange-apply-delay)
      ORANGE_PROMOTE_APPLY_DELAY="$2"
      shift 2
      ;;
    --orange-apply-delay=*)
      ORANGE_PROMOTE_APPLY_DELAY="${1#*=}"
      shift
      ;;
    --orange-min-shared-budget)
      ORANGE_MIN_SHARED_BUDGET="$2"
      shift 2
      ;;
    --orange-min-shared-budget=*)
      ORANGE_MIN_SHARED_BUDGET="${1#*=}"
      shift
      ;;
    --no-interleave-orange)
      ORANGE_INTERLEAVE=0
      shift
      ;;
    --rate-limit-wait)
      if [[ $# -lt 2 ]]; then
        echo "❌ Error: --rate-limit-wait requires a numeric argument." >&2
        exit 1
      fi
      RATE_LIMIT_WAIT="$2"
      PASS_ARGS+=("$1" "$2")
      shift 2
      ;;
    --rate-limit-wait=*)
      RATE_LIMIT_WAIT="${1#*=}"
      PASS_ARGS+=("$1")
      shift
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
    *)
      PASS_ARGS+=("$1")
      shift
      ;;
  esac
done

if ! [[ "$MAX_CYCLES" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --max-cycles must be a non-negative integer (got: '$MAX_CYCLES')." >&2
  exit 1
fi
if ! [[ "$RATE_LIMIT_WAIT" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --rate-limit-wait must be a non-negative integer (got: '$RATE_LIMIT_WAIT')." >&2
  exit 1
fi
if ! [[ "$ORANGE_PROMOTE_MAX_ACCOUNTS" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --orange-max-accounts must be a non-negative integer (got: '$ORANGE_PROMOTE_MAX_ACCOUNTS')." >&2
  exit 1
fi
if ! [[ "$ORANGE_PROMOTE_MAX_CHILD_GISTS" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --orange-max-child-gists must be a non-negative integer (got: '$ORANGE_PROMOTE_MAX_CHILD_GISTS')." >&2
  exit 1
fi
if ! [[ "$ORANGE_MIN_SHARED_BUDGET" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --orange-min-shared-budget must be a non-negative integer (got: '$ORANGE_MIN_SHARED_BUDGET')." >&2
  exit 1
fi
if ! [[ "$AUTO_FULL_FETCH_LIMIT" =~ ^[0-9]+$ ]]; then
  echo "❌ Error: --auto-full-fetch must be a non-negative integer (got: '$AUTO_FULL_FETCH_LIMIT')." >&2
  exit 1
fi
if ! [[ "$FOLLOWING_SYNC_MIN_INTERVAL_HOURS" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  echo "❌ Error: --following-sync-interval must be a non-negative number (got: '$FOLLOWING_SYNC_MIN_INTERVAL_HOURS')." >&2
  exit 1
fi

load_project_env "$PROJECT_DIR"
resolve_platform_env "$PROJECT_DIR"

CYCLE=0
STOP_REQUESTED=0

# Ctrl-C / SIGTERM 受信時は子プロセス（expand_timeline_candidates.py 等）の
# Master Gist フラッシュ完了を待ってから安全にループを終了する
trap 'STOP_REQUESTED=1; echo -e "\n🛑 Interrupt received. Waiting for current step to finish & flush Master Gist..."' INT TERM

wait_for_rate_limit() {
  local step_label="$1"
  local wait_sec="$RATE_LIMIT_WAIT"
  local wait_reason="fixed (${RATE_LIMIT_WAIT}s)"
  if [[ "${PLATFORM:-x}" == "x" && "$RATE_LIMIT_WAIT" -gt 0 ]]; then
    local rl_py rl_json parsed_wait parsed_reason
    rl_py="$(find_venv_python "$PROJECT_DIR")"
    if [[ -n "$rl_py" && -f "$SCRIPT_DIR/adaptive_cooldown.py" ]]; then
      rl_json=$("$rl_py" "$SCRIPT_DIR/adaptive_cooldown.py" rate-limit-wait --fallback "$RATE_LIMIT_WAIT" 2>/dev/null || echo "")
      if [[ -n "$rl_json" ]] && command -v jq >/dev/null 2>&1; then
        parsed_wait=$(echo "$rl_json" | jq -r '.wait_sec // empty' 2>/dev/null || echo "")
        parsed_reason=$(echo "$rl_json" | jq -r '.reason // empty' 2>/dev/null || echo "")
        if [[ "$parsed_wait" =~ ^[0-9]+$ ]]; then
          wait_sec="$parsed_wait"
          [ -n "$parsed_reason" ] && wait_reason="$parsed_reason"
        fi
      fi
    fi
  fi
  echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Rate limit detected in $step_label (exit 42). Waiting ${wait_sec}s [$wait_reason] before resuming..."
  local remaining="$wait_sec"
  while [[ "$remaining" -gt 0 && "$STOP_REQUESTED" -eq 0 ]]; do
    local chunk=5
    if [[ "$remaining" -lt "$chunk" ]]; then
      chunk="$remaining"
    fi
    sleep "$chunk" || true
    remaining=$((remaining - chunk))
  done
}

run_orange_promote_pass() {
  local step_label="$1"
  if [[ "$CLASSIFY_AND_PRUNE" -ne 1 || "${PLATFORM:-x}" != "x" || "$ORANGE_PROMOTE_MAX_CHILD_GISTS" -le 0 ]]; then
    return 0
  fi
  local orange_py
  orange_py="$(find_venv_python "$PROJECT_DIR")"
  if [[ -z "$orange_py" || ! -f "$SCRIPT_DIR/classify_full_fetched.py" ]]; then
    return 0
  fi
  echo "▶️ [$step_label] Running classify_full_fetched.py (1 pass: max_accounts=$ORANGE_PROMOTE_MAX_ACCOUNTS, max_child_gists=$ORANGE_PROMOTE_MAX_CHILD_GISTS, min_shared_budget=$ORANGE_MIN_SHARED_BUDGET, apply_delay=${ORANGE_PROMOTE_APPLY_DELAY}s)..."
  local pass_log pass_rc=0
  pass_log=$(mktemp)
  set +e
  "$orange_py" -u "$SCRIPT_DIR/classify_full_fetched.py" \
    --platform x \
    --scope all \
    --max-accounts "$ORANGE_PROMOTE_MAX_ACCOUNTS" \
    --max-child-gists "$ORANGE_PROMOTE_MAX_CHILD_GISTS" \
    --min-shared-budget "$ORANGE_MIN_SHARED_BUDGET" \
    --apply-delay "$ORANGE_PROMOTE_APPLY_DELAY" \
    --apply \
    2>&1 | tee "$pass_log"
  pass_rc=${PIPESTATUS[0]}
  set -e
  if grep -q "No orange-badge accounts remaining" "$pass_log" 2>/dev/null; then
    ORANGE_REMAINING_IN_CYCLE=0
  fi
  rm -f "$pass_log"
  if [[ "$pass_rc" -ne 0 ]]; then
    echo "⚠️ Warning: classify_full_fetched.py exited with code $pass_rc in $step_label. Proceeding with master loop."
  fi
  if [[ "$STOP_REQUESTED" -eq 1 ]]; then
    echo "🛑 Master loop stopped cleanly."
    exit 0
  fi
}

while true; do
  CYCLE=$((CYCLE + 1))
  ORANGE_REMAINING_IN_CYCLE=1
  echo ""
  echo "=================================================="
  if [[ "$MAX_CYCLES" -gt 0 ]]; then
    echo "🔄 [$(date '+%Y-%m-%d %H:%M:%S')] Starting Loop Cycle #$CYCLE/$MAX_CYCLES (Platform: $PLATFORM_LABEL)"
  else
    echo "🔄 [$(date '+%Y-%m-%d %H:%M:%S')] Starting Loop Cycle #$CYCLE (Platform: $PLATFORM_LABEL)"
  fi
  echo "=================================================="

  # 0. --classify-and-prune 有効時（X のみ）: 残オレンジバッジをグリーン化する処理を1巡実行（枠不足なら即スキップ）
  run_orange_promote_pass "Step 0"

  # 1. タイムライン収集（1巡分）の実行
  echo "▶️ [Step 1/3] Running run_expand_timeline_local.sh (--max-cycles 1)..."
  set +e
  "$SCRIPT_DIR/run_expand_timeline_local.sh" --max-cycles 1 "${PASS_ARGS[@]}"
  STEP1_RC=$?
  set -e
  if [[ "$STEP1_RC" -eq 41 ]]; then
    echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Auth session expired for $PLATFORM_LABEL (exit 41). Stopping master loop immediately." >&2
    exit 41
  fi
  if [[ "$STEP1_RC" -eq 45 ]]; then
    echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] GitHub API authentication failed (HTTP 401 / exit 45). Check GH_TOKEN/GITHUB_TOKEN in .env or shell environment. Stopping master loop immediately." >&2
    exit 45
  fi
  if [[ "$STEP1_RC" -eq 42 ]]; then
    wait_for_rate_limit "Step 1"
  fi
  if [[ "$STOP_REQUESTED" -eq 1 ]]; then
    echo "🛑 Master loop stopped cleanly."
    exit 0
  fi

  # 1.5. タイムライン収集後に Gist 編集枠が回復していればオレンジ→グリーン化を再開（インターリーブ）
  if [[ "$ORANGE_INTERLEAVE" -eq 1 && "$ORANGE_REMAINING_IN_CYCLE" -ne 0 ]]; then
    run_orange_promote_pass "Step 1.5"
  fi

  # 2. 続けてスケジュール・キューフェッチを実行（レート制限 exit 42 時は待機後に同じ Step 2 を再開して残件を消化）
  while true; do
    echo "▶️ [Step 2/3] Running run_scheduled_fetch_local.sh..."
    set +e
    "$SCRIPT_DIR/run_scheduled_fetch_local.sh" "${PASS_ARGS[@]}" "${SCHEDULED_EXTRA_ARGS[@]}"
    STEP2_RC=$?
    set -e
    if [[ "$STEP2_RC" -eq 41 ]]; then
      echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Auth session expired for $PLATFORM_LABEL (exit 41). Stopping master loop immediately." >&2
      exit 41
    fi
    if [[ "$STEP2_RC" -eq 45 ]]; then
      echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] GitHub API authentication failed (HTTP 401 / exit 45). Check GH_TOKEN/GITHUB_TOKEN in .env or shell environment. Stopping master loop immediately." >&2
      exit 45
    fi
    if [[ "$STOP_REQUESTED" -eq 1 ]]; then
      echo "🛑 Master loop stopped cleanly."
      exit 0
    fi
    if [[ "$STEP2_RC" -eq 42 ]]; then
      wait_for_rate_limit "Step 2"
      if [[ "$STOP_REQUESTED" -eq 1 ]]; then
        echo "🛑 Master loop stopped cleanly."
        exit 0
      fi
      echo "🔁 [$(date '+%Y-%m-%d %H:%M:%S')] Resuming Step 2/3 (remaining slot queue entries)..."
      continue
    fi
    break
  done

  # 2.4. スロット巡回後に Gist 編集枠が回復していればオレンジ→グリーン化を再開（インターリーブ）
  if [[ "$ORANGE_INTERLEAVE" -eq 1 && "$ORANGE_REMAINING_IN_CYCLE" -ne 0 ]]; then
    run_orange_promote_pass "Step 2.4"
  fi

  # 2.5a. --auto-full-fetch 指定時（X のみ）: バッジなしアカウントを最大 N 件だけ自動 --fetch-all
  # （exit 42 時は待機せず切り上げて Step 3 / 次サイクルへ回す）
  if [[ "$AUTO_FULL_FETCH_LIMIT" -gt 0 && "${PLATFORM:-x}" == "x" ]]; then
    AFF_PY="$(find_venv_python "$PROJECT_DIR")"
    if [[ -n "$AFF_PY" && -f "$SCRIPT_DIR/auto_full_fetch.py" ]]; then
      AFF_ARGS=(
        --platform x
        --limit "$AUTO_FULL_FETCH_LIMIT"
        --scope "$AUTO_FULL_FETCH_SCOPE"
        --order "$AUTO_FULL_FETCH_ORDER"
        --account-cooldown "$ACCOUNT_COOLDOWN_VAL"
        --account-cooldown-jitter "$ACCOUNT_COOLDOWN_JITTER_VAL"
      )
      if [[ "$CLASSIFY_AND_PRUNE" -eq 1 ]]; then
        AFF_ARGS+=(--classify-and-prune)
      fi
      if [[ "$ADAPTIVE_COOLDOWN" -eq 1 ]]; then
        AFF_ARGS+=(--adaptive-cooldown)
      fi
      echo "▶️ [Step 2.5] Running auto_full_fetch.py (limit=$AUTO_FULL_FETCH_LIMIT, scope=$AUTO_FULL_FETCH_SCOPE, order=$AUTO_FULL_FETCH_ORDER)..."
      set +e
      "$AFF_PY" -u "$SCRIPT_DIR/auto_full_fetch.py" "${AFF_ARGS[@]}"
      AFF_RC=$?
      set -e
      if [[ "$AFF_RC" -eq 41 ]]; then
        echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Auth session expired for $PLATFORM_LABEL in Step 2.5 (exit 41). Stopping master loop immediately." >&2
        exit 41
      fi
      if [[ "$AFF_RC" -eq 45 ]]; then
        echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] GitHub API authentication failed in Step 2.5 (HTTP 401 / exit 45). Stopping master loop immediately." >&2
        exit 45
      fi
      if [[ "$AFF_RC" -ne 0 && "$AFF_RC" -ne 130 ]]; then
        echo "⚠️ Warning: auto_full_fetch.py exited with code $AFF_RC. Proceeding with master loop."
      fi
      if [[ "$STOP_REQUESTED" -eq 1 || "$AFF_RC" -eq 130 ]]; then
        echo "🛑 Master loop stopped cleanly."
        exit 0
      fi
    fi
  fi

  # 2.5b. X フォロー中アカウント一覧の自動同期（デフォルト毎サイクル = 0h、following.json のみ更新）
  FOLLOW_PY="$(find_venv_python "$PROJECT_DIR")"
  if [[ "${PLATFORM:-x}" == "x" && -n "$FOLLOW_PY" && -f "$SCRIPT_DIR/sync_x_following.py" ]]; then
    set +e
    "$FOLLOW_PY" "$SCRIPT_DIR/sync_x_following.py" --min-interval-hours "$FOLLOWING_SYNC_MIN_INTERVAL_HOURS"
    FOLLOW_RC=$?
    set -e
    if [[ "$FOLLOW_RC" -ne 0 ]]; then
      echo "⚠️ Warning: sync_x_following.py exited with code $FOLLOW_RC. Proceeding with master loop."
    fi
  fi
  if [[ "$STOP_REQUESTED" -eq 1 ]]; then
    echo "🛑 Master loop stopped cleanly."
    exit 0
  fi

  # 3. タイムライン収集および詳細取得完了後のギャラリーソート実行
  echo "▶️ [Step 3/3] Running run_sort_master_local.sh (Sorting Master Gallery)..."
  "$SCRIPT_DIR/run_sort_master_local.sh" || echo "⚠️ Warning: Master gallery sort encountered an error."
  if [[ "$STOP_REQUESTED" -eq 1 ]]; then
    echo "🛑 Master loop stopped cleanly."
    exit 0
  fi

  if [[ "$MAX_CYCLES" -gt 0 && "$CYCLE" -ge "$MAX_CYCLES" ]]; then
    echo "🏁 Completed Loop Cycle #$CYCLE/$MAX_CYCLES (Platform: $PLATFORM_LABEL). Stopping master loop."
    break
  fi

  echo "✅ Completed Loop Cycle #$CYCLE (Platform: $PLATFORM_LABEL). Repeating cycle..."
done
