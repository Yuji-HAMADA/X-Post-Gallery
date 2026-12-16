#!/bin/bash
# ==============================================================================
# platform_env.sh
# X / Instagram / TikTok 共通化用：.env 読み込み・venv Python 解決・PLATFORM 環境変数解決ヘルパー
# ==============================================================================

# プロジェクト直下の仮想環境 Python 実行ファイルパスを返す（見つからない場合は空文字列・非致命）
find_venv_python() {
  local project_dir="$1"
  if [ -x "$project_dir/.venv/bin/python" ]; then
    printf '%s\n' "$project_dir/.venv/bin/python"
  elif [ -x "$project_dir/.venv/Scripts/python.exe" ]; then
    printf '%s\n' "$project_dir/.venv/Scripts/python.exe"
  elif [ -x "$project_dir/venv/bin/python" ]; then
    printf '%s\n' "$project_dir/venv/bin/python"
  elif [ -x "$project_dir/venv/Scripts/python.exe" ]; then
    printf '%s\n' "$project_dir/venv/Scripts/python.exe"
  fi
}

# プロジェクト直下の仮想環境 (./.venv 優先、旧 ./venv フォールバック; Linux/macOS の bin/python と Windows の Scripts/python.exe に対応) を有効化して PYTHON_BIN を設定
resolve_venv_python() {
  local project_dir="$1"
  local py_bin=""
  local activate_script=""
  py_bin="$(find_venv_python "$project_dir")"
  if [ -n "$py_bin" ]; then
    activate_script="$(dirname "$py_bin")/activate"
    if [ -f "$activate_script" ]; then
      # shellcheck disable=SC1090
      source "$activate_script"
    fi
    export PYTHONUTF8="${PYTHONUTF8:-1}"
    export PYTHONIOENCODING="${PYTHONIOENCODING:-utf-8}"
    export PYTHON_BIN="$py_bin"
  else
    echo "❌ Error: Virtual environment $project_dir/.venv (or $project_dir/venv) not found." >&2
    exit 1
  fi
}

# ユーザー専有のロックファイル配置ディレクトリを権限 700 で作成し LOCK_DIR を設定
resolve_lock_dir() {
  local project_dir="$1"
  local lock_dir="$project_dir/data/.locks"
  mkdir -p "$lock_dir"
  chmod 700 "$lock_dir" 2>/dev/null || true
  export LOCK_DIR="$lock_dir"
}

# .env の読み込み（既存の環境変数は上書きしない）
load_project_env() {
  local project_dir="$1"
  if [ -f "$project_dir/.env" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=$(echo "$line" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
      [[ "$line" =~ ^# ]] && continue
      [[ "$line" != *"="* ]] && continue
      local key="${line%%=*}"
      local val="${line#*=}"
      key=$(echo "$key" | tr -d '[:space:]')
      val=$(echo "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
      if [ -n "$key" ] && [ -z "${!key+x}" ]; then
        export "$key=$val"
      fi
    done < "$project_dir/.env"
  fi
}

# PLATFORM 環境変数を正規化し、Instagram 指定時は専用 Gist ID・パスへ切り替える
resolve_platform_env() {
  local project_dir="$1"
  PLATFORM="${PLATFORM:-x}"
  PLATFORM=$(echo "$PLATFORM" | tr '[:upper:]' '[:lower:]')
  export PLATFORM

  export GH_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

  if [ "$PLATFORM" = "instagram" ]; then
    export MASTER_GIST_ID="${IG_MASTER_GIST_ID:-}"
    export FETCH_QUEUE_GIST_ID="${IG_FETCH_QUEUE_GIST_ID:-}"
    export FETCH_QUEUE_SLOT1_GIST_ID="${IG_FETCH_QUEUE_SLOT1_GIST_ID:-}"
    export FAVORITE_GIST_ID="${IG_FAVORITE_GIST_ID:-}"
    export PLATFORM_AUTH_PATH="$project_dir/data/instagram_auth.json"
    export PLATFORM_AUTH_ENV="${IG_AUTH_JSON:-}"
    export PLATFORM_RESULT_FILE="$project_dir/data/.last_fetch_result_instagram.json"
    export PLATFORM_ADAPTIVE_STATE="$project_dir/data/instagram_adaptive_skip_state.json"
    export PLATFORM_LOCK_SUFFIX="_instagram"
    export PLATFORM_LABEL="Instagram"
  elif [ "$PLATFORM" = "tiktok" ]; then
    export MASTER_GIST_ID="${TIKTOK_MASTER_GIST_ID:-}"
    export FETCH_QUEUE_GIST_ID="${TIKTOK_FETCH_QUEUE_GIST_ID:-}"
    export FETCH_QUEUE_SLOT1_GIST_ID="${TIKTOK_FETCH_QUEUE_SLOT1_GIST_ID:-}"
    export FAVORITE_GIST_ID="${TIKTOK_FAVORITE_GIST_ID:-}"
    export PLATFORM_AUTH_PATH="$project_dir/data/tiktok_auth.json"
    export PLATFORM_AUTH_ENV="${TIKTOK_AUTH_JSON:-}"
    export PLATFORM_RESULT_FILE="$project_dir/data/.last_fetch_result_tiktok.json"
    export PLATFORM_ADAPTIVE_STATE="$project_dir/data/tiktok_adaptive_skip_state.json"
    export PLATFORM_LOCK_SUFFIX="_tiktok"
    export PLATFORM_LABEL="TikTok"
  else
    export PLATFORM="x"
    export PLATFORM_AUTH_PATH="$project_dir/data/auth.json"
    export PLATFORM_AUTH_ENV="${AUTH_JSON:-}"
    export PLATFORM_RESULT_FILE="$project_dir/data/.last_fetch_result.json"
    export PLATFORM_ADAPTIVE_STATE="$project_dir/data/adaptive_skip_state.json"
    export PLATFORM_LOCK_SUFFIX=""
    export PLATFORM_LABEL="X"
  fi
}

# スライディングウィンドウ (WINDOW_SECONDS) 内の子 Gist 編集履歴ファイル (GIST_EDIT_LOG_FILE) を集計し、
# WINDOW_USED / REMAINING_BUDGET / BUDGET_WAKE_TS を設定する
compute_sliding_gist_budget() {
  local log_file="$1"
  local max_edits="$2"
  local window_sec="$3"
  local min_batch_budget="${4:-10}"
  local now_ts cutoff tmp_file k wake_base
  now_ts=$(date +%s)
  cutoff=$(( now_ts - window_sec ))

  if [ -n "$log_file" ] && [ -f "$log_file" ]; then
    tmp_file="${log_file}.tmp.$$"
    awk -v c="$cutoff" '/^[0-9]+$/ && $1 > c { print $1 }' "$log_file" | sort -n > "$tmp_file" || true
    mv -f "$tmp_file" "$log_file"
    WINDOW_USED=$(wc -l < "$log_file" | tr -d ' ')
  else
    WINDOW_USED=0
  fi

  if [ "$max_edits" -le 0 ]; then
    REMAINING_BUDGET=0
    BUDGET_WAKE_TS=0
    return 0
  fi

  REMAINING_BUDGET=$(( max_edits - WINDOW_USED ))
  if [ "$REMAINING_BUDGET" -lt 0 ]; then
    REMAINING_BUDGET=0
  fi

  if [ "$REMAINING_BUDGET" -gt 0 ] || [ "$WINDOW_USED" -eq 0 ]; then
    BUDGET_WAKE_TS=0
    return 0
  fi

  # 最低でも min(min_batch_budget, max_edits, WINDOW_USED) 件の枠が空く時刻まで待つ
  k="$min_batch_budget"
  [ "$k" -lt 1 ] && k=1
  [ "$k" -gt "$max_edits" ] && k="$max_edits"
  [ "$k" -gt "$WINDOW_USED" ] && k="$WINDOW_USED"

  wake_base=$(sed -n "${k}p" "$log_file" 2>/dev/null || echo "$now_ts")
  [ -z "$wake_base" ] && wake_base="$now_ts"
  BUDGET_WAKE_TS=$(( wake_base + window_sec + 5 ))
}

# 指定された起床時刻 (wake_ts) まで待機する。60秒以上の余裕があり preclassify_fn が指定されていれば
# 待機前に先行 GPU 推論（読み取り専用・キャッシュ温め）を実行し、残り時間のみ sleep する
sleep_with_optional_preclassify() {
  local wake_ts="$1"
  local reason="$2"
  local preclassify_fn="${3:-}"
  local now_ts sleep_sec
  now_ts=$(date +%s)
  sleep_sec=$(( wake_ts - now_ts ))
  if [ "$sleep_sec" -le 0 ]; then
    return 0
  fi

  if [ -n "$preclassify_fn" ] && [ "$sleep_sec" -ge 60 ]; then
    "$preclassify_fn" "$sleep_sec" || true
    now_ts=$(date +%s)
    sleep_sec=$(( wake_ts - now_ts ))
  fi

  if [ "$sleep_sec" -gt 0 ]; then
    local wake_str
    wake_str=$(date -d "@$wake_ts" '+%H:%M:%S' 2>/dev/null || echo "window reset")
    echo "⏳ ${reason} Sleeping ${sleep_sec}s (~$(( (sleep_sec + 59) / 60 ))m, until ${wake_str})..."
    sleep "$sleep_sec"
  fi
}

# 二次レート制限時の段階バックオフ秒数を算出する（Retry-After 優先、未指定時は 3m -> 6m -> 12m）
compute_rate_limit_backoff_sec() {
  local streak="${1:-1}"
  local retry_after="${2:-0}"
  local wait_sec=180
  if [ "$retry_after" -gt 0 ]; then
    wait_sec=$(( retry_after + 5 ))
    [ "$wait_sec" -lt 60 ] && wait_sec=60
    [ "$wait_sec" -gt 1800 ] && wait_sec=1800
  elif [ "$streak" -le 1 ]; then
    wait_sec=180
  elif [ "$streak" -eq 2 ]; then
    wait_sec=360
  else
    wait_sec=720
  fi
  printf '%s\n' "$wait_sec"
}

# レート制限検知時に apply_delay を適応的に引き上げる（上限 max_delay）
bump_apply_delay() {
  local current="$1"
  local step="${2:-2.0}"
  local max_delay="${3:-15.0}"
  awk -v c="$current" -v s="$step" -v m="$max_delay" 'BEGIN { v = c + s; if (v > m) v = m; printf "%.1f\n", v }'
}

# 正常バッチ完了時に apply_delay を基準値 (base_delay) へ向けて緩やかに戻す
relax_apply_delay() {
  local current="$1"
  local base="$2"
  local step="${3:-0.5}"
  awk -v c="$current" -v b="$base" -v s="$step" 'BEGIN { v = c - s; if (v < b) v = b; printf "%.1f\n", v }'
}

# GitHub Gist 編集のスライディング枠 (GIST_EDIT_LOG_FILE / WINDOW_SECONDS / MAX_CHILD_GISTS) を確認・待機し REMAINING_BUDGET を設定
wait_github_gist_budget() {
  local preclassify_fn="${1:-}"
  compute_sliding_gist_budget "${GIST_EDIT_LOG_FILE:-}" "$MAX_CHILD_GISTS" "$WINDOW_SECONDS" "${MIN_BATCH_BUDGET:-10}"
  if [ "$MAX_CHILD_GISTS" -gt 0 ] && [ "$REMAINING_BUDGET" -le 0 ] && [ "$BUDGET_WAKE_TS" -gt 0 ]; then
    sleep_with_optional_preclassify \
      "$BUDGET_WAKE_TS" \
      "Reached sliding-hour Gist-edit budget (${WINDOW_USED}/${MAX_CHILD_GISTS})." \
      "$preclassify_fn"
    compute_sliding_gist_budget "${GIST_EDIT_LOG_FILE:-}" "$MAX_CHILD_GISTS" "$WINDOW_SECONDS" "${MIN_BATCH_BUDGET:-10}"
    if [ "$REMAINING_BUDGET" -le 0 ]; then
      REMAINING_BUDGET="$MAX_CHILD_GISTS"
    fi
  fi
}

# GitHub Core API の残量を確認し MIN_API_REMAINING 未満ならリセット時刻まで待機
wait_github_core_rate_limit() {
  local batch_num="$1"
  local rem reset wait_sec budget_label
  read -r rem reset < <(gh api rate_limit --jq '.resources.core | "\(.remaining) \(.reset)"' | tr -d '\r')
  if [ "$MAX_CHILD_GISTS" -gt 0 ]; then
    budget_label="${REMAINING_BUDGET}/${MAX_CHILD_GISTS}"
  else
    budget_label="unlimited"
  fi
  echo "📊 [Batch #$batch_num | $(date '+%Y-%m-%d %H:%M:%S')] GitHub API remaining: $rem | Sliding Gist budget: ${budget_label} | apply_delay: ${CURRENT_APPLY_DELAY:-$APPLY_DELAY}s"
  if [ "$rem" -lt "$MIN_API_REMAINING" ]; then
    wait_sec=$(( reset - $(date +%s) + 15 ))
    [ "$wait_sec" -lt 60 ] && wait_sec=60
    echo "⏳ Core rate limit low ($rem). Sleeping ${wait_sec}s until reset..."
    sleep "$wait_sec"
  fi
}
