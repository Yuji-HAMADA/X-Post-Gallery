#!/bin/bash

# --- デフォルト値の設定 ---
GIST_ID=""
USER=""
MODE="post_only"
NUM=500
STOP_ON_EXISTING=""
FORCE_EMPTY=""
PROMOTE_GIST_ID=""
FROM_SCRATCH=""
FETCH_ALL=""
CLASSIFY_AND_PRUNE=""
IS_CANDIDATE=""
PLATFORM_ARG="${PLATFORM:-x}"

# --- 引数の解析 ---
while [ $# -gt 0 ]; do
  case "$1" in
    -g|--gist-id)
      GIST_ID="$2"
      shift 2
      ;;
    -u|--user)
      USER="$2"
      shift 2
      ;;
    -n|--num)
      NUM="$2"
      shift 2
      ;;
    -s|--stop-on-existing)
      STOP_ON_EXISTING="-s"
      shift
      ;;
    -f|--force-empty)
      FORCE_EMPTY="--force-empty"
      shift
      ;;
    -p|--promote-gist-id)
      PROMOTE_GIST_ID="$2"
      shift 2
      ;;
    -r|--from-scratch)
      FROM_SCRATCH="--from-scratch"
      shift
      ;;
    -a|--fetch-all)
      FETCH_ALL="--fetch-all"
      shift
      ;;
    --classify-and-prune)
      CLASSIFY_AND_PRUNE="--classify-and-prune"
      shift
      ;;
    --is-candidate)
      IS_CANDIDATE="--is-candidate"
      shift
      ;;
    --platform)
      PLATFORM_ARG="$2"
      shift 2
      ;;
    *)
      echo "Usage: $0 -g gist_id -u user [-n num] [-s] [-f] [-p promote_gist_id] [--from-scratch] [--fetch-all] [--classify-and-prune] [--is-candidate] [--platform x|instagram|tiktok]"
      exit 1
      ;;
  esac
done

# 必須引数のチェック
if [ -z "$GIST_ID" ]; then
    echo "❌ Error: Gist ID (-g) is required."
    exit 1
fi
if [ -z "$USER" ]; then
    echo "❌ Error: User (-u) is required."
    exit 1
fi

echo "=========================================="
echo "Append to Gist"
echo "  Platform         : $PLATFORM_ARG"
echo "  Gist ID          : $GIST_ID"
echo "  Target           : @$USER"
echo "  Mode             : $MODE (fixed)"
echo "  Num              : ${FETCH_ALL:+all (unlimited)}${FETCH_ALL:-$NUM}"
echo "  Stop on existing : ${STOP_ON_EXISTING:-(skip mode)}"
echo "  Force empty      : ${FORCE_EMPTY:-(no)}"
echo "  From scratch     : ${FROM_SCRATCH:-(no)}"
echo "  Fetch all        : ${FETCH_ALL:-(no)}"
echo "  Classify & prune : ${CLASSIFY_AND_PRUNE:-(no)}"
echo "  Promote Gist     : ${PROMOTE_GIST_ID:-(none)}"
echo "=========================================="

# --- 仮想環境の有効化 ---
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$PROJECT_DIR/scripts/platform_env.sh"
resolve_venv_python "$PROJECT_DIR"

PY_ARGS=(
  scripts/append_to_gist.py
  --platform "$PLATFORM_ARG"
  -g "$GIST_ID"
  -u "$USER"
  -n "$NUM"
)
[ -n "$STOP_ON_EXISTING" ] && PY_ARGS+=("$STOP_ON_EXISTING")
[ -n "$FORCE_EMPTY" ] && PY_ARGS+=("$FORCE_EMPTY")
[ -n "$FROM_SCRATCH" ] && PY_ARGS+=("$FROM_SCRATCH")
[ -n "$FETCH_ALL" ] && PY_ARGS+=("$FETCH_ALL")
[ -n "$CLASSIFY_AND_PRUNE" ] && PY_ARGS+=("$CLASSIFY_AND_PRUNE")
[ -n "$PROMOTE_GIST_ID" ] && PY_ARGS+=(--promote-gist-id "$PROMOTE_GIST_ID")
[ -n "$IS_CANDIDATE" ] && PY_ARGS+=("$IS_CANDIDATE")

"$PYTHON_BIN" "${PY_ARGS[@]}"
