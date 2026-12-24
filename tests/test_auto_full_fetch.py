import os
import sys
import unittest
from types import SimpleNamespace

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))
import auto_full_fetch as aff


class TestAutoFullFetch(unittest.TestCase):
    def _sample_master_and_fav(self):
        master_data = {
            "user_gists": {
                "pin_old": {
                    "gist_id": "g1",
                    "priority_updated_at": 100,
                    "last_media_updated_at": 1000,
                    "post_count": 500,
                },
                "pin_new": {
                    "gist_id": "g2",
                    "priority_updated_at": 50,
                    "last_media_updated_at": 5000,
                    "post_count": 200,
                },
                "fav_new": {
                    "gist_id": "g3",
                    # 非ピン留めでも Master Gist 上 priority_updated_at > 0 が入るケースを再現
                    "priority_updated_at": 999999,
                    "last_media_updated_at": 9000,
                    "post_count": 300,
                },
                "fav_old": {
                    "gist_id": "g4",
                    "priority_updated_at": 0,
                    "last_media_updated_at": 2000,
                    "post_count": 50,
                },
                "usr_newest": {
                    "gist_id": "g5",
                    "priority_updated_at": 0,
                    "last_media_updated_at": 9999,
                    "post_count": 10,
                },
                # 除外対象: オレンジ / グリーン / Candidate / Unavailable
                "orange_pin": {
                    "gist_id": "g6",
                    "full_fetched": True,
                    "last_media_updated_at": 99999,
                },
                "green_pin": {
                    "gist_id": "g7",
                    "full_fetched": True,
                    "full_classified": True,
                    "last_media_updated_at": 99999,
                },
                "cand_user": {
                    "gist_id": "g8",
                    "is_candidate": True,
                    "last_media_updated_at": 99999,
                },
                "dead_user": {
                    "gist_id": "g9",
                    "is_unavailable": True,
                    "last_media_updated_at": 99999,
                },
            },
            "tweets": [],
        }
        fav_data = {
            "favorite_users": ["pin_old", "pin_new", "fav_new", "fav_old", "orange_pin", "green_pin"],
            "pinned_users": ["pin_old", "pin_new", "orange_pin", "green_pin"],
        }
        return master_data, fav_data

    def test_select_unbadged_priority_order_group_then_latest_post_and_resume_first(self):
        master_data, fav_data = self._sample_master_and_fav()

        # scope=favorites, order=priority: Pinned(最新順) -> Favorites(最新順)、Users は除外
        sel = aff.select_unbadged_accounts(
            master_data,
            fav_data,
            scope="favorites",
            order="priority",
            limit=10,
            has_resume_fn=lambda _u: False,
        )
        self.assertEqual(sel, ["pin_new", "pin_old", "fav_new", "fav_old"])

        # 再開チェックポイントを持つ fav_old は最優先で先頭になること
        sel_resume = aff.select_unbadged_accounts(
            master_data,
            fav_data,
            scope="favorites",
            order="priority",
            limit=10,
            has_resume_fn=lambda u: u == "fav_old",
        )
        self.assertEqual(sel_resume[0], "fav_old")
        self.assertEqual(sel_resume[1:], ["pin_new", "pin_old", "fav_new"])

        # scope=pinned のみ + limit=1
        self.assertEqual(
            aff.select_unbadged_accounts(
                master_data,
                fav_data,
                scope="pinned",
                order="priority",
                limit=1,
                has_resume_fn=lambda _u: False,
            ),
            ["pin_new"],
        )

        # scope=all で Users も末尾に含まれる
        self.assertEqual(
            aff.select_unbadged_accounts(
                master_data,
                fav_data,
                scope="all",
                order="priority",
                limit=10,
                has_resume_fn=lambda _u: False,
            ),
            ["pin_new", "pin_old", "fav_new", "fav_old", "usr_newest"],
        )

        # order=lightest: グループ内で件数昇順
        self.assertEqual(
            aff.select_unbadged_accounts(
                master_data,
                fav_data,
                scope="favorites",
                order="lightest",
                limit=10,
                has_resume_fn=lambda _u: False,
            ),
            ["pin_new", "pin_old", "fav_old", "fav_new"],
        )

        # order=recent: グループ横断で最新ポスト順
        self.assertEqual(
            aff.select_unbadged_accounts(
                master_data,
                fav_data,
                scope="all",
                order="recent",
                limit=10,
                has_resume_fn=lambda _u: False,
            ),
            ["usr_newest", "fav_new", "pin_new", "fav_old", "pin_old"],
        )

    def test_select_unbadged_prioritizes_actual_tweet_created_at_over_crawl_updated_at(self):
        # 実投稿日時が新しいアカウントが、直近クロール時刻(last_media_updated_at)だけ新しいアカウントより優先されること
        master_data = {
            "user_gists": {
                "recently_crawled_older_post": {
                    "gist_id": "g1",
                    "last_media_updated_at": 1798077350000,  # 2026-12-24 10:55:50 JST
                },
                "newer_post_earlier_crawl": {
                    "gist_id": "g2",
                    "last_media_updated_at": 1798075821000,  # 2026-12-24 10:30:21 JST
                },
                "fallback_without_master_tweet": {
                    "gist_id": "g3",
                    "last_media_updated_at": 1700000000000,
                },
            },
            "tweets": [
                {
                    "id_str": "1001",
                    "username": "recently_crawled_older_post",
                    "created_at": "2026-12-24 08:52:41 JST",
                },
                {
                    "id_str": "1002",
                    "username": "newer_post_earlier_crawl",
                    "created_at": "2026-12-24 10:07:26 JST",
                },
            ],
        }
        fav_data = {
            "favorite_users": [
                "recently_crawled_older_post",
                "newer_post_earlier_crawl",
                "fallback_without_master_tweet",
            ],
            "pinned_users": [],
        }

        sel = aff.select_unbadged_accounts(
            master_data,
            fav_data,
            scope="favorites",
            order="priority",
            limit=10,
            has_resume_fn=lambda _u: False,
        )
        self.assertEqual(
            sel,
            [
                "newer_post_earlier_crawl",
                "recently_crawled_older_post",
                "fallback_without_master_tweet",
            ],
        )

    def test_run_auto_full_fetch_defers_immediately_on_exit_42_without_sleeping(self):
        cmds = []
        sleeps = []

        def fake_run(cmd):
            cmds.append(cmd)
            if "u2" in cmd:
                return SimpleNamespace(returncode=42)
            return SimpleNamespace(returncode=0)

        rc, completed, deferred_429 = aff.run_auto_full_fetch(
            "master_1",
            ["u1", "u2", "u3"],
            classify_and_prune=True,
            account_cooldown=1.0,
            account_cooldown_jitter=0.0,
            run_cmd_fn=fake_run,
            sleep_fn=lambda s: sleeps.append(s),
        )
        # u1 成功 -> u2 で exit 42 -> u3 は実行せず待機もせず exit 0 で次サイクルへ持ち越し
        self.assertEqual(rc, 0)
        self.assertEqual(completed, 1)
        self.assertTrue(deferred_429)
        self.assertEqual(len(cmds), 2)
        self.assertIn("--classify-and-prune", cmds[0])
        self.assertIn("--fetch-all", cmds[0])
        self.assertEqual(len(sleeps), 1)  # u1->u2 の間のみ。u2 の 429 後は待機ゼロ

    def test_run_auto_full_fetch_marks_unavailable_on_44_and_propagates_41_45(self):
        cmds = []

        def fake_run(cmd):
            cmds.append(cmd)
            if "dead_u" in cmd and "--mark-unavailable" not in cmd:
                return SimpleNamespace(returncode=44)
            if "auth_u" in cmd:
                return SimpleNamespace(returncode=41)
            return SimpleNamespace(returncode=0)

        rc, completed, deferred_429 = aff.run_auto_full_fetch(
            "master_1",
            ["dead_u", "auth_u", "never_reached"],
            classify_and_prune=False,
            account_cooldown=0.0,
            account_cooldown_jitter=0.0,
            run_cmd_fn=fake_run,
            sleep_fn=lambda _s: None,
        )
        self.assertEqual(rc, 41)
        self.assertEqual(completed, 0)
        self.assertFalse(deferred_429)
        self.assertTrue(any("--mark-unavailable" in c and "dead_u" in c for c in cmds))
        self.assertFalse(any("never_reached" in c for c in cmds))


if __name__ == "__main__":
    unittest.main()
