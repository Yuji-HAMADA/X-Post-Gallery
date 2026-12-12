#!/bin/bash
set -euo pipefail

# ==============================================================================
# run_master_loop_local.sh
# タイムライン収集 (1巡) と 個別フェッチ (キュー処理) を連続反復する統合ループスクリプト
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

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
  --classify-and-prune      Classify fetched Slot 1 posts (real/anime/other) and auto-prune 'other' (excludes Candidates)

All other options (e.g., -n, --num-existing, --scroll-batch-size, --rate-limit-wait,
--slot, --no-headless) are forwarded to run_expand_timeline_local.sh / run_scheduled_fetch_local.sh.
EOF
  local help_py=""
  if [ -x "$PROJECT_DIR/.venv/bin/python" ]; then
    help_py="$PROJECT_DIR/.venv/bin/python"
  elif [ -x "$PROJECT_DIR/venv/bin/python" ]; then
    help_py="$PROJECT_DIR/venv/bin/python"
  fi
  if [ -n "$help_py" ] && [ -f "$PROJECT_DIR/scripts/expand_timeline_candidates.py" ]; then
    echo ""
    echo "--- expand_timeline_candidates.py options ---"
    "$help_py" "$PROJECT_DIR/scripts/expand_timeline_candidates.py" --help
  fi
}

# --platform / --max-cycles / --classify-and-prune / --help 引数を解析し、残りを子スクリプトへ引き継ぐ
PASS_ARGS=()
SCHEDULED_EXTRA_ARGS=()
MAX_CYCLES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_usage
      exit 0
      ;;
    --classify-and-prune)
      SCHEDULED_EXTRA_ARGS+=("--classify-and-prune")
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

source "$SCRIPT_DIR/platform_env.sh"
load_project_env "$PROJECT_DIR"
resolve_platform_env "$PROJECT_DIR"

CYCLE=0
STOP_REQUESTED=0

# Ctrl-C / SIGTERM 受信時は子プロセス（expand_timeline_candidates.py 等）の
# Master Gist フラッシュ完了を待ってから安全にループを終了する
trap 'STOP_REQUESTED=1; echo -e "\n🛑 Interrupt received. Waiting for current step to finish & flush Master Gist..."' INT TERM

while true; do
  CYCLE=$((CYCLE + 1))
  echo ""
  echo "=================================================="
  if [[ "$MAX_CYCLES" -gt 0 ]]; then
    echo "🔄 [$(date '+%Y-%m-%d %H:%M:%S')] Starting Loop Cycle #$CYCLE/$MAX_CYCLES (Platform: $PLATFORM_LABEL)"
  else
    echo "🔄 [$(date '+%Y-%m-%d %H:%M:%S')] Starting Loop Cycle #$CYCLE (Platform: $PLATFORM_LABEL)"
  fi
  echo "=================================================="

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
  if [[ "$STOP_REQUESTED" -eq 1 ]]; then
    echo "🛑 Master loop stopped cleanly."
    exit 0
  fi

  # 2. 続けてスケジュール・キューフェッチを実行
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

  # 2.5. X フォロー中アカウント一覧の定期自動同期（デフォルト 6 時間ごと、following.json のみ更新）
  FOLLOW_PY=""
  if [ -x "$PROJECT_DIR/.venv/bin/python" ]; then
    FOLLOW_PY="$PROJECT_DIR/.venv/bin/python"
  elif [ -x "$PROJECT_DIR/venv/bin/python" ]; then
    FOLLOW_PY="$PROJECT_DIR/venv/bin/python"
  fi
  if [[ "${PLATFORM:-x}" == "x" && -n "$FOLLOW_PY" && -f "$SCRIPT_DIR/sync_x_following.py" ]]; then
    set +e
    "$FOLLOW_PY" "$SCRIPT_DIR/sync_x_following.py" --min-interval-hours 6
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
