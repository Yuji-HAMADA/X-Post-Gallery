import asyncio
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

import expand_timeline_candidates as etc


class TestMasterLoopScript(unittest.TestCase):
    def _setup_stub_project(self, tmpdir):
        scripts_dir = os.path.join(tmpdir, "scripts")
        os.makedirs(scripts_dir, exist_ok=True)
        repo_scripts = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts"))
        shutil.copy2(os.path.join(repo_scripts, "run_master_loop_local.sh"), os.path.join(scripts_dir, "run_master_loop_local.sh"))
        shutil.copy2(os.path.join(repo_scripts, "platform_env.sh"), os.path.join(scripts_dir, "platform_env.sh"))

        log_path = os.path.join(tmpdir, "calls.log")
        for name in ("run_expand_timeline_local.sh", "run_scheduled_fetch_local.sh", "run_sort_master_local.sh"):
            stub_path = os.path.join(scripts_dir, name)
            with open(stub_path, "w", encoding="utf-8") as f:
                f.write(f'#!/bin/bash\necho "{name}:$*" >> "{log_path}"\n')
            os.chmod(stub_path, os.stat(stub_path).st_mode | stat.S_IXUSR)
        return os.path.join(scripts_dir, "run_master_loop_local.sh"), log_path

    def test_max_cycles_stops_after_requested_iterations(self):
        """--max-cycles 指定回数でマスター統合ループが終了し、子スクリプトへ --max-cycles を漏らさないこと"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            res = subprocess.run(
                ["bash", script_path, "--platform", "tiktok", "--max-cycles", "1", "-n", "30", "--num-existing", "100"],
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
                    "run_expand_timeline_local.sh:--max-cycles 1 -n 30 --num-existing 100",
                    "run_scheduled_fetch_local.sh:-n 30 --num-existing 100",
                    "run_sort_master_local.sh:",
                ],
            )
            self.assertIn("Stopping master loop", res.stdout)

    def test_max_cycles_equals_syntax_runs_exact_count(self):
        """--max-cycles=2 形式でも2巡で終了すること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            res = subprocess.run(
                ["bash", script_path, "--max-cycles=2"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(len(lines), 6)

    def test_invalid_max_cycles_exits_nonzero(self):
        """数値以外の --max-cycles 指定時はエラー終了すること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, _ = self._setup_stub_project(tmpdir)
            res = subprocess.run(
                ["bash", script_path, "--max-cycles", "abc"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(res.returncode, 0)

    def test_help_flag_exits_zero_without_running_steps(self):
        """--help / -h 指定時にヘルプを表示して即終了し、Step 1〜3 を一切実行しないこと"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            for flag in ("--help", "-h"):
                res = subprocess.run(
                    ["bash", script_path, flag],
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(res.returncode, 0, msg=res.stderr)
                self.assertIn("Usage:", res.stdout)
                self.assertIn("--max-cycles", res.stdout)
                self.assertFalse(os.path.exists(log_path))

    def test_auth_error_exit_41_stops_master_loop_immediately(self):
        """Step 1 が認証切れ (exit 41) を返したら Step 2/3 や次巡回に進まず即終了すること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            expand_stub = os.path.join(tmpdir, "scripts", "run_expand_timeline_local.sh")
            with open(expand_stub, "w", encoding="utf-8") as f:
                f.write(f'#!/bin/bash\necho "run_expand_timeline_local.sh:41" >> "{log_path}"\nexit 41\n')
            os.chmod(expand_stub, os.stat(expand_stub).st_mode | stat.S_IXUSR)

            res = subprocess.run(
                ["bash", script_path, "--platform", "instagram", "--max-cycles", "3"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 41)
            self.assertIn("Auth session expired", res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(lines, ["run_expand_timeline_local.sh:41"])

    def test_github_auth_error_exit_45_stops_master_loop_immediately(self):
        """Step 1 または Step 2 が GitHub API 認証エラー (exit 45) を返したら即座にループを停止すること"""
        # Step 1 で exit 45 -> Step 2/3 へ進まず終了
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            expand_stub = os.path.join(tmpdir, "scripts", "run_expand_timeline_local.sh")
            with open(expand_stub, "w", encoding="utf-8") as f:
                f.write(f'#!/bin/bash\necho "run_expand_timeline_local.sh:45" >> "{log_path}"\nexit 45\n')
            os.chmod(expand_stub, os.stat(expand_stub).st_mode | stat.S_IXUSR)

            res = subprocess.run(
                ["bash", script_path, "--max-cycles", "3"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 45)
            self.assertIn("GitHub API authentication failed", res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(lines, ["run_expand_timeline_local.sh:45"])

        # Step 2 で exit 45 -> Step 3 へ進まず終了
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            sched_stub = os.path.join(tmpdir, "scripts", "run_scheduled_fetch_local.sh")
            with open(sched_stub, "w", encoding="utf-8") as f:
                f.write(f'#!/bin/bash\necho "run_scheduled_fetch_local.sh:45" >> "{log_path}"\nexit 45\n')
            os.chmod(sched_stub, os.stat(sched_stub).st_mode | stat.S_IXUSR)

            res = subprocess.run(
                ["bash", script_path, "--max-cycles", "3"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 45)
            self.assertIn("GitHub API authentication failed", res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(len(lines), 2)
            self.assertTrue(lines[0].startswith("run_expand_timeline_local.sh:"))
            self.assertEqual(lines[1], "run_scheduled_fetch_local.sh:45")

    def test_fetch_master_data_fast_fails_on_http_401(self):
        """fetch_master_data が HTTP 401 時に {} へ握りつぶさず専用コード 45 で即終了すること"""
        err_401 = subprocess.CalledProcessError(
            1, ["gh", "api", "gists/master1"], stderr="gh: Bad credentials (HTTP 401)"
        )
        with patch.object(etc.subprocess, "run", side_effect=err_401) as mock_run:
            with self.assertRaises(SystemExit) as cm:
                etc.fetch_master_data("master1")
        self.assertEqual(cm.exception.code, 45)
        self.assertEqual(mock_run.call_count, 1)

    def test_detect_timeline_auth_error_catches_instagram_root_login_form(self):
        """Instagram ルートURL上のログイン画面を認証切れとして検知し、正常フィードは誤検知しないこと"""
        login_page = MagicMock()
        login_page.url = "https://www.instagram.com/"
        login_page.evaluate = AsyncMock(return_value={
            "hasPassword": True,
            "hasLoginInput": True,
            "articles": 0,
            "hasInbox": False,
            "text": "log into instagram forgot password?",
        })
        reason = asyncio.run(etc.detect_timeline_auth_error(login_page, "instagram"))
        self.assertIsNotNone(reason)
        self.assertIn("session expired", reason.lower())

        ok_page = MagicMock()
        ok_page.url = "https://www.instagram.com/"
        ok_page.evaluate = AsyncMock(return_value={
            "hasPassword": False,
            "hasLoginInput": False,
            "articles": 5,
            "hasInbox": True,
            "text": "home feed posts",
        })
        self.assertIsNone(asyncio.run(etc.detect_timeline_auth_error(ok_page, "instagram")))

        x_login_page = MagicMock()
        x_login_page.url = "https://x.com/i/flow/login"
        self.assertIsNotNone(asyncio.run(etc.detect_timeline_auth_error(x_login_page, "x")))

    def test_detect_timeline_auth_error_catches_tiktok_logged_out_following(self):
        """TikTok /following の未ログイン画面を認証切れとして検知し、ログイン済みや /foryou は誤検知しないこと"""
        # 未ログインの /following（ログインボタンあり・プロフィール/フィード無し）
        logged_out_following = MagicMock()
        logged_out_following.url = "https://www.tiktok.com/following"
        logged_out_following.evaluate = AsyncMock(return_value={
            "hasCaptcha": False,
            "hasLoginButton": True,
            "hasProfileNav": False,
            "hasFeedItems": False,
        })
        reason = asyncio.run(etc.detect_timeline_auth_error(logged_out_following, "tiktok"))
        self.assertIsNotNone(reason)
        self.assertIn("logged-out", reason.lower())

        # ログイン済みの /following（ログインボタン無し）
        logged_in_following = MagicMock()
        logged_in_following.url = "https://www.tiktok.com/following"
        logged_in_following.evaluate = AsyncMock(return_value={
            "hasCaptcha": False,
            "hasLoginButton": False,
            "hasProfileNav": True,
            "hasFeedItems": True,
        })
        self.assertIsNone(asyncio.run(etc.detect_timeline_auth_error(logged_in_following, "tiktok")))

        # 未ログインの /foryou はおすすめフィードとして取得可能なため誤検知しないこと
        logged_out_foryou = MagicMock()
        logged_out_foryou.url = "https://www.tiktok.com/foryou"
        logged_out_foryou.evaluate = AsyncMock(return_value={
            "hasCaptcha": False,
            "hasLoginButton": True,
            "hasProfileNav": False,
            "hasFeedItems": False,
        })
        self.assertIsNone(asyncio.run(etc.detect_timeline_auth_error(logged_out_foryou, "tiktok")))

        # CAPTCHA 画面は URL によらず検知すること
        captcha_page = MagicMock()
        captcha_page.url = "https://www.tiktok.com/foryou"
        captcha_page.evaluate = AsyncMock(return_value={
            "hasCaptcha": True,
            "hasLoginButton": False,
            "hasProfileNav": False,
            "hasFeedItems": False,
        })
        captcha_reason = asyncio.run(etc.detect_timeline_auth_error(captcha_page, "tiktok"))
        self.assertIsNotNone(captcha_reason)
        self.assertIn("captcha", captcha_reason.lower())

    def test_extract_fresh_existing_users_and_parse_min_stale_days(self):
        """--min-stale-days 指定時に最終ポスト/更新が閾値未満の既存アカウントのみスキップ対象になること"""
        now_ms = 1_780_000_000_000  # 基準時刻
        ms_per_hour = 3_600_000
        master_data = {
            "user_gists": {
                # 6時間前に更新済み -> 1日未満なのでスキップ対象
                "FreshUpdated": {"gist_id": "g1", "last_media_updated_at": now_ms - 6 * ms_per_hour},
                # 30時間前に更新済み -> 1日以上経過しているため取得対象
                "StaleUpdated": {"gist_id": "g2", "last_media_updated_at": now_ms - 30 * ms_per_hour},
                # last_media_updated_at 未設定だが代表ポスト時刻が12時間前 -> スキップ対象
                "FreshByTweet": {"gist_id": "g3"},
                # タイムスタンプ完全未記録 -> 安全側で取得対象（スキップしない）
                "NoTimestamp": {"gist_id": "g4"},
            },
            "tweets": [
                {
                    "id_str": "1",
                    "username": "FreshByTweet",
                    "created_at": "2026-05-28 21:06:40 JST",  # フォールバック検証用に直接時刻を上書きしない代わりにパッチ不可なら Unix 相当
                }
            ],
        }
        # now_ms と整合する created_at を設定（now_ms - 12h の UTC/JST 文字列）
        from datetime import datetime, timezone, timedelta
        dt_12h_ago_jst = datetime.fromtimestamp((now_ms - 12 * ms_per_hour) / 1000, tz=timezone(timedelta(hours=9)))
        master_data["tweets"][0]["created_at"] = dt_12h_ago_jst.strftime("%Y-%m-%d %H:%M:%S JST")

        fresh = etc.extract_fresh_existing_users(master_data, min_stale_days=1.0, now_ms=now_ms)
        self.assertEqual(fresh, {"freshupdated", "freshbytweet"})

        # min_stale_days=0 のときは何もスキップしない
        self.assertEqual(etc.extract_fresh_existing_users(master_data, min_stale_days=0.0, now_ms=now_ms), set())

        # CLI 引数パース確認
        with patch.object(sys, "argv", ["expand_timeline_candidates.py", "--min-stale-days", "1.5"]):
            parsed = etc.parse_args()
            self.assertEqual(parsed.min_stale_days, 1.5)

    def test_step2_rate_limit_exit_42_waits_and_resumes_step2_before_sort(self):
        """Step 2 がレート制限 (exit 42) で中断した場合、待機後に Step 3 や次サイクルへ進まず Step 2 を再開すること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            counter_file = os.path.join(tmpdir, "step2_count")
            sched_stub = os.path.join(tmpdir, "scripts", "run_scheduled_fetch_local.sh")
            with open(sched_stub, "w", encoding="utf-8") as f:
                f.write(
                    "#!/bin/bash\n"
                    f'COUNT=$(cat "{counter_file}" 2>/dev/null || echo 0)\n'
                    "COUNT=$((COUNT + 1))\n"
                    f'echo "$COUNT" > "{counter_file}"\n'
                    f'echo "run_scheduled_fetch_local.sh:attempt=$COUNT:$*" >> "{log_path}"\n'
                    'if [ "$COUNT" -eq 1 ]; then exit 42; fi\n'
                    "exit 0\n"
                )
            os.chmod(sched_stub, os.stat(sched_stub).st_mode | stat.S_IXUSR)

            res = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "tiktok",
                    "--max-cycles",
                    "1",
                    "--rate-limit-wait",
                    "0",
                    "--classify-and-prune",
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
                    "run_expand_timeline_local.sh:--max-cycles 1 --rate-limit-wait 0 --classify-and-prune",
                    "run_scheduled_fetch_local.sh:attempt=1:--rate-limit-wait 0 --classify-and-prune",
                    "run_scheduled_fetch_local.sh:attempt=2:--rate-limit-wait 0 --classify-and-prune",
                    "run_sort_master_local.sh:",
                ],
            )
            self.assertIn("Rate limit detected in Step 2 (exit 42)", res.stdout)
            self.assertIn("Resuming Step 2/3", res.stdout)

    def test_step0_promotes_orange_accounts_once_before_step1_when_classify_enabled_on_x(self):
        """X + --classify-and-prune 時に Step 0/1.5/2.4 でインターリーブ実行され、--no-interleave-orange や 0 件時はスキップすること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            # ダミーの .venv/bin/python と classify_full_fetched.py を配置
            venv_bin = os.path.join(tmpdir, ".venv", "bin")
            os.makedirs(venv_bin, exist_ok=True)
            fake_py = os.path.join(venv_bin, "python")
            with open(fake_py, "w", encoding="utf-8") as f:
                f.write(
                    "#!/bin/bash\n"
                    f'echo "python:$*" >> "{log_path}"\n'
                    'if [ "${FAKE_NO_ORANGE:-0}" = "1" ]; then echo "🎉 No orange-badge accounts remaining in scope!"; fi\n'
                    "exit 0\n"
                )
            os.chmod(fake_py, os.stat(fake_py).st_mode | stat.S_IXUSR)
            with open(os.path.join(tmpdir, "scripts", "classify_full_fetched.py"), "w", encoding="utf-8") as f:
                f.write("# stub\n")

            # ケース1: デフォルト (インターリーブ有効) -> Step 0 -> Step 1 -> Step 1.5 -> Step 2 -> Step 2.4 -> Step 3
            res = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "x",
                    "--max-cycles",
                    "1",
                    "--classify-and-prune",
                    "--orange-max-accounts",
                    "25",
                    "--orange-max-child-gists",
                    "20",
                    "--orange-min-shared-budget",
                    "5",
                    "--orange-apply-delay",
                    "2.5",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(len(lines), 6, msg=lines)
            expected_cmd = "classify_full_fetched.py --platform x --scope all --max-accounts 25 --max-child-gists 20 --min-shared-budget 5 --apply-delay 2.5 --apply"
            self.assertIn(expected_cmd, lines[0])
            self.assertEqual(lines[1], "run_expand_timeline_local.sh:--max-cycles 1 --classify-and-prune")
            self.assertIn(expected_cmd, lines[2])
            self.assertEqual(lines[3], "run_scheduled_fetch_local.sh:--classify-and-prune")
            self.assertIn(expected_cmd, lines[4])
            self.assertEqual(lines[5], "run_sort_master_local.sh:")

            # ケース2: --no-interleave-orange -> Step 0 のみ実行 (Step 1.5 / 2.4 はスキップ)
            open(log_path, "w").close()
            res_no_il = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "x",
                    "--max-cycles",
                    "1",
                    "--classify-and-prune",
                    "--no-interleave-orange",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res_no_il.returncode, 0, msg=res_no_il.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines_no_il = [line.strip() for line in f if line.strip()]
            self.assertEqual(len(lines_no_il), 4, msg=lines_no_il)
            self.assertIn("classify_full_fetched.py", lines_no_il[0])

            # ケース3: Step 0 がオレンジ 0 件を報告したら同一サイクルの Step 1.5 / 2.4 を自動スキップ
            open(log_path, "w").close()
            env_zero = dict(os.environ, FAKE_NO_ORANGE="1")
            res_zero = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "x",
                    "--max-cycles",
                    "1",
                    "--classify-and-prune",
                ],
                capture_output=True,
                text=True,
                env=env_zero,
                timeout=10,
            )
            self.assertEqual(res_zero.returncode, 0, msg=res_zero.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines_zero = [line.strip() for line in f if line.strip()]
            self.assertEqual(sum(1 for ln in lines_zero if "classify_full_fetched.py" in ln), 1, msg=lines_zero)

            # ケース4: --classify-and-prune なし -> Step 0/1.5/2.4 は実行されない
            open(log_path, "w").close()
            res2 = subprocess.run(
                ["bash", script_path, "--platform", "x", "--max-cycles", "1"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res2.returncode, 0, msg=res2.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines2 = [line.strip() for line in f if line.strip()]
            self.assertFalse(any("classify_full_fetched.py" in ln for ln in lines2))

    def test_step25_auto_full_fetch_runs_after_step2_and_before_sort(self):
        """--auto-full-fetch 指定時のみ Step 2 の直後・Step 3 の前に auto_full_fetch.py が実行されること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            venv_bin = os.path.join(tmpdir, ".venv", "bin")
            os.makedirs(venv_bin, exist_ok=True)
            fake_py = os.path.join(venv_bin, "python")
            with open(fake_py, "w", encoding="utf-8") as f:
                f.write(
                    "#!/bin/bash\n"
                    f'echo "python:$*" >> "{log_path}"\n'
                    "exit 0\n"
                )
            os.chmod(fake_py, os.stat(fake_py).st_mode | stat.S_IXUSR)
            with open(os.path.join(tmpdir, "scripts", "auto_full_fetch.py"), "w", encoding="utf-8") as f:
                f.write("# stub\n")

            res = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "x",
                    "--max-cycles",
                    "1",
                    "--classify-and-prune",
                    "--adaptive-cooldown",
                    "--auto-full-fetch",
                    "10",
                    "--auto-full-fetch-scope",
                    "favorites",
                    "--auto-full-fetch-order",
                    "priority",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(len(lines), 4)
            self.assertEqual(
                lines[0],
                "run_expand_timeline_local.sh:--max-cycles 1 --classify-and-prune --adaptive-cooldown",
            )
            self.assertEqual(
                lines[1],
                "run_scheduled_fetch_local.sh:--classify-and-prune --adaptive-cooldown",
            )
            self.assertIn(
                "auto_full_fetch.py --platform x --limit 10 --scope favorites --order priority",
                lines[2],
            )
            self.assertIn("--classify-and-prune", lines[2])
            self.assertIn("--adaptive-cooldown", lines[2])
            self.assertEqual(lines[3], "run_sort_master_local.sh:")

    def test_step25b_sync_x_following_runs_every_cycle_by_default_and_respects_interval_option(self):
        """sync_x_following.py がデフォルトで --min-interval-hours 0 で毎サイクル呼ばれ、--following-sync-interval で上書きできること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            venv_bin = os.path.join(tmpdir, ".venv", "bin")
            os.makedirs(venv_bin, exist_ok=True)
            fake_py = os.path.join(venv_bin, "python")
            with open(fake_py, "w", encoding="utf-8") as f:
                f.write(
                    "#!/bin/bash\n"
                    f'echo "python:$*" >> "{log_path}"\n'
                    "exit 0\n"
                )
            os.chmod(fake_py, os.stat(fake_py).st_mode | stat.S_IXUSR)
            with open(os.path.join(tmpdir, "scripts", "sync_x_following.py"), "w", encoding="utf-8") as f:
                f.write("# stub\n")

            # デフォルト: --min-interval-hours 0
            res = subprocess.run(
                ["bash", script_path, "--platform", "x", "--max-cycles", "1"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            self.assertTrue(
                any("sync_x_following.py --min-interval-hours 0" in ln for ln in lines),
                msg=lines,
            )

            # 明示指定: --following-sync-interval 6
            open(log_path, "w").close()
            res2 = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "x",
                    "--max-cycles",
                    "1",
                    "--following-sync-interval",
                    "6",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res2.returncode, 0, msg=res2.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines2 = [line.strip() for line in f if line.strip()]
            self.assertTrue(
                any("sync_x_following.py --min-interval-hours 6" in ln for ln in lines2),
                msg=lines2,
            )

    def test_orange_priority_mode_uses_full_budget_defers_slot0_and_auto_full_fetch_until_cleared(self):
        """--orange-priority 時は残オレンジがある間 Step 1/Slot 0/auto_full_fetch/following/sort をスキップしてオレンジ消化に専念し、0件時は通常巡回へ移行すること"""
        with tempfile.TemporaryDirectory() as tmpdir:
            script_path, log_path = self._setup_stub_project(tmpdir)
            venv_bin = os.path.join(tmpdir, ".venv", "bin")
            os.makedirs(venv_bin, exist_ok=True)
            fake_py = os.path.join(venv_bin, "python")
            with open(fake_py, "w", encoding="utf-8") as f:
                f.write(
                    "#!/bin/bash\n"
                    f'echo "python:$*" >> "{log_path}"\n'
                    'if [ "${FAKE_NO_ORANGE:-0}" = "1" ] && [[ "$*" == *"classify_full_fetched.py"* ]]; then\n'
                    '  echo "🎉 No orange-badge accounts remaining in scope!"\n'
                    "fi\n"
                    "exit 0\n"
                )
            os.chmod(fake_py, os.stat(fake_py).st_mode | stat.S_IXUSR)
            with open(os.path.join(tmpdir, "scripts", "classify_full_fetched.py"), "w", encoding="utf-8") as f:
                f.write("# stub\n")
            with open(os.path.join(tmpdir, "scripts", "auto_full_fetch.py"), "w", encoding="utf-8") as f:
                f.write("# stub\n")
            with open(os.path.join(tmpdir, "scripts", "sync_x_following.py"), "w", encoding="utf-8") as f:
                f.write("# stub\n")

            # 1. 残オレンジあり: Step 0 (--priority-mode) + Step 2 (--slot 1) のみ実行、Step 1/auto_full_fetch/following/sort はスキップ
            res = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "x",
                    "--max-cycles",
                    "1",
                    "--orange-priority",
                    "--orange-max-child-gists",
                    "80",
                    "--auto-full-fetch",
                    "10",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines = [line.strip() for line in f if line.strip()]
            clf_lines = [ln for ln in lines if "classify_full_fetched.py" in ln]
            self.assertEqual(len(clf_lines), 1, msg=lines)
            self.assertIn("--priority-mode", clf_lines[0])
            self.assertFalse(any(ln.startswith("run_expand_timeline_local.sh:") for ln in lines), msg=lines)
            sched_lines = [ln for ln in lines if ln.startswith("run_scheduled_fetch_local.sh:")]
            self.assertEqual(len(sched_lines), 1, msg=lines)
            self.assertIn("--slot 1", sched_lines[0])
            self.assertFalse(any("auto_full_fetch.py" in ln for ln in lines), msg=lines)
            self.assertFalse(any("sync_x_following.py" in ln for ln in lines), msg=lines)
            self.assertFalse(any(ln.startswith("run_sort_master_local.sh:") for ln in lines), msg=lines)

            # 2. オレンジ 0 件: Step 1 + 通常 Step 2（--slot 1 強制なし）+ auto_full_fetch + following + sort へ自動移行
            open(log_path, "w").close()
            env_zero = dict(os.environ, FAKE_NO_ORANGE="1")
            res2 = subprocess.run(
                [
                    "bash",
                    script_path,
                    "--platform",
                    "x",
                    "--max-cycles",
                    "1",
                    "--orange-priority",
                    "--auto-full-fetch",
                    "10",
                ],
                capture_output=True,
                text=True,
                env=env_zero,
                timeout=10,
            )
            self.assertEqual(res2.returncode, 0, msg=res2.stderr)
            with open(log_path, "r", encoding="utf-8") as f:
                lines2 = [line.strip() for line in f if line.strip()]
            self.assertTrue(any(ln.startswith("run_expand_timeline_local.sh:") for ln in lines2), msg=lines2)
            sched_lines2 = [ln for ln in lines2 if ln.startswith("run_scheduled_fetch_local.sh:")]
            self.assertEqual(len(sched_lines2), 1)
            self.assertNotIn("--slot 1", sched_lines2[0])
            self.assertTrue(any("auto_full_fetch.py" in ln for ln in lines2), msg=lines2)
            self.assertTrue(any("sync_x_following.py" in ln for ln in lines2), msg=lines2)
            self.assertTrue(any(ln.startswith("run_sort_master_local.sh:") for ln in lines2), msg=lines2)


if __name__ == "__main__":
    unittest.main()
