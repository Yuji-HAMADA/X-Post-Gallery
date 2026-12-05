#!/bin/bash
# ==============================================================================
# run_tiktok_following_loop_local.sh
# TikTok の Following タイムライン取り込みを安全な長時間間隔（デフォルト 6 時間 +
# 0〜30 分ランダムジッター）で定期実行する専用ラッパー。
# - 個別プロフィール巡回は行わず、タイムライン取り込み (--max-cycles 1) のみ実行
# - 認証/CAPTCHA (exit 41) またはレート制限 (exit 42) 検知時は即座に停止
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

# run_expand_timeline_local.sh / run_sort_master_local.sh は環境変数 PLATFORM で
# ロックファイル・Gist ID・認証ファイルを X と完全分離する
export PLATFORM="tiktok"

INTERVAL_HOURS=6
JITTER_MINUTES=30
SCROLL_BATCH_SIZE=25
TIMELINE_URL="https://www.tiktok.com/following"
MAX_RUNS=0
EXTRA_ARGS=()

show_usage() {
  cat <<'EOF'
Usage: run_tiktok_following_loop_local.sh [OPTIONS] [EXTRA_EXPAND_ARGS...]

Options:
  -h, --help                   Show this help message and exit
  --interval-hours <HOURS>     Base hours between runs (default: 6)
  --jitter-minutes <MINUTES>   Random extra minutes (0..MINUTES) added to sleep (default: 30)
  --scroll-batch-size <N>      Feed scroll steps per run (default: 25)
  --timeline-url <URL>         TikTok timeline URL (default: https://www.tiktok.com/following)
  --max-runs <N>               Stop after N runs (default: 0 = unlimited)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      show_usage
      exit 0
      ;;
    --interval-hours)
      INTERVAL_HOURS="$2"
      shift 2
      ;;
    --interval-hours=*)
      INTERVAL_HOURS="${1#*=}"
      shift
      ;;
    --jitter-minutes)
      JITTER_MINUTES="$2"
      shift 2
      ;;
    --jitter-minutes=*)
      JITTER_MINUTES="${1#*=}"
      shift
      ;;
    --scroll-batch-size)
      SCROLL_BATCH_SIZE="$2"
      shift 2
      ;;
    --scroll-batch-size=*)
      SCROLL_BATCH_SIZE="${1#*=}"
      shift
      ;;
    --timeline-url)
      TIMELINE_URL="$2"
      shift 2
      ;;
    --timeline-url=*)
      TIMELINE_URL="${1#*=}"
      shift
      ;;
    --max-runs)
      MAX_RUNS="$2"
      shift 2
      ;;
    --max-runs=*)
      MAX_RUNS="${1#*=}"
      shift
      ;;
    *)
      EXTRA_ARGS+=("$1")
      shift
      ;;
  esac
done

for num_pair in "interval-hours:$INTERVAL_HOURS" "jitter-minutes:$JITTER_MINUTES" "scroll-batch-size:$SCROLL_BATCH_SIZE" "max-runs:$MAX_RUNS"; do
  key="${num_pair%%:*}"
  val="${num_pair#*:}"
  if ! [[ "$val" =~ ^[0-9]+$ ]]; then
    echo "❌ Error: --$key must be a non-negative integer (got: '$val')." >&2
    exit 1
  fi
done

trap 'echo -e "\n🛑 TikTok following loop stopped."; exit 0' INT TERM

RUN=0
while true; do
  RUN=$((RUN + 1))
  echo ""
  echo "=================================================="
  if [ "$MAX_RUNS" -gt 0 ]; then
    echo "🎵 [$(date '+%Y-%m-%d %H:%M:%S')] TikTok Following Sync #$RUN/$MAX_RUNS"
  else
    echo "🎵 [$(date '+%Y-%m-%d %H:%M:%S')] TikTok Following Sync #$RUN"
  fi
  echo "  URL              : $TIMELINE_URL"
  echo "  Scroll Batch     : $SCROLL_BATCH_SIZE"
  echo "  Interval         : ${INTERVAL_HOURS}h (+0..${JITTER_MINUTES}m jitter)"
  echo "=================================================="

  set +e
  "$SCRIPT_DIR/run_expand_timeline_local.sh" \
    --timeline-url "$TIMELINE_URL" \
    --scroll-batch-size "$SCROLL_BATCH_SIZE" \
    --max-cycles 1 \
    "${EXTRA_ARGS[@]}"
  RC=$?
  set -e

  if [ "$RC" -eq 41 ]; then
    echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] TikTok auth/CAPTCHA detected (exit 41). Stopping loop immediately to protect account." >&2
    exit 41
  fi
  if [ "$RC" -eq 42 ]; then
    echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] TikTok rate limit detected (exit 42). Stopping loop immediately to protect account." >&2
    exit 42
  fi
  if [ "$RC" -ne 0 ]; then
    echo "⚠️ [$(date '+%Y-%m-%d %H:%M:%S')] TikTok timeline sync exited with code $RC. Stopping loop safely." >&2
    exit "$RC"
  fi

  # Master ギャラリーの軽量ソート（export PLATFORM="tiktok" により TikTok Master をソート）
  "$SCRIPT_DIR/run_sort_master_local.sh" || echo "⚠️ Warning: TikTok master gallery sort failed."

  if [ "$MAX_RUNS" -gt 0 ] && [ "$RUN" -ge "$MAX_RUNS" ]; then
    echo "🏁 Completed $RUN/$MAX_RUNS TikTok Following sync run(s). Exiting."
    break
  fi

  EXTRA_MIN=0
  if [ "$JITTER_MINUTES" -gt 0 ]; then
    EXTRA_MIN=$(( RANDOM % (JITTER_MINUTES + 1) ))
  fi
  SLEEP_SEC=$(( INTERVAL_HOURS * 3600 + EXTRA_MIN * 60 ))
  NEXT_TIME=$(date -d "+${SLEEP_SEC} seconds" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "+${SLEEP_SEC}s")
  echo "😴 [$(date '+%Y-%m-%d %H:%M:%S')] Sleeping ${INTERVAL_HOURS}h ${EXTRA_MIN}m (${SLEEP_SEC}s). Next run around: $NEXT_TIME"
  sleep "$SLEEP_SEC"
done
