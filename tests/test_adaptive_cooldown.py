import os
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))

import adaptive_cooldown as ac
import expand_timeline_candidates as etc


class TestAdaptiveCooldown(unittest.TestCase):
    def test_x_plenty_remaining_uses_min_cooldown(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            x_file = os.path.join(tmpdir, "x_state.json")
            g_file = os.path.join(tmpdir, "gist_hist.json")
            now = 1_700_000_000.0
            ac.update_x_rate_limit_state(
                "UserTweets",
                limit=150,
                remaining=120,
                reset_ts=int(now + 600),
                requests_used=1,
                state_file=x_file,
                now_ts=now,
            )
            wait, reason = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=22.0,
                fallback_cooldown=10.0,
                fallback_jitter=10.0,
                min_cooldown=1.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertEqual(wait, 1.0)
            self.assertIn("x_fast", reason)
            self.assertIn("120/150", reason)

    def test_x_low_remaining_slows_down_subtracting_elapsed(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            x_file = os.path.join(tmpdir, "x_state.json")
            g_file = os.path.join(tmpdir, "gist_hist.json")
            now = 1_700_000_000.0
            # limit=50, remaining=10 (<= 35% -> slowdown), reset in 280s, usable=10-3=7 -> target=40s
            ac.update_x_rate_limit_state(
                "UserTweets",
                limit=50,
                remaining=10,
                reset_ts=int(now + 280),
                requests_used=1,
                state_file=x_file,
                now_ts=now,
            )
            # 実処理に 23s かかっていれば残りの 17s だけ待機
            wait_slow_pc, reason = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=23.0,
                min_cooldown=1.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertAlmostEqual(wait_slow_pc, 17.0, places=1)
            self.assertIn("x_slowdown", reason)

            # 実処理に 45s かかっていれば target 40s を既に満たしているため min_cooldown=1.0s
            wait_very_slow, _ = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=45.0,
                min_cooldown=1.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertEqual(wait_very_slow, 1.0)

    def test_x_near_exhaustion_waits_until_reset(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            x_file = os.path.join(tmpdir, "x_state.json")
            g_file = os.path.join(tmpdir, "gist_hist.json")
            now = 1_700_000_000.0
            # リセットまで 40 秒 -> 40 + 5 = 45 秒待機
            ac.update_x_rate_limit_state(
                "UserOriginalsTimeline",
                limit=50,
                remaining=2,
                reset_ts=int(now + 40),
                state_file=x_file,
                now_ts=now,
            )
            wait, reason = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=20.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertEqual(wait, 45.0)
            self.assertIn("x_reset_wait", reason)

            # リセットまで 800 秒（13分超）でもクールダウン単発待機は 60 秒上限でキャップ
            ac.update_x_rate_limit_state(
                "UserOriginalsTimeline",
                limit=50,
                remaining=1,
                reset_ts=int(now + 800),
                state_file=x_file,
                now_ts=now,
            )
            wait_cap, reason_cap = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=20.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertEqual(wait_cap, ac.DEFAULT_X_COOLDOWN_MAX_RESET_WAIT_SECONDS)
            self.assertIn("x_reset_wait", reason_cap)

    def test_gist_edit_rolling_budget_paces_and_caps(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            x_file = os.path.join(tmpdir, "x_state.json")
            g_file = os.path.join(tmpdir, "gist_hist.json")
            now = 1_700_000_000.0
            ac.update_x_rate_limit_state(
                "UserTweets",
                limit=150,
                remaining=140,
                reset_ts=int(now + 800),
                state_file=x_file,
                now_ts=now,
            )
            # 直近 60 分に上限 90 件の Gist PATCH（最古 3580 秒前 -> 22 秒で枠解放、直前アカウントで編集あり）
            ac.record_gist_edits(1, history_file=g_file, now_ts=now - 3580)
            ac.record_gist_edits(88, history_file=g_file, now_ts=now - 100)
            ac.record_gist_edits(1, history_file=g_file, now_ts=now - 2)

            wait, reason = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=20.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                gist_edit_limit_per_hour=90,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertAlmostEqual(wait, 22.0, places=0)
            self.assertIn("gist_budget_wait", reason)

            # 最古が 2000 秒前（解放まで 1600 秒）でも 30 秒上限でキャップすること
            g_file_long = os.path.join(tmpdir, "gist_hist_long.json")
            ac.record_gist_edits(89, history_file=g_file_long, now_ts=now - 2000)
            ac.record_gist_edits(1, history_file=g_file_long, now_ts=now - 2)
            wait_cap, reason_cap = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=20.0,
                x_state_file=x_file,
                gist_history_file=g_file_long,
                gist_edit_limit_per_hour=90,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertEqual(wait_cap, ac.DEFAULT_GIST_BUDGET_MAX_WAIT_SECONDS)
            self.assertIn("gist_budget_wait", reason_cap)

            # 満タンでも直前アカウントが編集なし（0件新着）なら Gist 待機をスキップすること
            g_file_no_edit = os.path.join(tmpdir, "gist_hist_no_edit.json")
            ac.record_gist_edits(90, history_file=g_file_no_edit, now_ts=now - 200)
            wait_no_edit, reason_no_edit = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=10.0,
                x_state_file=x_file,
                gist_history_file=g_file_no_edit,
                gist_edit_limit_per_hour=90,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertEqual(wait_no_edit, 1.0)
            self.assertIn("no edit this account", reason_no_edit)

    def test_gist_slowdown_threshold_cap_and_no_edit_skip(self):
        now = 1_700_000_000.0
        # 1. 40/90 (< 50% 閾値 45): 減速しない
        ts_40 = [now - 1800] * 39 + [now - 2]
        w1, m1, _ = ac.compute_gist_edit_cooldown(ts_40, account_elapsed_sec=10.0, now_ts=now)
        self.assertEqual(w1, 0.0)
        self.assertIsNone(m1)

        # 2. 60/90 (>= 50%) かつ直前アカウントで編集なし (最終編集 120s 前, 処理 10s): 減速スキップ
        ts_60_no_edit = [now - 1800] * 59 + [now - 120]
        w2, m2, r2 = ac.compute_gist_edit_cooldown(ts_60_no_edit, account_elapsed_sec=10.0, now_ts=now)
        self.assertEqual(w2, 0.0)
        self.assertIsNone(m2)
        self.assertIn("no edit this account", r2)

        # 3. 60/90 (>= 50%) かつ直前アカウントで編集あり: 減速するが上限 45s 以下に抑える
        ts_60_edited = [now - 1800] * 59 + [now - 2]
        w3, m3, _ = ac.compute_gist_edit_cooldown(ts_60_edited, account_elapsed_sec=10.0, now_ts=now)
        self.assertEqual(m3, "gist_slowdown")
        self.assertGreater(w3, 0.0)
        self.assertLessEqual(w3, ac.DEFAULT_GIST_SLOWDOWN_MAX_COOLDOWN)

    def test_missing_headers_falls_back_to_configured_cooldown(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            x_file = os.path.join(tmpdir, "missing.json")
            g_file = os.path.join(tmpdir, "gist_hist.json")
            wait, reason = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=20.0,
                fallback_cooldown=8.0,
                fallback_jitter=0.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                jitter_enabled=False,
            )
            self.assertEqual(wait, 8.0)
            self.assertIn("fallback", reason)

    def test_expand_timeline_parse_args_accepts_adaptive_cooldown(self):
        with patch.object(sys, "argv", ["expand_timeline_candidates.py", "--adaptive-cooldown"]):
            args = etc.parse_args()
        self.assertTrue(args.adaptive_cooldown)

    def test_compute_x_429_wait_seconds_uses_exact_reset_header(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            x_file = os.path.join(tmpdir, "x_state.json")
            now = 2_000_000.0
            ac.update_x_rate_limit_state(
                "UserOriginalsTimeline",
                limit=50,
                remaining=0,
                reset_ts=int(now + 180),
                state_file=x_file,
                now_ts=now - 2.0,
            )
            wait, reason, from_header = ac.compute_x_429_wait_seconds(
                fallback_wait_sec=900,
                x_state_file=x_file,
                padding_sec=5.0,
                now_ts=now,
            )
            self.assertTrue(from_header)
            self.assertEqual(wait, 185)
            self.assertIn("UserOriginalsTimeline", reason)

            # リセット直後 (-5秒) は最小待機 (15秒)
            wait_min, _, from_h2 = ac.compute_x_429_wait_seconds(
                fallback_wait_sec=900,
                x_state_file=x_file,
                min_wait_sec=15.0,
                now_ts=now + 185.0,
            )
            self.assertTrue(from_h2)
            self.assertEqual(wait_min, 15)

            # fallback=0 は即 0 を返す
            wait_zero, _, from_h3 = ac.compute_x_429_wait_seconds(
                fallback_wait_sec=0,
                x_state_file=x_file,
                now_ts=now,
            )
            self.assertFalse(from_h3)
            self.assertEqual(wait_zero, 0)

    def test_compute_x_429_wait_seconds_falls_back_when_stale_or_missing(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            missing_file = os.path.join(tmpdir, "missing.json")
            wait, _, from_header = ac.compute_x_429_wait_seconds(
                fallback_wait_sec=900,
                x_state_file=missing_file,
                now_ts=2_000_000.0,
            )
            self.assertFalse(from_header)
            self.assertEqual(wait, 900)

    def test_compute_gist_budget_wait_seconds(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            g_file = os.path.join(tmpdir, "gist_hist.json")
            now = 2_000_000.0
            # 空き枠十分 (80/90 -> available=10 >= 5): 待機 0 秒
            ac.record_gist_edits(80, history_file=g_file, now_ts=now - 1000)
            wait0, avail0, used0 = ac.compute_gist_budget_wait_seconds(
                min_slots=5,
                limit_per_hour=90,
                history_file=g_file,
                now_ts=now,
            )
            self.assertEqual((wait0, avail0, used0), (0, 10, 80))

            # 93/90 (超過): 5枠確保するには古い方から 8 件 (93 - 85) が抜ける必要がある
            g_file2 = os.path.join(tmpdir, "gist_hist2.json")
            ac.record_gist_edits(5, history_file=g_file2, now_ts=now - 3550)   # 50s後に抜ける (0..4)
            ac.record_gist_edits(5, history_file=g_file2, now_ts=now - 3400)   # 200s後に抜ける (5..9; 8件目=idx 7)
            ac.record_gist_edits(83, history_file=g_file2, now_ts=now - 100)
            wait1, avail1, used1 = ac.compute_gist_budget_wait_seconds(
                min_slots=5,
                limit_per_hour=90,
                history_file=g_file2,
                padding_sec=3.0,
                now_ts=now,
            )
            self.assertEqual((wait1, avail1, used1), (203, 0, 93))


if __name__ == "__main__":
    unittest.main()
