#!/bin/bash
# test_crawler_slot1_defer_full_fetched.sh
# Slot 1 で full_fetched 済み + --classify-and-prune なしのためスキップされたエントリを
# キューから消さずに保留し、通常エントリのみ消化して無限ループせず終了することを検証
set -euo pipefail

TMP_DIR=$(mktemp -d /tmp/test_slot1_defer_XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$TMP_DIR/work"
MOCK_BIN="$TMP_DIR/bin"
mkdir -p "$WORK_DIR/scripts" "$WORK_DIR/data" "$MOCK_BIN"

# テスト対象スクリプトを独立ワークスペースへコピー（本番ファイルを書き換えない）
cp -p "$PROJECT_DIR/scripts/run_scheduled_fetch_local.sh" "$WORK_DIR/scripts/"
cp -p "$PROJECT_DIR/scripts/platform_env.sh" "$WORK_DIR/scripts/"
cp -p "$PROJECT_DIR/scripts/adaptive_skip.py" "$WORK_DIR/scripts/"
ln -s "$PROJECT_DIR/.venv" "$WORK_DIR/.venv"
echo '{"cookies": []}' > "$WORK_DIR/data/auth.json"

SLOT0_FILE="$TMP_DIR/mock_slot0.json"
SLOT1_FILE="$TMP_DIR/mock_slot1.json"
APPEND_LOG="$TMP_DIR/append.log"
: > "$APPEND_LOG"

cat << 'EOF' > "$SLOT0_FILE"
{
  "status": "idle",
  "default_count": 500,
  "sibling_gist_id": "dummy_slot1",
  "users": []
}
EOF

cat << 'EOF' > "$SLOT1_FILE"
{
  "status": "idle",
  "default_count": 500,
  "users": [
    {"user": "already_fetched_user", "count": 0, "stop_on_existing": false, "from_scratch": false, "fetch_all": true, "done": false},
    {"user": "normal_user", "count": 100, "stop_on_existing": true, "from_scratch": false, "done": false}
  ]
}
EOF

cat << EOF > "$MOCK_BIN/gh"
#!/bin/bash
if [ "\$1" = "gist" ] && [ "\$2" = "view" ]; then
  GIST_ID="\$3"
  if [ "\$GIST_ID" = "dummy_slot0" ]; then
    cat "$SLOT0_FILE"
  else
    cat "$SLOT1_FILE"
  fi
elif [ "\$1" = "gist" ] && [ "\$2" = "edit" ]; then
  GIST_ID="\$3"
  if [ "\$GIST_ID" = "dummy_slot0" ]; then
    cp "\${@: -1}" "$SLOT0_FILE"
  else
    cp "\${@: -1}" "$SLOT1_FILE"
  fi
fi
EOF
chmod +x "$MOCK_BIN/gh"

cat << EOF > "$WORK_DIR/append_gist.sh"
#!/bin/bash
USER=""
FETCH_ALL="false"
while [ \$# -gt 0 ]; do
  case "\$1" in
    -u) USER="\$2"; shift 2 ;;
    --fetch-all) FETCH_ALL="true"; shift ;;
    *) shift ;;
  esac
done

echo "APPEND user=\$USER fetch_all=\$FETCH_ALL" >> "$APPEND_LOG"
if [ "\$USER" = "already_fetched_user" ]; then
  echo "{\"user\": \"\$USER\", \"tweets_saved\": 0, \"status\": \"skipped_already_full_fetched\"}" > "$WORK_DIR/data/.last_fetch_result.json"
else
  echo "{\"user\": \"\$USER\", \"tweets_saved\": 3, \"status\": \"ok\"}" > "$WORK_DIR/data/.last_fetch_result.json"
fi
exit 0
EOF
chmod +x "$WORK_DIR/append_gist.sh"

export PATH="$MOCK_BIN:$PATH"
export GH_TOKEN="dummy_token"
export FETCH_QUEUE_GIST_ID="dummy_slot0"
export FETCH_QUEUE_SLOT1_GIST_ID="dummy_slot1"

(cd "$WORK_DIR" && bash "$WORK_DIR/scripts/run_scheduled_fetch_local.sh" --slot 1 --account-cooldown 0 --account-cooldown-jitter 0)

echo "--- 実行後の Slot 1 キュー状態 ---"
cat "$SLOT1_FILE"
echo "--- append_gist 呼び出しログ ---"
cat "$APPEND_LOG"

# 検証1: already_fetched_user は1回だけ呼ばれて終了（無限ループしないこと）
DEFERRED_CALLS=$(grep -c "APPEND user=already_fetched_user fetch_all=true" "$APPEND_LOG" || echo 0)
if [ "$DEFERRED_CALLS" -eq 1 ]; then
  echo "✅ PASS: already_fetched_user invoked once and not re-looped"
else
  echo "❌ FAIL: already_fetched_user invoked $DEFERRED_CALLS times (expected 1)"
  exit 1
fi

# 検証2: normal_user は通常通り1回処理されたこと
NORMAL_CALLS=$(grep -c "APPEND user=normal_user fetch_all=false" "$APPEND_LOG" || echo 0)
if [ "$NORMAL_CALLS" -eq 1 ]; then
  echo "✅ PASS: normal_user invoked once"
else
  echo "❌ FAIL: normal_user invoked $NORMAL_CALLS times (expected 1)"
  exit 1
fi

# 検証3: already_fetched_user のみ Slot 1 に残り、normal_user は削除されていること
REMAINING_LEN=$(jq '.users | length' "$SLOT1_FILE")
REMAINING_USER=$(jq -r '.users[0].user // empty' "$SLOT1_FILE")
SLOT_STATUS=$(jq -r '.status // empty' "$SLOT1_FILE")
if [ "$REMAINING_LEN" -eq 1 ] && [ "$REMAINING_USER" = "already_fetched_user" ] && [ "$SLOT_STATUS" = "idle" ]; then
  echo "✅ PASS: Slot 1 kept already_fetched_user for --classify-and-prune run, removed normal_user, and reset status to idle"
else
  echo "❌ FAIL: Unexpected Slot 1 state (len=$REMAINING_LEN, user=$REMAINING_USER, status=$SLOT_STATUS)"
  exit 1
fi

echo "=========================================="
echo "🎉 ALL SLOT 1 DEFER FULL-FETCHED TESTS PASSED!"
echo "=========================================="
