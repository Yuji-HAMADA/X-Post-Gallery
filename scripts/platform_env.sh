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

# GitHub Gist 編集の 1 時間ローリング枠 (WINDOW_START_TS / WINDOW_UPDATED / WINDOW_SECONDS / MAX_CHILD_GISTS) を更新・待機し REMAINING_BUDGET を設定
wait_github_gist_budget() {
  local now_ts sleep_sec
  now_ts=$(date +%s)
  if [ "$WINDOW_START_TS" -gt 0 ] && [ $(( now_ts - WINDOW_START_TS )) -ge "$WINDOW_SECONDS" ]; then
    WINDOW_START_TS=0
    WINDOW_UPDATED=0
  fi

  REMAINING_BUDGET=$(( MAX_CHILD_GISTS - WINDOW_UPDATED ))
  if [ "$REMAINING_BUDGET" -le 0 ]; then
    sleep_sec=$(( WINDOW_START_TS + WINDOW_SECONDS - now_ts ))
    [ "$sleep_sec" -lt 10 ] && sleep_sec=10
    echo "⏳ Reached hourly Gist-edit budget (${WINDOW_UPDATED}/${MAX_CHILD_GISTS}). Sleeping ${sleep_sec}s (~$((sleep_sec / 60))m) until window resets..."
    sleep "$sleep_sec"
    WINDOW_START_TS=0
    WINDOW_UPDATED=0
    REMAINING_BUDGET="$MAX_CHILD_GISTS"
  fi
}

# GitHub Core API の残量を確認し MIN_API_REMAINING 未満ならリセット時刻まで待機
wait_github_core_rate_limit() {
  local batch_num="$1"
  local rem reset wait_sec
  read -r rem reset < <(gh api rate_limit --jq '.resources.core | "\(.remaining) \(.reset)"' | tr -d '\r')
  echo "📊 [Batch #$batch_num | $(date '+%Y-%m-%d %H:%M:%S')] GitHub API remaining: $rem | Hourly Gist budget: ${REMAINING_BUDGET}/${MAX_CHILD_GISTS}"
  if [ "$rem" -lt "$MIN_API_REMAINING" ]; then
    wait_sec=$(( reset - $(date +%s) + 15 ))
    [ "$wait_sec" -lt 60 ] && wait_sec=60
    echo "⏳ Core rate limit low ($rem). Sleeping ${wait_sec}s until reset..."
    sleep "$wait_sec"
  fi
}
