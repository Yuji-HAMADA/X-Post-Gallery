import asyncio
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, MagicMock, patch

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))
try:
    import playwright  # noqa: F401
except ImportError:
    mock_pw = MagicMock()
    sys.modules["playwright"] = mock_pw
    sys.modules["playwright.async_api"] = mock_pw.async_api

import adaptive_skip
import append_to_gist
import expand_timeline_candidates as etc
import master_freshness as mf
import sort_master_gallery as smg


class TestFastMasterLoop(unittest.TestCase):
    def _setup_stub_project(self, tmpdir):
        scripts_dir = os.path.join(tmpdir, "scripts")
        os.makedirs(scripts_dir, exist_ok=True)
        venv_bin_dir = os.path.join(tmpdir, ".venv", "bin")
        os.makedirs(venv_bin_dir, exist_ok=True)
        os.symlink(sys.executable, os.path.join(venv_bin_dir, "python"))
        repo_scripts = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts"))
        shutil.copy2(
            os.path.join(repo_scripts, "run_fast_master_loop_local.sh"),
            os.path.join(scripts_dir, "run_fast_master_loop_local.sh"),
        )
        shutil.copy2(
            os.path.join(repo_scripts, "platform_env.sh"),
            os.path.join(scripts_dir, "platform_env.sh"),
        )

        log_path = os.path.join(tmpdir, "calls.log")
        for name in (
            "run_expand_timeline_local.sh",
            "run_scheduled_fetch_local.sh",
            "run_sort_master_local.sh",
        ):
            stub_path = os.path.join(scripts_dir, name)
            with open(stub_path, "w", encoding="utf-8") as f:
                f.write(f'#!/bin/bash\necho "{name}:$*" >> "{log_path}"\n')
            os.chmod(stub_path, os.stat(stub_path).st_mode | stat.S_IXUSR)

        # sync_favorites.py stub
        sync_stub = os.path.join(scripts_dir, "sync_favorites.py")
        with open(sync_stub, "w", encoding="utf-8") as f:
            f.write(
                f'import sys\n'
                f'with open("{log_path}", "a", encoding="utf-8") as fp:\n'
                f'    fp.write("sync_favorites.py:" + " ".join(sys.argv[1:]) + "\\n")\n'
            )

        return os.path.join(scripts_dir, "run_fast_master_loop_local.sh"), log_path

    def test_collect_batch_accounts_stops_early_on_max_accounts(self):
        """新規アカウント上限とスクロール上限の早い方（件数上限先到達）でスクロールを打ち切ること"""
        class FakePage:
            def __init__(self):
                self.scroll_calls = 0
                self.batches = [
                    ["existing_user", "new_1"],  # initial
                    ["new_2", "new_3"],          # scroll 1
                    ["new_4", "new_5"],          # scroll 2 (should NOT be reached)
                ]
                self.mouse = MagicMock()
                self.mouse.wheel = AsyncMock(side_effect=self._on_wheel)

            async def _on_wheel(self, dx, dy):
                self.scroll_calls += 1

            async def evaluate(self, expr):
                if expr == "window.scrollY":
                    return self.scroll_calls * 2000
                return self.batches.pop(0) if self.batches else []

        page = FakePage()
        with patch.object(etc, "dismiss_modals", new_callable=AsyncMock):
            accounts = asyncio.run(
                etc.collect_batch_accounts(
                    page,
                    scroll_batch_size=10,
                    excluded_accounts_lower={"existing_user"},
                    scroll_delay=0,
                    max_accounts=2,
                )
            )
        self.assertEqual(accounts, ["new_1", "new_2"])
        self.assertEqual(page.scroll_calls, 1)

    def test_collect_batch_accounts_stops_on_scroll_limit_first(self):
        """スクロール上限が新規アカウント上限より先に達した場合はスクロール上限で終了すること"""
        class FakePage:
            def __init__(self):
                self.scroll_calls = 0
                self.batches = [
                    ["new_1"],
                    ["new_2"],
                    ["new_3"],
                    ["new_4"],
                ]
                self.mouse = MagicMock()
                self.mouse.wheel = AsyncMock(side_effect=self._on_wheel)

            async def _on_wheel(self, dx, dy):
                self.scroll_calls += 1

            async def evaluate(self, expr):
                if expr == "window.scrollY":
                    return self.scroll_calls * 2000
                return self.batches.pop(0) if self.batches else []

        page = FakePage()
        with patch.object(etc, "dismiss_modals", new_callable=AsyncMock):
            accounts = asyncio.run(
                etc.collect_batch_accounts(
                    page,
                    scroll_batch_size=2,
                    excluded_accounts_lower=set(),
                    scroll_delay=0,
                    max_accounts=20,
                )
            )
        self.assertEqual(accounts, ["new_1", "new_2", "new_3"])
        self.assertEqual(page.scroll_calls, 2)

    def test_master_freshness_extract_and_filter_7_days(self):
        """Master Gist の last_media_updated_at と tweets[] フォールバックから7日経過判定できること"""
        now_ms = 1_795_000_000_000  # fixed reference
        three_days_ago = now_ms - 3 * mf.MS_PER_DAY
        eight_days_ago = now_ms - 8 * mf.MS_PER_DAY

        master_data = {
            "user_gists": {
                "FreshUser": {
                    "gist_id": "g1",
                    "priority_updated_at": 0,
                    "last_media_updated_at": three_days_ago,
                },
                "StaleUser": {
                    "gist_id": "g2",
                    "priority_updated_at": 0,
                    "last_media_updated_at": eight_days_ago,
                },
                "LegacyFresh": {
                    "gist_id": "g3",
                    "priority_updated_at": 0,
                },
                "NoTimestampUser": {
                    "gist_id": "g4",
                    "priority_updated_at": 0,
                },
            },
            "tweets": [
                {
                    "username": "LegacyFresh",
                    "id_str": "1",
                    "created_at": "2026-11-18 12:00:00 JST",
                    "media_urls": ["https://example.com/a.jpg"],
                }
            ],
        }
        # LegacyFresh の tweets[] created_at (2026-11-18 12:00:00 JST) に対する相対判定も検証
        ts_map = mf.extract_master_media_timestamps(master_data)
        self.assertEqual(ts_map["freshuser"], three_days_ago)
        self.assertEqual(ts_map["staleuser"], eight_days_ago)
        self.assertGreater(ts_map["legacyfresh"], 0)
        self.assertEqual(ts_map["notimestampuser"], 0)

        is_stale_fresh, elapsed_fresh, _ = mf.is_user_stale("freshuser", ts_map, 7, now_ms=now_ms)
        self.assertFalse(is_stale_fresh)
        self.assertAlmostEqual(elapsed_fresh, 3.0, places=1)

        is_stale_old, elapsed_old, _ = mf.is_user_stale("STALEUSER", ts_map, 7, now_ms=now_ms)
        self.assertTrue(is_stale_old)
        self.assertAlmostEqual(elapsed_old, 8.0, places=1)

        # 未記録アカウントは即対象
        is_stale_none, elapsed_none, _ = mf.is_user_stale("notimestampuser", ts_map, 7, now_ms=now_ms)
        self.assertTrue(is_stale_none)
        self.assertIsNone(elapsed_none)

        # LegacyFresh: 2日後の時点では fresh、9日後の時点では stale
        legacy_ts = ts_map["legacyfresh"]
        self.assertFalse(mf.is_user_stale("legacyfresh", ts_map, 7, now_ms=legacy_ts + 2 * mf.MS_PER_DAY)[0])
        self.assertTrue(mf.is_user_stale("legacyfresh", ts_map, 7, now_ms=legacy_ts + 9 * mf.MS_PER_DAY)[0])

        # require_timestamp=True（自動Favorites解除用）: 未記録(0)は安全のため False、90日以上経過のみ True
        self.assertFalse(
            mf.is_user_stale("notimestampuser", ts_map, 90, now_ms=now_ms, require_timestamp=True)[0]
        )
        self.assertFalse(
            mf.is_user_stale("staleuser", ts_map, 90, now_ms=now_ms, require_timestamp=True)[0]
        )
        self.assertTrue(
            mf.is_user_stale(
                "staleuser",
                {"staleuser": now_ms - 95 * mf.MS_PER_DAY},
                90,
                now_ms=now_ms,
                require_timestamp=True,
            )[0]
        )

    def test_append_and_sort_persist_last_media_updated_at(self):
        """append_to_gist が last_media_updated_at を記録し、既存ユーザー分や sort_master_gallery でも保持されること"""
        existing_ts = 1_700_000_000_000
        master_data = {
            "user_gists": {
                "untouched_user": {
                    "gist_id": "g_other",
                    "priority_updated_at": 0,
                    "last_media_updated_at": existing_ts,
                },
                "active_user": {
                    "gist_id": "g_active",
                    "priority_updated_at": 0,
                },
            },
            "tweets": [],
        }
        incoming = [
            {
                "username": "active_user",
                "id_str": "2000000000000000000",
                "media_urls": ["https://example.com/1.jpg"],
            }
        ]
        with patch("append_to_gist.fetch_gist_data", return_value=("data.json", {"users": {"active_user": {"tweets": []}}})), \
             patch("append_to_gist.subprocess.run"):
            res = append_to_gist.process_multi_user_append(master_data, incoming)

        self.assertGreater(res["user_gists"]["active_user"].get("last_media_updated_at", 0), 0)
        self.assertEqual(res["user_gists"]["untouched_user"].get("last_media_updated_at"), existing_ts)
        self.assertTrue(
            append_to_gist.has_last_media_updated_changed(
                {"untouched_user": existing_ts, "active_user": 0},
                res["user_gists"],
            )
        )

        # sort_master_gallery (--no-fetch-child 相当) 後も last_media_updated_at が消えないこと
        sorted_data, _, _, _ = smg.sort_master_gallery(res, fetch_child=False)
        self.assertEqual(sorted_data["user_gists"]["untouched_user"].get("last_media_updated_at"), existing_ts)
        self.assertEqual(
            sorted_data["user_gists"]["active_user"].get("last_media_updated_at"),
            res["user_gists"]["active_user"]["last_media_updated_at"],
        )

    def test_freshness_filter_combines_cleanly_with_adaptive_skip(self):
        """経過日数フィルタと既存 AdaptiveSkipManager を併用しても状態が競合しないこと"""
        with tempfile.TemporaryDirectory() as tmpdir:
            state_file = os.path.join(tmpdir, "adaptive_state.json")
            mgr = adaptive_skip.AdaptiveSkipManager(state_file=state_file, max_skip=10)
            now_ms = 1_795_000_000_000
            ts_map = {
                "fresh_fav": now_ms - 2 * mf.MS_PER_DAY,
                "stale_fav": now_ms - 10 * mf.MS_PER_DAY,
            }

            # 1. fresh_fav は経過日数フィルタでスキップされ、Adaptive Skip に記録されない
            self.assertFalse(mf.is_user_stale("fresh_fav", ts_map, 7, now_ms=now_ms)[0])
            self.assertNotIn("fresh_fav", mgr.state["users"])

            # 2. stale_fav は経過日数フィルタを通過 → 0件保存なら Adaptive Skip でバックオフ増加
            self.assertTrue(mf.is_user_stale("stale_fav", ts_map, 7, now_ms=now_ms)[0])
            should_skip, _, _ = mgr.should_skip("stale_fav")
            self.assertFalse(should_skip)
            sc, sr = mgr.record_result("stale_fav", saved_count=0)
            self.assertEqual((sc, sr), (1, 1))

            # 3. 次巡回で stale_fav は Adaptive Skip によりスキップされ、残り回数が0になる
            should_skip2, rem2, cnt2 = mgr.should_skip("stale_fav")
            self.assertTrue(should_skip2)
            self.assertEqual((cnt2, rem2), (1, 0))

    def test_fast_master_loop_default_flow_and_options(self):
        """デフォルト引数（新規20件・最終更新7日）で 4ステップが順序通り実行されること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            res = subprocess.run(
                ["bash", script_path, "--max-cycles", "1"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(
                lines,
                [
                    "run_expand_timeline_local.sh:--max-cycles 1 --new-accounts-only --max-new-accounts 20",
                    "run_scheduled_fetch_local.sh:--slot 1",
                    "sync_favorites.py:",
                    "run_scheduled_fetch_local.sh:--slot 0 --min-stale-days 7 --unfavorite-stale-days 90",
                    "run_sort_master_local.sh:",
                ],
            )

    def test_fast_master_loop_inherits_master_loop_cli_options(self):
        """run_master_loop_local.sh の既存CLIオプションと専用オプションを矛盾なく各ステップへ引き継ぐこと"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            res = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--max-cycles", "1",
                    "-n", "30",
                    "--rate-limit-wait", "120",
                    "--num-existing", "300",
                    "--scroll-batch-size", "80",
                    "--account-cooldown", "1",
                    "--max-new-accounts", "15",
                    "--min-stale-days", "14",
                    "--unfavorite-stale-days", "120",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(
                lines,
                [
                    "run_expand_timeline_local.sh:--max-cycles 1 --new-accounts-only --max-new-accounts 15 -n 30 --rate-limit-wait 120 --scroll-batch-size 80 --account-cooldown 1",
                    "run_scheduled_fetch_local.sh:--slot 1 --account-cooldown 1",
                    "sync_favorites.py:",
                    "run_scheduled_fetch_local.sh:--slot 0 --min-stale-days 14 --unfavorite-stale-days 120 --account-cooldown 1 --num-existing 300",
                    "run_sort_master_local.sh:",
                ],
            )

    def test_fast_master_loop_unfavorite_stale_days_zero_disables_flag(self):
        """--unfavorite-stale-days 0 指定時は Slot 0 へ自動解除オプションを渡さないこと"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            res = subprocess.run(
                ["bash", script_path, "--max-cycles", "1", "--unfavorite-stale-days", "0"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertIn("run_scheduled_fetch_local.sh:--slot 0 --min-stale-days 7", lines)

    def test_fast_master_loop_help_validation_and_auth_abort(self):
        """--help / 不正オプション検証 / 認証切れ(exit 41)即時停止が正しく機能すること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            res_help = subprocess.run(["bash", script_path, "--help"], capture_output=True, text=True, timeout=10)
            self.assertEqual(res_help.returncode, 0)
            self.assertIn("--max-new-accounts", res_help.stdout)
            self.assertIn("--min-stale-days", res_help.stdout)
            self.assertFalse(os.path.exists(log_path))

            res_bad = subprocess.run(
                ["bash", script_path, "--max-new-accounts", "0"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(res_bad.returncode, 0)

            res_bad_days = subprocess.run(
                ["bash", script_path, "--min-stale-days", "abc"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(res_bad_days.returncode, 0)

            # Step 3 で exit 41 が返ったら Step 4 や次サイクルへ進まず即停止すること
            sched_stub = os.path.join(tmpdir, "scripts", "run_scheduled_fetch_local.sh")
            with open(sched_stub, "w", encoding="utf-8") as f:
                f.write(
                    f'#!/bin/bash\n'
                    f'echo "run_scheduled_fetch_local.sh:$*" >> "{log_path}"\n'
                    f'if [[ "$*" == *"--slot 0"* ]]; then exit 41; fi\n'
                )
            os.chmod(sched_stub, os.stat(sched_stub).st_mode | stat.S_IXUSR)

            res_41 = subprocess.run(
                ["bash", script_path, "--max-cycles", "2"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res_41.returncode, 41)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertNotIn("run_sort_master_local.sh:", lines)


if __name__ == "__main__":
    unittest.main()
