#!/bin/bash
set -euo pipefail

# ==============================================================================
# run_scheduled_fetch_local.sh
# GitHub Actions の scheduled_fetch.yml をローカル(Ubuntu)環境で実行するためのラッパー
# ==============================================================================

# --- 1. ディレクトリ移動と仮想環境の有効化 ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

source "$SCRIPT_DIR/platform_env.sh"
resolve_venv_python "$PROJECT_DIR"

# --- 引数の先読み（--help / --slot / --platform / --min-stale-days / --unfavorite-stale-days / --num-existing / --account-cooldown / --account-cooldown-jitter / --max-accounts-per-cycle 対応） ---
TARGET_SLOT="auto"
MIN_STALE_DAYS=""
UNFAVORITE_STALE_DAYS=""
NUM_EXISTING_OVERRIDE=""
ACCOUNT_COOLDOWN=5
ACCOUNT_COOLDOWN_SET=false
ACCOUNT_COOLDOWN_JITTER=0
ACCOUNT_COOLDOWN_JITTER_SET=false
ADAPTIVE_COOLDOWN=false
MAX_ACCOUNTS_PER_CYCLE=0
MAX_ACCOUNTS_PER_CYCLE_SET=false
CLASSIFY_AND_PRUNE=false
while [[ $# -gt 0 ]]; do
  case $1 in
    -h|--help)
      cat <<'EOF'
Usage: run_scheduled_fetch_local.sh [OPTIONS]

Options:
  -h, --help                         Show this help message and exit
  --slot <0|1|auto>                  Target queue slot (default: auto)
  --platform <x|instagram|tiktok>
                                     Target platform (default: $PLATFORM or x)
  --min-stale-days <DAYS>            Only crawl Slot 0 users whose Master Gist last media update is >= DAYS old
  --unfavorite-stale-days <DAYS>     Remove Slot 0 user from Favorites if crawl yields 0 new posts and last update >= DAYS old
  --num-existing <N>                 Override fetch count per user for Slot 0
  --account-cooldown <SEC>           Base cooldown seconds between accounts (default: 5; TikTok: 20)
  --account-cooldown-jitter <SEC>    Max random extra jitter seconds added to cooldown (default: 0; TikTok: 15)
  --adaptive-cooldown                Dynamically minimize cooldown using live X rate-limit headers & GitHub Gist edit budget
  --max-accounts-per-cycle <N>       Max accounts to process per run (default: 0=unlimited; TikTok: 15)
  --classify-and-prune               Classify fetched posts (real/anime/other) and auto-prune 'other' for Slot 0 & Slot 1 (excludes Candidates)
EOF
      exit 0
      ;;
    --slot)
      TARGET_SLOT="$2"
      shift 2
      ;;
    --slot=*)
      TARGET_SLOT="${1#*=}"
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
    --min-stale-days)
      MIN_STALE_DAYS="$2"
      shift 2
      ;;
    --min-stale-days=*)
      MIN_STALE_DAYS="${1#*=}"
      shift
      ;;
    --unfavorite-stale-days)
      UNFAVORITE_STALE_DAYS="$2"
      shift 2
      ;;
    --unfavorite-stale-days=*)
      UNFAVORITE_STALE_DAYS="${1#*=}"
      shift
      ;;
    --num-existing)
      NUM_EXISTING_OVERRIDE="$2"
      shift 2
      ;;
    --num-existing=*)
      NUM_EXISTING_OVERRIDE="${1#*=}"
      shift
      ;;
    --account-cooldown)
      ACCOUNT_COOLDOWN="$2"
      ACCOUNT_COOLDOWN_SET=true
      shift 2
      ;;
    --account-cooldown=*)
      ACCOUNT_COOLDOWN="${1#*=}"
      ACCOUNT_COOLDOWN_SET=true
      shift
      ;;
    --account-cooldown-jitter)
      ACCOUNT_COOLDOWN_JITTER="$2"
      ACCOUNT_COOLDOWN_JITTER_SET=true
      shift 2
      ;;
    --account-cooldown-jitter=*)
      ACCOUNT_COOLDOWN_JITTER="${1#*=}"
      ACCOUNT_COOLDOWN_JITTER_SET=true
      shift
      ;;
    --adaptive-cooldown)
      ADAPTIVE_COOLDOWN=true
      shift
      ;;
    --max-accounts-per-cycle)
      MAX_ACCOUNTS_PER_CYCLE="$2"
      MAX_ACCOUNTS_PER_CYCLE_SET=true
      shift 2
      ;;
    --max-accounts-per-cycle=*)
      MAX_ACCOUNTS_PER_CYCLE="${1#*=}"
      MAX_ACCOUNTS_PER_CYCLE_SET=true
      shift
      ;;
    --classify-and-prune)
      CLASSIFY_AND_PRUNE=true
      shift
      ;;
    *)
      shift
      ;;
  esac
done

# --- 2. .env 読み込み & プラットフォーム解決 ---
load_project_env "$PROJECT_DIR"
resolve_platform_env "$PROJECT_DIR"

# --classify-and-prune 指定時は、事前に対象 venv の分類依存パッケージ有無を確認し、
# 未導入ならクロール失敗・取得データ喪失を防ぐため警告のうえ分類のみ無効化する
if [ "$CLASSIFY_AND_PRUNE" = true ]; then
  if ! "$PYTHON_BIN" -c "import numpy, onnxruntime, PIL, huggingface_hub, tokenizers" 2>/dev/null; then
    echo "⚠️ [Classify] Classifier dependencies (numpy/onnxruntime/pillow/huggingface-hub/tokenizers) are missing in $PYTHON_BIN." >&2
    echo "⚠️ [Classify] Disabling --classify-and-prune for this run so crawling can continue. Install with:" >&2
    echo "   \"$PYTHON_BIN\" -m pip install -r \"$PROJECT_DIR/requirements.txt\"" >&2
    CLASSIFY_AND_PRUNE=false
  fi
fi

# TikTok 向けアカウント制限/BAN 予防の安全デフォルト（X / Instagram の挙動には一切影響しない）
if [ "$PLATFORM" = "tiktok" ]; then
  if [ "$ACCOUNT_COOLDOWN_SET" = false ]; then
    ACCOUNT_COOLDOWN=20
  fi
  if [ "$ACCOUNT_COOLDOWN_JITTER_SET" = false ]; then
    ACCOUNT_COOLDOWN_JITTER=15
  fi
  if [ "$MAX_ACCOUNTS_PER_CYCLE_SET" = false ]; then
    MAX_ACCOUNTS_PER_CYCLE=15
  fi
  echo "🛡️ [TikTok Safety] cooldown=${ACCOUNT_COOLDOWN}s (+0..${ACCOUNT_COOLDOWN_JITTER}s jitter), max_accounts_per_cycle=${MAX_ACCOUNTS_PER_CYCLE}"
fi

sleep_account_cooldown() {
  local elapsed_s="${1:-0}"
  if [ "$ADAPTIVE_COOLDOWN" = true ] && [ "$PLATFORM" = "x" ] && [ -f "$PROJECT_DIR/scripts/adaptive_cooldown.py" ]; then
    local cd_json=""
    cd_json=$("$PYTHON_BIN" "$PROJECT_DIR/scripts/adaptive_cooldown.py" compute \
      --elapsed "$elapsed_s" \
      --fallback-cooldown "${ACCOUNT_COOLDOWN:-5}" \
      --fallback-jitter "${ACCOUNT_COOLDOWN_JITTER:-0}" 2>/dev/null || echo "")
    if [ -n "$cd_json" ]; then
      local wait_s reason
      wait_s=$(echo "$cd_json" | jq -r '.wait_sec // empty' 2>/dev/null || echo "")
      reason=$(echo "$cd_json" | jq -r '.reason // empty' 2>/dev/null || echo "")
      if [ -n "$wait_s" ]; then
        echo "⚡ [Adaptive Cooldown] Waiting ${wait_s}s: ${reason}"
        if awk -v w="$wait_s" 'BEGIN { exit !(w > 0) }'; then
          sleep "$wait_s"
        fi
        return 0
      fi
    fi
  fi
  local base="${ACCOUNT_COOLDOWN:-0}"
  local jitter="${ACCOUNT_COOLDOWN_JITTER:-0}"
  local extra=0
  if [ "$jitter" -gt 0 ]; then
    extra=$(( RANDOM % (jitter + 1) ))
  fi
  local total=$(( base + extra ))
  if [ "$total" -gt 0 ]; then
    if [ "$jitter" -gt 0 ]; then
      echo "⏳ [Cooldown] Waiting ${total}s (${base}s + ${extra}s jitter) before next account..."
    fi
    sleep "$total"
  fi
}

TOTAL_PROCESSED_ACCOUNTS=0
HIT_CYCLE_ACCOUNT_CAP=false

# --- 3. 二重起動防止ロック ---
resolve_lock_dir "$PROJECT_DIR"
LOCKFILE="$LOCK_DIR/scheduled_fetch_local${PLATFORM_LOCK_SUFFIX}.lock"
exec 200>"$LOCKFILE"
if ! flock -n 200; then
  echo "⚠️ [$(date '+%Y-%m-%d %H:%M:%S')] Another instance of scheduled fetch ($PLATFORM_LABEL) is already running. Exiting."
  exit 0
fi

for var in GH_TOKEN FETCH_QUEUE_GIST_ID; do
  if [ -z "${!var:-}" ]; then
    echo "❌ Error: Required environment variable '$var' is missing in .env or environment (platform=$PLATFORM)."
    exit 1
  fi
done

# 認証ファイルのチェック（未生成かつ環境変数があれば権限 600 で生成）
if [ ! -s "$PLATFORM_AUTH_PATH" ] && [ -n "${PLATFORM_AUTH_ENV:-}" ]; then
  mkdir -p "$PROJECT_DIR/data"
  (umask 077 && printf "%s" "$PLATFORM_AUTH_ENV" > "$PLATFORM_AUTH_PATH")
  chmod 600 "$PLATFORM_AUTH_PATH"
fi

if [ ! -s "$PLATFORM_AUTH_PATH" ]; then
  echo "❌ Error: $PLATFORM_AUTH_PATH is missing or empty."
  exit 1
fi

# 実行権限の確認
chmod +x "$PROJECT_DIR/append_gist.sh"

CONSECUTIVE_ERRORS=0

# --- 4. スロット設定の取得 ---
SLOT0_ID="$FETCH_QUEUE_GIST_ID"
SLOT0_JSON=$(gh gist view "$SLOT0_ID" -f fetch_queue.json 2>/dev/null || echo "")
if ! echo "$SLOT0_JSON" | jq -e '.users' > /dev/null 2>&1; then
  echo "❌ Error: Failed to read fetch_queue.json from Gist: $SLOT0_ID"
  exit 1
fi

SLOT1_ID=$(echo "$SLOT0_JSON" | jq -r '.sibling_gist_id // empty')
SLOT1_ID="${SLOT1_ID:-${FETCH_QUEUE_SLOT1_GIST_ID:-}}"
if [ -z "$SLOT1_ID" ]; then
  echo "ℹ️ sibling_gist_id not found in slot 0 or env. Running in single-slot mode."
fi

MASTER_GIST_ID=$(echo "$SLOT0_JSON" | jq -r '.master_gist_id // empty')
MASTER_GIST_ID="${MASTER_GIST_ID:-$SLOT0_ID}"
DEFAULT_COUNT=$(echo "$SLOT0_JSON" | jq -r '.default_count // 500')
if [ -z "$DEFAULT_COUNT" ]; then
  DEFAULT_COUNT=500
fi

# 対象スロットの決定
# ※ 要件: ユーザー操作により新規追加または更新の指示があったXアカウント（Slot 1）のみを処理対象とする。
# ※ 既存ユーザーの定期巡回は scripts/run_fetch_favorites_local.sh 側で --slot 0 を明示して実施する。
ACTUAL_SLOTS=()
if [ "$TARGET_SLOT" = "0" ]; then
  ACTUAL_SLOTS=("0")
elif [ "$TARGET_SLOT" = "1" ]; then
  ACTUAL_SLOTS=("1")
elif [ "$TARGET_SLOT" = "auto" ] || [ "$TARGET_SLOT" = "all" ]; then
  if [ -n "$SLOT1_ID" ]; then
    # 2スロット構成: ユーザー操作枠である Slot 1 のみを処理
    ACTUAL_SLOTS=("1")
  else
    # シングルスロット構成: Slot 0 をユーザー操作枠として処理
    ACTUAL_SLOTS=("0")
  fi
else
  ACTUAL_SLOTS=("$TARGET_SLOT")
fi

echo "=========================================="
echo "🚀 [$(date '+%Y-%m-%d %H:%M:%S')] Local Scheduled Fetch Started"
echo "ℹ️ Target Slot(s) : ${ACTUAL_SLOTS[*]} (Option: $TARGET_SLOT)"
echo "📋 Master Gist    : $MASTER_GIST_ID"
echo "📋 Default count  : $DEFAULT_COUNT"
echo "📋 Slot 0 Gist    : $SLOT0_ID"
[ -n "$SLOT1_ID" ] && echo "📋 Slot 1 Gist    : $SLOT1_ID"
echo "=========================================="

# --- 5. キューGist更新・ステータスリセット共通関数 ---
update_queue_gist_jq() {
  local gist_id="$1"
  local require_users="$2"
  shift 2
  local latest_json
  latest_json=$(gh gist view "$gist_id" -f fetch_queue.json 2>/dev/null || echo "")
  local check_expr='.'
  [ "$require_users" = "true" ] && check_expr='.users'
  if ! echo "$latest_json" | jq -e "$check_expr" > /dev/null 2>&1; then
    return 1
  fi
  local updated_json
  updated_json=$(echo "$latest_json" | jq "$@")
  if [ -z "$updated_json" ] || [ "$updated_json" = "null" ]; then
    return 1
  fi
  local latest_compact updated_compact
  latest_compact=$(echo "$latest_json" | jq -c .)
  updated_compact=$(echo "$updated_json" | jq -c .)
  if [ "$latest_compact" = "$updated_compact" ]; then
    return 0
  fi
  local tmp_file
  tmp_file=$(mktemp /tmp/fq_edit_XXXXXX.json)
  printf '%s' "$updated_json" > "$tmp_file"
  gh gist edit "$gist_id" -f fetch_queue.json "$tmp_file"
  rm -f "$tmp_file"
}

mark_or_remove_queue_user() {
  local slot_id="$1"
  local slot_num="$2"
  local user="$3"
  if [ "$slot_num" -eq 1 ]; then
    update_queue_gist_jq "$slot_id" "true" --arg user "$user" \
      '.users = [.users[] | select(((.user | ascii_downcase) != ($user | ascii_downcase)) or ((.action // "") == "refresh_urls"))]' || true
  else
    update_queue_gist_jq "$slot_id" "true" --arg user "$user" \
      '.users = [.users[] | if (.user | ascii_downcase) == ($user | ascii_downcase) and ((.action // "") != "refresh_urls") then . + {"done": true} else . end]' || true
  fi
}

remove_refresh_queue_entry() {
  local slot_id="$1"
  local user="$2"
  update_queue_gist_jq "$slot_id" "true" --arg user "$user" \
    '.users = [.users[] | select(((.user | ascii_downcase) != ($user | ascii_downcase)) or ((.action // "") != "refresh_urls"))]' || true
}

reset_status() {
  local gist_id="$1"
  local json
  json=$(gh gist view "$gist_id" -f fetch_queue.json 2>/dev/null || echo "")
  if ! echo "$json" | jq -e '.' > /dev/null 2>&1; then
    echo "⚠️ Warning: fetch_queue.json read failed for $gist_id, skipping reset."
    return 0
  fi
  local current_status
  current_status=$(echo "$json" | jq -r '.status // "idle"')
  if [ "$current_status" != "idle" ]; then
    echo "🔄 Resetting slot status to idle: $gist_id"
    update_queue_gist_jq "$gist_id" "false" '.status = "idle"' || \
      echo "⚠️ Warning: Failed to reset status for $gist_id, skipping."
  fi
}

reset_all_slots() {
  for s in "${ACTUAL_SLOTS[@]}"; do
    if [ "$s" = "0" ]; then
      reset_status "$SLOT0_ID"
    elif [ "$s" = "1" ] && [ -n "$SLOT1_ID" ]; then
      reset_status "$SLOT1_ID"
    elif [ "$s" = "1" ] && [ -z "$SLOT1_ID" ]; then
      reset_status "$SLOT0_ID"
    fi
  done
}

# 中断シグナル受信時の安全停止ハンドラ
DEFERRED_SLOT1_USERS_FILE=$(mktemp /tmp/deferred_slot1_users_XXXXXX.txt)
SHARED_BROWSER_STATE_FILE=""
SHARED_BROWSER_ACCOUNTS_USED=0
SHARED_BROWSER_RESTART_EVERY="${BROWSER_RESTART_EVERY:-50}"
SLOT_MASTER_CACHE_FILE=""

start_shared_browser() {
  if [ "$PLATFORM" != "x" ] || [ ! -f "$PROJECT_DIR/scripts/shared_browser.py" ]; then
    return 0
  fi
  if [ -n "${CRAWLER_CDP_URL:-}" ]; then
    return 0
  fi
  SHARED_BROWSER_STATE_FILE=$(mktemp /tmp/xpg_shared_browser_XXXXXX.json)
  local _CDP_WS_URL=""
  if _CDP_WS_URL=$("$PYTHON_BIN" "$PROJECT_DIR/scripts/shared_browser.py" start --state-file "$SHARED_BROWSER_STATE_FILE" 2>/dev/null); then
    if [ -n "$_CDP_WS_URL" ]; then
      export CRAWLER_CDP_URL="$_CDP_WS_URL"
      SHARED_BROWSER_ACCOUNTS_USED=0
      echo "♻️ [Shared Browser] Started shared Chromium CDP for slot batch."
      return 0
    fi
  fi
  rm -f "$SHARED_BROWSER_STATE_FILE"
  SHARED_BROWSER_STATE_FILE=""
  unset CRAWLER_CDP_URL || true
  return 1
}

stop_shared_browser() {
  if [ -n "${SHARED_BROWSER_STATE_FILE:-}" ] && [ -f "$SHARED_BROWSER_STATE_FILE" ]; then
    "$PYTHON_BIN" "$PROJECT_DIR/scripts/shared_browser.py" stop --state-file "$SHARED_BROWSER_STATE_FILE" 2>/dev/null || true
    rm -f "$SHARED_BROWSER_STATE_FILE"
  fi
  SHARED_BROWSER_STATE_FILE=""
  unset CRAWLER_CDP_URL || true
  SHARED_BROWSER_ACCOUNTS_USED=0
}

maybe_restart_shared_browser() {
  if [ "$PLATFORM" != "x" ] || [ -z "${SHARED_BROWSER_STATE_FILE:-}" ]; then
    return 0
  fi
  if [ "${SHARED_BROWSER_RESTART_EVERY:-0}" -le 0 ]; then
    return 0
  fi
  if [ "$SHARED_BROWSER_ACCOUNTS_USED" -ge "$SHARED_BROWSER_RESTART_EVERY" ]; then
    echo "🔄 [Shared Browser] Restarting shared Chromium CDP after ${SHARED_BROWSER_ACCOUNTS_USED} accounts to prevent memory buildup..."
    stop_shared_browser
    start_shared_browser || echo "⚠️ [Shared Browser] Restart failed; falling back to standalone Chromium launch."
  fi
}

cleanup_shared_resources() {
  stop_shared_browser
  if [ -n "${SLOT_MASTER_CACHE_FILE:-}" ]; then
    rm -f "$SLOT_MASTER_CACHE_FILE"
    SLOT_MASTER_CACHE_FILE=""
  fi
  rm -f "${DEFERRED_SLOT1_USERS_FILE:-}"
}

trap 'cleanup_shared_resources' EXIT
trap 'echo ""; echo "🛑 [$(date "+%Y-%m-%d %H:%M:%S")] Process interrupted by signal. Resetting status..."; reset_all_slots; cleanup_shared_resources; exit 130' INT TERM

# 起動時に取得済みの SLOT0_JSON を1回目の process_slot で再利用するフラグ
SLOT0_PREFETCHED_USED=false

# --- 6. 1スロット処理関数 ---
process_slot() {
  local slot_id="$1"
  local slot_num="$2"

  echo ""
  echo "=========================================="
  echo "🔍 Checking slot $slot_num ($slot_id)"
  echo "=========================================="

  local slot_json
  if [ "$slot_num" -eq 0 ] && [ "$SLOT0_PREFETCHED_USED" = "false" ]; then
    slot_json="$SLOT0_JSON"
    SLOT0_PREFETCHED_USED=true
  else
    slot_json=$(gh gist view "$slot_id" -f fetch_queue.json 2>/dev/null || echo "")
  fi
  if ! echo "$slot_json" | jq -e '.users' > /dev/null 2>&1; then
    echo "⚠️ Warning: fetch_queue.json read failed for slot $slot_num, skipping."
    return 1
  fi

  # 未処理エントリを取得
  mapfile -t ENTRIES < <(echo "$slot_json" | jq -c '.users[] | select(.done != true)')
  local entry_count=${#ENTRIES[@]}
  echo "📋 Unprocessed entries in slot $slot_num: $entry_count"

  if [ "$entry_count" -eq 0 ]; then
    # 前回異常終了などで status が processing のまま残っていれば idle へ戻す
    local cur_status
    cur_status=$(echo "$slot_json" | jq -r '.status // "idle"')
    if [ "$cur_status" != "idle" ]; then
      echo "🔄 Resetting stale slot status to idle: $slot_id"
      update_queue_gist_jq "$slot_id" "false" '.status = "idle"' || true
    fi
    # 全エントリが処理済みの場合、明示的に --slot 0 で巡回指定された場合、
    # またはシングルスロット構成時のみ、アダプティブ・スキップカウンタを維持したまま done フラグをリセットして次周回に備える
    # （Slot 1 は使い切りキューのため周回リセット不要。2スロット構成の run_scheduled_fetch_local.sh では Slot 0 周回リセットを行わない）
    local total_users
    total_users=$(echo "$slot_json" | jq -r '(.users | length) // 0')
    if [ "$total_users" -gt 0 ] && [ "$slot_num" -eq 0 ] && { [ "$TARGET_SLOT" = "0" ] || [ -z "$SLOT1_ID" ]; }; then
      echo "🔄 [Adaptive Skip] All $total_users entries done in slot $slot_num. Resetting cycle (done=false) while keeping skip counters..."
      update_queue_gist_jq "$slot_id" "true" '.users = [.users[] | .done = false | .from_scratch = false]' || true
      echo "✅ Slot $slot_num cycle reset complete."
    fi
    return 1 # 未処理なし
  fi

  # status を "processing" に更新（既に processing なら update_queue_gist_jq 内で編集スキップ）
  update_queue_gist_jq "$slot_id" "false" '.status = "processing"' || true

  # スロット内で Master Gist 読み取りキャッシュと共有 Chromium CDP を再利用して CPU・通信負荷を削減
  if [ -z "${SLOT_MASTER_CACHE_FILE:-}" ]; then
    SLOT_MASTER_CACHE_FILE=$(mktemp /tmp/xpg_master_cache_XXXXXX.json)
    rm -f "$SLOT_MASTER_CACHE_FILE"
    export CRAWLER_MASTER_CACHE_FILE="$SLOT_MASTER_CACHE_FILE"
  fi
  start_shared_browser || true

  local BATCH_SKIPS_FILE
  BATCH_SKIPS_FILE=$(mktemp /tmp/fq_pending_skips_XXXXXX.json)

  local MASTER_TIMESTAMPS_FILE=""
  local UNAVAILABLE_USERS_FILE=""
  if [ "$slot_num" -eq 0 ]; then
    UNAVAILABLE_USERS_FILE=$(mktemp /tmp/unavailable_users_XXXXXX.txt)
    local DUMP_ARGS=(-g "$MASTER_GIST_ID" --unavailable-output "$UNAVAILABLE_USERS_FILE")
    if [ -n "$MIN_STALE_DAYS" ] || [ -n "$UNFAVORITE_STALE_DAYS" ]; then
      MASTER_TIMESTAMPS_FILE=$(mktemp /tmp/master_timestamps_XXXXXX.json)
      DUMP_ARGS+=(-o "$MASTER_TIMESTAMPS_FILE")
      echo "🕒 [Freshness Filter] Loading Master Gist metadata once (min_stale_days=${MIN_STALE_DAYS:-none}, unfavorite_stale_days=${UNFAVORITE_STALE_DAYS:-none})..."
    fi
    if ! "$PYTHON_BIN" "$PROJECT_DIR/scripts/master_freshness.py" dump "${DUMP_ARGS[@]}" > /dev/null 2>&1; then
      if [ -n "$MASTER_TIMESTAMPS_FILE" ]; then
        echo "⚠️ Warning: Failed to dump Master Gist metadata. Freshness/unfavorite filters disabled for this slot."
        rm -f "$MASTER_TIMESTAMPS_FILE"
        MASTER_TIMESTAMPS_FILE=""
      fi
    fi
  fi

  flush_pending_skips() {
    if [ ! -s "$BATCH_SKIPS_FILE" ]; then
      return 0
    fi

    local pending_count
    pending_count=$(wc -l < "$BATCH_SKIPS_FILE")
    echo "💾 [Batch Update] Flushing $pending_count skipped user updates to Gist..."

    update_queue_gist_jq "$slot_id" "true" --slurpfile updates "$BATCH_SKIPS_FILE" '
      reduce $updates[] as $u (.;
        .users = [.users[] | if (.user | ascii_downcase) == ($u.user | ascii_downcase) then (if $u.skip_count != null then . + {"done": true, "skip_count": $u.skip_count, "skip_remaining": $u.skip_remaining} else . + {"done": true} end) else . end]
      )
    ' || true
    : > "$BATCH_SKIPS_FILE"
  }

  local DEFERRED_COUNT=0
  for i in "${!ENTRIES[@]}"; do
    local entry="${ENTRIES[$i]}"
    local USER COUNT STOP FROM_SCRATCH FETCH_ALL ACTION EXIT_CODE=0
    local SKIP_COUNT="" SKIP_REMAINING=""

    USER=$(echo "$entry" | jq -r '.user // empty')
    ACTION=$(echo "$entry" | jq -r '.action // empty')
    COUNT=$(echo "$entry" | jq -r --arg def "$DEFAULT_COUNT" '(.count // ($def | tonumber) | tostring)')
    if [ -z "$COUNT" ]; then
      COUNT="$DEFAULT_COUNT"
    fi
    if [ "$slot_num" -eq 0 ] && [ -n "$NUM_EXISTING_OVERRIDE" ]; then
      COUNT="$NUM_EXISTING_OVERRIDE"
    fi
    STOP=$(echo "$entry" | jq -r '(if .stop_on_existing == null then true else .stop_on_existing end | tostring)')
    FROM_SCRATCH=$(echo "$entry" | jq -r '(if .from_scratch == null then false else .from_scratch end | tostring)')
    FETCH_ALL=$(echo "$entry" | jq -r '(if .fetch_all == true or .count == 0 then "true" else "false" end)')
    SKIP_COUNT=$(echo "$entry" | jq -r '.skip_count // empty')
    SKIP_REMAINING=$(echo "$entry" | jq -r '.skip_remaining // empty')

    if [ -z "$USER" ]; then
      echo "⚠️ Warning: Entry has no user, skipping: $entry"
      continue
    fi
    if ! [[ "$USER" =~ ^[A-Za-z0-9_.-]+$ ]] || [[ "$USER" == -* ]]; then
      echo "⚠️ Warning: Skipping entry with invalid username format: $USER"
      continue
    fi

    # 同一実行セッション内で既に保留スキップ済み（full_fetched かつ --classify-and-prune なし）の Slot 1 ユーザーは再実行しない
    if [ "$slot_num" -eq 1 ] && [ -n "${DEFERRED_SLOT1_USERS_FILE:-}" ] && [ -s "$DEFERRED_SLOT1_USERS_FILE" ] && grep -Fxqi -- "$USER" "$DEFERRED_SLOT1_USERS_FILE"; then
      DEFERRED_COUNT=$((DEFERRED_COUNT + 1))
      continue
    fi

    # --- 取得不可 (is_unavailable) アカウントの定期巡回スキップ ---
    if [ "$slot_num" -eq 0 ] && [ "$ACTION" != "refresh_urls" ] && [ "$FROM_SCRATCH" != "true" ] && [ "$FETCH_ALL" != "true" ] && [ -n "$UNAVAILABLE_USERS_FILE" ] && [ -s "$UNAVAILABLE_USERS_FILE" ]; then
      if grep -Fxqi -- "$USER" "$UNAVAILABLE_USERS_FILE"; then
        echo ""
        echo "🚫 [Unavailable] Slot $slot_num [$((i+1))/$entry_count]: Skipping @$USER (marked is_unavailable in Master Gist)"
        jq -nc --arg user "$USER" '{"user":$user,"skip_count":null,"skip_remaining":null}' >> "$BATCH_SKIPS_FILE"
        if [ "$(wc -l < "$BATCH_SKIPS_FILE")" -ge 25 ]; then
          flush_pending_skips
        fi
        continue
      fi
    fi

    # --- 最終メディア更新日時フィルタ（Master Gist 参照・子Gistアクセスなし） ---
    if [ "$slot_num" -eq 0 ] && [ "$ACTION" != "refresh_urls" ] && [ "$FROM_SCRATCH" != "true" ] && [ "$FETCH_ALL" != "true" ] && [ -n "$MIN_STALE_DAYS" ] && [ -n "$MASTER_TIMESTAMPS_FILE" ]; then
      local FRESHNESS_OUTPUT
      if ! FRESHNESS_OUTPUT=$("$PYTHON_BIN" "$PROJECT_DIR/scripts/master_freshness.py" check --timestamps-file "$MASTER_TIMESTAMPS_FILE" -u "$USER" --min-stale-days "$MIN_STALE_DAYS" 2>/dev/null); then
        local elapsed_days
        elapsed_days=$(echo "$FRESHNESS_OUTPUT" | jq -r '.elapsed_days // "?"' 2>/dev/null || echo "?")
        echo ""
        echo "⏭️ [Freshness Filter] Slot $slot_num [$((i+1))/$entry_count]: Skipping @$USER (last media update ${elapsed_days}d ago < ${MIN_STALE_DAYS}d)"
        jq -nc --arg user "$USER" '{"user":$user,"skip_count":null,"skip_remaining":null}' >> "$BATCH_SKIPS_FILE"
        if [ "$(wc -l < "$BATCH_SKIPS_FILE")" -ge 25 ]; then
          flush_pending_skips
        fi
        continue
      fi
    fi

    # --- アダプティブ・スキップ（バックオフ）判定 ---
    # ※ Slot 0（定期巡回枠）かつ from_scratch / refresh_urls でない場合のみ適用。
    # ※ Slot 1（ユーザーリクエスト枠）は明示的なオンデマンド実行のためスキップせず即時実行
    if [ "$slot_num" -eq 0 ] && [ "$ACTION" != "refresh_urls" ] && [ "$FROM_SCRATCH" != "true" ] && [ "$FETCH_ALL" != "true" ]; then
      local SHOULD_SKIP_ARGS=(--state-file "$PLATFORM_ADAPTIVE_STATE" should-skip -u "$USER")
      [ -n "$SKIP_COUNT" ] && SHOULD_SKIP_ARGS+=(--queue-count "$SKIP_COUNT")
      [ -n "$SKIP_REMAINING" ] && SHOULD_SKIP_ARGS+=(--queue-remaining "$SKIP_REMAINING")

      local SKIP_CHECK_OUTPUT
      if SKIP_CHECK_OUTPUT=$("$PYTHON_BIN" "$PROJECT_DIR/scripts/adaptive_skip.py" "${SHOULD_SKIP_ARGS[@]}"); then
        # exit code 0: スキップ対象（スキップ残り回数を1消費）
        local rem cnt
        rem=$(echo "$SKIP_CHECK_OUTPUT" | jq -r '.skip_remaining // 0')
        cnt=$(echo "$SKIP_CHECK_OUTPUT" | jq -r '.skip_count // 0')
        echo ""
        echo "⏩ [Adaptive Skip] Slot $slot_num [$((i+1))/$entry_count]: Skipping @$USER ($rem cycles remaining, backoff level $cnt)"

        # バッチ更新用に一時ファイルへ蓄積（Gist通信をスキップして高速化）
        jq -nc --arg user "$USER" --argjson sc "$cnt" --argjson sr "$rem" '{"user":$user,"skip_count":$sc,"skip_remaining":$sr}' >> "$BATCH_SKIPS_FILE"

        # 25件蓄積されたら定期フラッシュ
        if [ "$(wc -l < "$BATCH_SKIPS_FILE")" -ge 25 ]; then
          flush_pending_skips
        fi

        continue
      fi
    fi

    # クロール対象の場合、保留中のスキップがあればフラッシュ
    flush_pending_skips

    # --- 防御策: クロール実行直前のキュー存在確認 ---
    # クローラー周回中にアプリからユーザーが削除された場合、即座にスキップしてゾンビ復活を防ぐ
    local fresh_queue_json
    fresh_queue_json=$(gh gist view "$slot_id" -f fetch_queue.json 2>/dev/null || echo "")
    if echo "$fresh_queue_json" | jq -e '.users' > /dev/null 2>&1; then
      local user_in_queue
      user_in_queue=$(echo "$fresh_queue_json" | jq -r --arg user "$USER" '[.users[] | select((.user | ascii_downcase) == ($user | ascii_downcase))] | length')
      if [ "$user_in_queue" -eq 0 ]; then
        echo ""
        echo "⚠️ [User Deleted] @$USER was removed from queue during crawl loop. Skipping."
        continue
      fi
    fi

    # --- 1サイクルあたりのアカウント巡回上限チェック（TikTok 等の BAN 予防） ---
    if [ "$MAX_ACCOUNTS_PER_CYCLE" -gt 0 ] && [ "$TOTAL_PROCESSED_ACCOUNTS" -ge "$MAX_ACCOUNTS_PER_CYCLE" ]; then
      echo "🛑 [Safety Cap] Reached max accounts per cycle ($MAX_ACCOUNTS_PER_CYCLE) for $PLATFORM_LABEL. Stopping slot scan cleanly."
      HIT_CYCLE_ACCOUNT_CAP=true
      break
    fi

    # --- クロール / URLリフレッシュ実行 ---
    TOTAL_PROCESSED_ACCOUNTS=$((TOTAL_PROCESSED_ACCOUNTS + 1))
    local ACCOUNT_START_MS
    ACCOUNT_START_MS=$(date +%s%3N)
    if [ "$ACTION" = "refresh_urls" ]; then
      echo ""
      echo "🔄 Slot $slot_num [$((i+1))/$entry_count]: @$USER (platform=$PLATFORM, action=refresh_urls)"
      if [ "$PLATFORM" = "instagram" ] || [ "$PLATFORM" = "tiktok" ]; then
        "$PYTHON_BIN" "$PROJECT_DIR/scripts/refresh_media_urls.py" --platform "$PLATFORM" -g "$MASTER_GIST_ID" -u "$USER" || EXIT_CODE=$?
      else
        echo "ℹ️ Skipping refresh_urls for @$USER on platform=$PLATFORM (signed URL refresh not required)."
      fi
    else
      maybe_restart_shared_browser
      echo ""
      echo "▶️ Slot $slot_num [$((i+1))/$entry_count]: @$USER (platform=$PLATFORM, count=$COUNT, stop_on_existing=$STOP, from_scratch=$FROM_SCRATCH, fetch_all=$FETCH_ALL)"
      rm -f "$PLATFORM_RESULT_FILE"

      local PLATFORM_FLAGS=()
      if [ "$PLATFORM" = "instagram" ] || [ "$PLATFORM" = "tiktok" ]; then
        PLATFORM_FLAGS=(--platform "$PLATFORM")
      fi
      # --classify-and-prune は Slot 0（Favorites 巡回）・Slot 1（手動取得キュー）の両方で有効化（Candidate は append_to_gist.py 側で除外）
      if [ "$CLASSIFY_AND_PRUNE" = true ]; then
        PLATFORM_FLAGS+=(--classify-and-prune)
      fi

      if [ "$FETCH_ALL" = "true" ]; then
        ./append_gist.sh "${PLATFORM_FLAGS[@]}" -g "$MASTER_GIST_ID" -u "$USER" --fetch-all || EXIT_CODE=$?
      elif [ "$FROM_SCRATCH" = "true" ]; then
        ./append_gist.sh "${PLATFORM_FLAGS[@]}" -g "$MASTER_GIST_ID" -u "$USER" -n "$COUNT" --from-scratch || EXIT_CODE=$?
      elif [ "$STOP" = "true" ]; then
        ./append_gist.sh "${PLATFORM_FLAGS[@]}" -g "$MASTER_GIST_ID" -u "$USER" -n "$COUNT" -s || EXIT_CODE=$?
      else
        ./append_gist.sh "${PLATFORM_FLAGS[@]}" -g "$MASTER_GIST_ID" -u "$USER" -n "$COUNT" || EXIT_CODE=$?
      fi

      if [ -n "${SHARED_BROWSER_STATE_FILE:-}" ]; then
        SHARED_BROWSER_ACCOUNTS_USED=$((SHARED_BROWSER_ACCOUNTS_USED + 1))
      fi
    fi

    local ACCOUNT_END_MS ACCOUNT_ELAPSED_S
    ACCOUNT_END_MS=$(date +%s%3N)
    ACCOUNT_ELAPSED_S=$(awk -v s="$ACCOUNT_START_MS" -v e="$ACCOUNT_END_MS" 'BEGIN { d = (e - s) / 1000.0; if (d < 0) d = 0; printf "%.1f", d }')
    echo "⏱️ Slot $slot_num [$((i+1))/$entry_count] @$USER finished in ${ACCOUNT_ELAPSED_S}s (exit=$EXIT_CODE)"

    # レートリミット (42) 検知
    if [ $EXIT_CODE -eq 42 ]; then
      echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Rate limit detected (exit code 42). Pausing execution."
      flush_pending_skips
      rm -f "$BATCH_SKIPS_FILE" "$MASTER_TIMESTAMPS_FILE" "$UNAVAILABLE_USERS_FILE"
      reset_all_slots
      exit 42
    fi

    # セッション切れ (41) 検知
    if [ $EXIT_CODE -eq 41 ]; then
      echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] Session expired or login required (exit code 41). Pausing execution."
      flush_pending_skips
      rm -f "$BATCH_SKIPS_FILE" "$MASTER_TIMESTAMPS_FILE" "$UNAVAILABLE_USERS_FILE"
      reset_all_slots
      exit 41
    fi

    # GitHub API 認証エラー (HTTP 401 / exit 45) 検知
    if [ $EXIT_CODE -eq 45 ]; then
      echo "🚨 [$(date '+%Y-%m-%d %H:%M:%S')] GitHub API authentication failed (HTTP 401 / exit 45). Check GH_TOKEN/GITHUB_TOKEN in .env or shell environment. Stopping execution immediately." >&2
      rm -f "$BATCH_SKIPS_FILE" "$MASTER_TIMESTAMPS_FILE" "$UNAVAILABLE_USERS_FILE"
      exit 45
    fi

    # エラー時のハンドリング
    if [ $EXIT_CODE -ne 0 ]; then
      if [ $EXIT_CODE -eq 44 ]; then
        echo "🚫 Inaccessible or dead user @$USER (code 44). Marking is_unavailable in Master Gist and updating queue."
        "$PYTHON_BIN" "$PROJECT_DIR/scripts/append_to_gist.py" --platform "$PLATFORM" -g "$MASTER_GIST_ID" -u "$USER" --mark-unavailable || true
        if [ "$ACTION" = "refresh_urls" ]; then
          remove_refresh_queue_entry "$slot_id" "$USER"
        else
          mark_or_remove_queue_user "$slot_id" "$slot_num" "$USER"
        fi
        CONSECUTIVE_ERRORS=0
        echo "⏩ Marked @$USER as unavailable and proceeding to next entry."

      elif [ $EXIT_CODE -eq 43 ]; then
        echo "⚠️ Server-side or timeline DOM error (code 43) for target: @$USER"
        if [ "$ACTION" = "refresh_urls" ]; then
          remove_refresh_queue_entry "$slot_id" "$USER"
        else
          mark_or_remove_queue_user "$slot_id" "$slot_num" "$USER"
        fi
        CONSECUTIVE_ERRORS=0
        echo "⏩ Safely handled target in current queue and proceeding to next entry."

      else
        CONSECUTIVE_ERRORS=$((CONSECUTIVE_ERRORS + 1))
        echo "⚠️ Crawl failed for this entry (code $EXIT_CODE). Consecutive errors: $CONSECUTIVE_ERRORS/3"

        if [ $CONSECUTIVE_ERRORS -ge 3 ]; then
          echo "🚨 3 consecutive crawl errors encountered. Aborting to protect accounts and prevent stack."
          flush_pending_skips
          rm -f "$BATCH_SKIPS_FILE" "$MASTER_TIMESTAMPS_FILE" "$UNAVAILABLE_USERS_FILE"
          reset_all_slots
          exit 1
        fi
      fi
      sleep 2
      continue
    fi

    # 成功時はエラーカウントをリセット
    CONSECUTIVE_ERRORS=0

    # URL リフレッシュジョブはワンショット消費（Adaptive Skip・自動Favorites解除の対象外）
    if [ "$ACTION" = "refresh_urls" ]; then
      echo "🗑️ [Slot $slot_num] Consumed refresh_urls job for @$USER."
      remove_refresh_queue_entry "$slot_id" "$USER"
      sleep_account_cooldown
      continue
    fi

    # 保存されたツイート数の取得
    local SAVED_COUNT=0
    local FETCH_STATUS=""
    local RESULT_FILE="$PLATFORM_RESULT_FILE"
    if [ -f "$RESULT_FILE" ]; then
      SAVED_COUNT=$(jq -r '.tweets_saved // 0' "$RESULT_FILE" 2>/dev/null || echo 0)
      FETCH_STATUS=$(jq -r '.status // empty' "$RESULT_FILE" 2>/dev/null || echo "")
    fi

    # 削除検知により追記キャンセルされた場合はキュー更新を行わず次へ進む
    if [ "$FETCH_STATUS" = "cancelled_user_deleted" ]; then
      echo "⚠️ [User Deleted] Crawl append was aborted because @$USER was deleted. Skipping queue update."
      continue
    fi

    # すでに full_fetched 済みで --classify-and-prune なしのためスキップされた場合:
    # Slot 1 はキューに残して後続の --classify-and-prune 付き実行へ引き継ぎ、同一実行内では再ループしない
    if [ "$FETCH_STATUS" = "skipped_already_full_fetched" ]; then
      if [ "$TOTAL_PROCESSED_ACCOUNTS" -gt 0 ]; then
        TOTAL_PROCESSED_ACCOUNTS=$((TOTAL_PROCESSED_ACCOUNTS - 1))
      fi
      if [ "$slot_num" -eq 1 ]; then
        echo "⏭️ [Deferred] Slot 1: Keeping @$USER in queue (already full_fetched; run with --classify-and-prune to classify & prune)."
        if [ -n "${DEFERRED_SLOT1_USERS_FILE:-}" ]; then
          printf '%s\n' "$USER" >> "$DEFERRED_SLOT1_USERS_FILE"
        fi
        DEFERRED_COUNT=$((DEFERRED_COUNT + 1))
      else
        echo "⏭️ [Skipped] Slot $slot_num: Marking @$USER done for this cycle (already full_fetched without --classify-and-prune)."
        jq -nc --arg user "$USER" '{"user":$user,"skip_count":null,"skip_remaining":null}' >> "$BATCH_SKIPS_FILE"
        if [ "$(wc -l < "$BATCH_SKIPS_FILE")" -ge 25 ]; then
          flush_pending_skips
        fi
      fi
      continue
    fi

    # --- 長期無更新アカウントの Favorites 自動解除（0件確認後のみ実行） ---
    if [ "$slot_num" -eq 0 ] && [ "$SAVED_COUNT" -eq 0 ] && [ "$FROM_SCRATCH" != "true" ] && [ -n "$UNFAVORITE_STALE_DAYS" ] && [ -n "$MASTER_TIMESTAMPS_FILE" ]; then
      local UNFAV_CHECK_OUTPUT
      if UNFAV_CHECK_OUTPUT=$("$PYTHON_BIN" "$PROJECT_DIR/scripts/master_freshness.py" check --timestamps-file "$MASTER_TIMESTAMPS_FILE" -u "$USER" --min-stale-days "$UNFAVORITE_STALE_DAYS" --require-timestamp 2>/dev/null); then
        local unfaved_days
        unfaved_days=$(echo "$UNFAV_CHECK_OUTPUT" | jq -r '.elapsed_days // "?"' 2>/dev/null || echo "?")
        echo "💔 [Auto-Unfavorite] @$USER has 0 new tweets and last media update was ${unfaved_days}d ago (>= ${UNFAVORITE_STALE_DAYS}d). Removing from Favorites..."
        if "$PYTHON_BIN" "$PROJECT_DIR/scripts/sync_favorites.py" --remove-user "$USER"; then
          update_queue_gist_jq "$slot_id" "true" --arg user "$USER" \
            '.users = [.users[] | select((.user | ascii_downcase) != ($user | ascii_downcase))]' || true
          sleep_account_cooldown
          continue
        else
          echo "⚠️ [Auto-Unfavorite] Failed to update favorites.json for @$USER. Falling back to normal Adaptive Skip." >&2
        fi
      fi
    fi

    # アダプティブ・スキップ結果の記録・更新
    local RECORD_ARGS=(--state-file "$PLATFORM_ADAPTIVE_STATE" record -u "$USER" -s "$SAVED_COUNT")
    [ -n "$SKIP_COUNT" ] && RECORD_ARGS+=(--queue-count "$SKIP_COUNT")

    local RECORD_OUTPUT
    RECORD_OUTPUT=$("$PYTHON_BIN" "$PROJECT_DIR/scripts/adaptive_skip.py" "${RECORD_ARGS[@]}" || echo "")
    local NEW_SKIP_COUNT=0 NEW_SKIP_REMAINING=0
    if [ -n "$RECORD_OUTPUT" ]; then
      NEW_SKIP_COUNT=$(echo "$RECORD_OUTPUT" | jq -r '.skip_count // 0')
      NEW_SKIP_REMAINING=$(echo "$RECORD_OUTPUT" | jq -r '.skip_remaining // 0')
    else
      echo "⚠️ [Adaptive Skip] Failed to record crawl result for @$USER." >&2
    fi

    if [ "$SAVED_COUNT" -eq 0 ]; then
      echo "💤 [Adaptive Skip] 0 tweets saved for @$USER. Increased backoff: level $NEW_SKIP_COUNT (will skip next $NEW_SKIP_REMAINING cycles)."
    else
      echo "✨ [Adaptive Skip] $SAVED_COUNT new tweets saved for @$USER! Backoff reset to 0."
    fi

    # キューを更新:
    # Slot 1（ユーザーリクエスト枠）は処理完了したためキューから完全に削除（消化）
    # Slot 0（定期巡回枠）は done: true と skip_count, skip_remaining を反映
    if [ "$slot_num" -eq 1 ]; then
      echo "🗑️ [Slot 1] Consumed and removed @$USER from manual fetch queue."
      update_queue_gist_jq "$slot_id" "true" --arg user "$USER" \
        '.users = [.users[] | select(((.user | ascii_downcase) != ($user | ascii_downcase)) or ((.action // "") == "refresh_urls"))]' || true
    else
      update_queue_gist_jq "$slot_id" "true" --arg user "$USER" --argjson sc "$NEW_SKIP_COUNT" --argjson sr "$NEW_SKIP_REMAINING" --argjson scnt "$SAVED_COUNT" \
        '.users = [.users[] | if (.user | ascii_downcase) == ($user | ascii_downcase) and ((.action // "") != "refresh_urls") then . + {"done": true, "skip_count": $sc, "skip_remaining": $sr, "last_saved_count": $scnt, "from_scratch": false} else . end]' || true
    fi

    # レート制限緩和のための待機（適応型 / ジッター対応）
    sleep_account_cooldown "$ACCOUNT_ELAPSED_S"
  done

  # スロット走査終了時に未フラッシュの保留スキップを一括反映
  flush_pending_skips
  rm -f "$BATCH_SKIPS_FILE" "$MASTER_TIMESTAMPS_FILE" "$UNAVAILABLE_USERS_FILE"

  # スロット終了時に status を idle に戻す
  update_queue_gist_jq "$slot_id" "false" '.status = "idle"' || true

  # Slot 1 で全エントリが保留スキップ（--classify-and-prune 待ち）だった場合は未処理扱いにして不要な再ループを防ぐ
  if [ "$slot_num" -eq 1 ] && [ "$DEFERRED_COUNT" -ge "$entry_count" ]; then
    return 1
  fi

  return 0
}

# --- 7. メインループ（未処理がなくなるまで最大10回実行） ---
LOOP_COUNT=0
MAX_LOOPS=10

while [ $LOOP_COUNT -lt $MAX_LOOPS ]; do
  LOOP_COUNT=$((LOOP_COUNT + 1))
  echo ""
  echo "🔁 [Loop iteration $LOOP_COUNT/$MAX_LOOPS]"
  PROCESSED=false

  for slot in "${ACTUAL_SLOTS[@]}"; do
    if [ "$slot" = "0" ]; then
      process_slot "$SLOT0_ID" 0 && PROCESSED=true
    elif [ "$slot" = "1" ]; then
      if [ -n "$SLOT1_ID" ]; then
        process_slot "$SLOT1_ID" 1 && PROCESSED=true
      elif [ "$TARGET_SLOT" = "1" ]; then
        # シングルスロット構成時かつ明示的slot 1指定時はslot 0でフォールバック
        process_slot "$SLOT0_ID" 0 && PROCESSED=true
      fi
    fi
  done

  if [ "$HIT_CYCLE_ACCOUNT_CAP" = true ]; then
    echo "🛑 [Safety Cap] Reached max accounts per cycle ($MAX_ACCOUNTS_PER_CYCLE). Exiting scheduled fetch cleanly."
    break
  fi

  if [ "$PROCESSED" = false ]; then
    echo "✅ No unprocessed entries in target slot(s). All done."
    break
  fi

  echo "🔄 Entries processed in this round. Re-checking slots..."
done

if [ $LOOP_COUNT -ge $MAX_LOOPS ]; then
  echo "⚠️ Warning: Reached max loop count ($MAX_LOOPS). Exiting."
fi

echo ""
echo "=========================================="
echo "🎉 [$(date '+%Y-%m-%d %H:%M:%S')] Local Scheduled Fetch Completed"
echo "=========================================="
