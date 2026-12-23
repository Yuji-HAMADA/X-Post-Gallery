#!/bin/bash
# ==============================================================================
# run_fetch_favorites_local.sh
# X (Twitter) お気に入り巡回スクリプト（favorites同期 ＆ Slot 0 巡回）
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

source "$SCRIPT_DIR/platform_env.sh"
load_project_env "$PROJECT_DIR"
resolve_platform_env "$PROJECT_DIR"
resolve_venv_python "$PROJECT_DIR"

echo "=========================================="
echo "🌟 [$(date '+%Y-%m-%d %H:%M:%S')] Favorites Sync & Crawl Started ($PLATFORM_LABEL)"
echo "=========================================="

# 1. お気に入りリスト (favorites.json) と Slot 0 キュー (fetch_queue.json) を同期
#    お気に入り解除されたアカウントを除外し、新規お気に入りを追加
"$PYTHON_BIN" "$PROJECT_DIR/scripts/sync_favorites.py"

# 1.5. X フォロー中アカウント一覧を自動同期（デフォルト毎サイクル = 0h）
if [[ "${PLATFORM:-x}" == "x" ]]; then
  "$PYTHON_BIN" "$PROJECT_DIR/scripts/sync_x_following.py" --min-interval-hours "${FOLLOWING_SYNC_MIN_INTERVAL_HOURS:-0}" || echo "⚠️ Warning: sync_x_following.py failed. Proceeding with crawl."
fi

# 2. Slot 0 (お気に入り巡回枠) のクローリング実行
exec "$SCRIPT_DIR/run_scheduled_fetch_local.sh" --slot 0 "$@"
