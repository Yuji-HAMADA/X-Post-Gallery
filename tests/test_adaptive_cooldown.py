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
            ac.update_x_rate_limit_state(
                "UserOriginalsTimeline",
                limit=50,
                remaining=2,
                reset_ts=int(now + 120),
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
            self.assertEqual(wait, 125.0)
            self.assertIn("x_reset_wait", reason)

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
            # 直近 60 分に上限 80 件の Gist PATCH を記録（最古は 3500 秒前 -> 残り 100 秒で枠解放）
            ac.record_gist_edits(1, history_file=g_file, now_ts=now - 3500)
            ac.record_gist_edits(79, history_file=g_file, now_ts=now - 100)

            wait, reason = ac.compute_adaptive_account_cooldown(
                account_elapsed_sec=20.0,
                x_state_file=x_file,
                gist_history_file=g_file,
                gist_edit_limit_per_hour=80,
                now_ts=now,
                jitter_enabled=False,
            )
            self.assertAlmostEqual(wait, 102.0, places=0)
            self.assertIn("gist_budget_wait", reason)

    def test_gist_slowdown_threshold_cap_and_no_edit_skip(self):
        now = 1_700_000_000.0
        # 1. 65/80 (< 85% 閾値 68): 減速しない
        ts_65 = [now - 1800] * 64 + [now - 2]
        w1, m1, _ = ac.compute_gist_edit_cooldown(ts_65, account_elapsed_sec=10.0, now_ts=now)
        self.assertEqual(w1, 0.0)
        self.assertIsNone(m1)

        # 2. 72/80 (>= 85%) かつ直前アカウントで編集なし (最終編集 120s 前, 処理 10s): 減速スキップ
        ts_72_no_edit = [now - 1800] * 71 + [now - 120]
        w2, m2, r2 = ac.compute_gist_edit_cooldown(ts_72_no_edit, account_elapsed_sec=10.0, now_ts=now)
        self.assertEqual(w2, 0.0)
        self.assertIsNone(m2)
        self.assertIn("no edit this account", r2)

        # 3. 72/80 (>= 85%) かつ直前アカウントで編集あり: 減速するが上限 35s 以下に抑える
        ts_72_edited = [now - 1800] * 71 + [now - 2]
        w3, m3, _ = ac.compute_gist_edit_cooldown(ts_72_edited, account_elapsed_sec=10.0, now_ts=now)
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


if __name__ == "__main__":
    unittest.main()
