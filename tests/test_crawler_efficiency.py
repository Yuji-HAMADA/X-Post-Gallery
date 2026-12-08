import json
import os
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import append_to_gist as atg
import master_freshness as mf
import sort_master_gallery as smg


class TestCrawlerEfficiency(unittest.TestCase):
    @patch("append_to_gist.write_master_gist_safely")
    @patch("append_to_gist.write_fetch_result")
    @patch("append_to_gist.read_observed_pinned_ids")
    @patch("append_to_gist.parse_tweets_js")
    @patch("append_to_gist.run_extraction")
    @patch("append_to_gist.fetch_all_queue_users")
    @patch("append_to_gist.fetch_gist_data")
    @patch("append_to_gist.write_skip_ids_file")
    @patch("append_to_gist.parse_args")
    def test_zero_new_tweets_with_unchanged_pins_skips_master_refetch_and_write(
        self,
        mock_parse_args,
        mock_write_skip_ids,
        mock_fetch_gist,
        mock_fetch_queue,
        mock_run_extraction,
        mock_parse_tweets,
        mock_read_pins,
        mock_write_result,
        mock_write_master,
    ):
        """0件保存かつピン状態変化なしの場合、抽出後のMaster/Queue再フェッチやMaster更新を行わないこと"""
        args = MagicMock()
        args.gist_id = "master_1"
        args.user = "alice"
        args.from_scratch = False
        args.stop_on_existing = True
        args.promote_gist_id = None
        args.skip_extract = False
        args.skip_queue_check = False
        args.is_candidate = False
        args.mark_unavailable = False
        args.platform = "x"
        args.num = 100
        mock_parse_args.return_value = args
        mock_write_skip_ids.return_value = "/tmp/dummy_skip_eff.txt"

        master_data = {
            "user_screen_name": "master",
            "user_gists": {
                "alice": {"gist_id": "child_1", "priority_updated_at": 0},
            },
            "tweets": [
                {
                    "id_str": "100",
                    "username": "alice",
                    "created_at": "2026-05-01 10:00:00 JST",
                    "media_urls": ["https://example.com/100.jpg"],
                }
            ],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "100",
                            "full_text": "@alice: ok",
                            "created_at": "2026-05-01 10:00:00 JST",
                            "media_urls": ["https://example.com/100.jpg"],
                        }
                    ]
                }
            }
        }
        mock_fetch_gist.side_effect = [
            ("data.json", master_data),
            ("data.json", child_data),
        ]
        mock_fetch_queue.return_value = {"alice"}
        mock_parse_tweets.return_value = []
        mock_read_pins.return_value = set()

        with patch("os.unlink"), self.assertRaises(SystemExit) as cm:
            atg.main()

        self.assertEqual(cm.exception.code, 0)
        # 抽出前の Master + child の2回のみ（抽出後の Master 再フェッチなし）
        self.assertEqual(mock_fetch_gist.call_count, 2)
        # 抽出前の1回のみ（抽出後の Queue 再フェッチなし）
        self.assertEqual(mock_fetch_queue.call_count, 1)
        mock_write_master.assert_not_called()
        mock_write_result.assert_called_once_with("alice", 0, status="no_new_tweets")

    def test_pin_only_update_does_not_fabricate_last_media_updated_at(self):
        """0件保存のピン変更のみで、未設定の last_media_updated_at に現在時刻を捏造しないこと"""
        master_data = {
            "user_screen_name": "master",
            "user_gists": {
                "alice": {"gist_id": "child_1", "priority_updated_at": 0},
            },
            "tweets": [
                {
                    "id_str": "200",
                    "username": "alice",
                    "created_at": "2026-05-01 10:00:00 JST",
                    "media_urls": ["https://example.com/200.jpg"],
                }
            ],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "200",
                            "created_at": "2026-05-01 10:00:00 JST",
                            "media_urls": ["https://example.com/200.jpg"],
                        },
                        {
                            "id_str": "100",
                            "created_at": "2024-01-01 10:00:00 JST",
                            "media_urls": ["https://example.com/100.jpg"],
                        },
                    ]
                }
            }
        }
        cache = {"child_1": {"filename": "data.json", "data": child_data, "is_modified": False}}

        with patch("append_to_gist.subprocess.run"):
            result = atg.process_multi_user_append(
                master_data,
                new_tweets=[],
                initial_gist_cache=cache,
                observed_pinned_ids_by_user={"alice": {"100"}},
            )

        self.assertEqual(result["tweets"][0]["id_str"], "100")
        self.assertNotIn("last_media_updated_at", result["user_gists"]["alice"])

    def test_zero_tweets_no_pin_change_skips_legacy_master_thumb_rewrite(self):
        """0件保存・ピン変化なし・取得不可解除なしなら、旧形式サムネイル差分だけでMaster更新しないこと"""
        master_data = {
            "user_screen_name": "master",
            "user_gists": {
                "alice": {"gist_id": "child_1", "priority_updated_at": 0},
            },
            "tweets": [
                {
                    "id_str": "100",
                    "username": "alice",
                    "created_at": "2026-05-01 10:00:00 JST",
                    "media_urls": ["https://example.com/100_a.jpg", "https://example.com/100_b.jpg"],
                }
            ],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "100",
                            "created_at": "2026-05-01 10:00:00 JST",
                            "media_urls": ["https://example.com/100_a.jpg", "https://example.com/100_b.jpg"],
                        }
                    ]
                }
            }
        }
        cache = {"child_1": {"filename": "data.json", "data": child_data, "is_modified": False}}

        with patch("append_to_gist.subprocess.run") as mock_run:
            result = atg.process_multi_user_append(
                master_data,
                new_tweets=[],
                initial_gist_cache=cache,
                observed_pinned_ids_by_user={"alice": set()},
            )

        mock_run.assert_not_called()
        self.assertNotIn("last_media_updated_at", result["user_gists"]["alice"])
        self.assertEqual(len(result["tweets"][0]["media_urls"]), 2)

    @patch("sort_master_gallery.subprocess.run")
    @patch("sort_master_gallery.fetch_gist_json")
    def test_sort_master_gallery_skips_gist_edit_when_already_sorted(
        self, mock_fetch, mock_run
    ):
        """既にソート済みで差分がない場合、sort_master_gallery が gh gist edit を呼ばないこと"""
        already_sorted = {
            "user_screen_name": "master",
            "user_gists": {
                "newer": {"gist_id": "g1", "priority_updated_at": 0},
                "older": {"gist_id": "g2", "priority_updated_at": 0},
            },
            "tweets": [
                {
                    "id_str": "200",
                    "username": "newer",
                    "media_urls": ["https://example.com/200.jpg"],
                    "created_at": "2026-05-20 10:00:00 JST",
                },
                {
                    "id_str": "100",
                    "username": "older",
                    "media_urls": ["https://example.com/100.jpg"],
                    "created_at": "2026-05-10 10:00:00 JST",
                },
            ],
        }
        mock_fetch.return_value = ("data.json", already_sorted)

        with patch.object(sys, "argv", ["sort_master_gallery.py", "-g", "m1", "--no-fetch-child"]):
            smg.main()

        mock_run.assert_not_called()

    def test_master_freshness_dump_outputs_timestamps_and_unavailable_in_one_fetch(self):
        """master_freshness.py dump が1回の Master Gist 取得でタイムスタンプと unavailable 一覧を両方出力すること"""
        master_data = {
            "user_gists": {
                "ActiveUser": {"gist_id": "g1", "last_media_updated_at": 1700000000000},
                "DeadUser": {"gist_id": "g2", "is_unavailable": True},
                "AnotherDead": {"gist_id": "g3", "is_unavailable": True},
            },
            "tweets": [],
        }

        with tempfile.TemporaryDirectory() as tmpdir:
            ts_path = os.path.join(tmpdir, "ts.json")
            unavail_path = os.path.join(tmpdir, "unavail.txt")
            with patch("master_freshness.fetch_gist_data", return_value=("data.json", master_data)) as mock_fetch, \
                 patch.object(
                     sys,
                     "argv",
                     ["master_freshness.py", "dump", "-g", "m1", "-o", ts_path, "--unavailable-output", unavail_path],
                 ), \
                 self.assertRaises(SystemExit) as cm:
                mf.main()

            self.assertEqual(cm.exception.code, 0)
            mock_fetch.assert_called_once_with("m1")
            with open(ts_path, "r", encoding="utf-8") as f:
                ts_map = json.load(f)
            self.assertEqual(ts_map["activeuser"], 1700000000000)
            with open(unavail_path, "r", encoding="utf-8") as f:
                unavail_lines = [line.strip() for line in f if line.strip()]
            self.assertEqual(unavail_lines, ["anotherdead", "deaduser"])

    def test_detect_and_repair_master_child_drift_on_zero_new_tweets(self):
        """0件保存でも子GistとMaster Gistのズレ（古いサムネイル・last_media_updated_at）を自動修復すること"""
        old_tweet = {
            "id_str": "100",
            "username": "sample_user",
            "created_at": "2026-12-05 22:53:36 JST",
            "media_urls": ["https://img/old.jpg"],
        }
        new_tweet = {
            "id_str": "200",
            "username": "sample_user",
            "created_at": "2026-12-07 22:39:59 JST",
            "media_urls": ["https://img/new.jpg"],
        }
        old_ts_ms = int(atg.get_tweet_sort_key({"created_at": "2026-12-06 05:59:58 JST"}))
        new_ts_ms = int(atg.get_tweet_sort_key(new_tweet))

        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "sample_user": {
                    "gist_id": "child_1",
                    "priority_updated_at": 0,
                    "last_media_updated_at": old_ts_ms,
                }
            },
            "tweets": [old_tweet],
        }
        child_tweets = [new_tweet, old_tweet]

        # ズレ検知が True になること
        self.assertTrue(
            atg.detect_master_child_drift(master_data, "sample_user", child_tweets)
        )

        prefetched = {
            "child_1": {
                "filename": "data.json",
                "data": {"users": {"sample_user": {"tweets": child_tweets}}},
                "is_modified": False,
            }
        }
        with patch("append_to_gist.subprocess.run") as mock_run:
            result = atg.process_multi_user_append(
                master_data,
                [],
                initial_gist_cache=prefetched,
                observed_pinned_ids_by_user={"sample_user": None},
            )

        # 子 Gist は変更されないこと（無駄な PATCH なし）
        mock_run.assert_not_called()
        # Master Gist の代表サムネイルと last_media_updated_at が子 Gist の最新投稿時刻へ同期されること
        self.assertEqual(result["tweets"][0]["id_str"], "200")
        self.assertEqual(
            result["user_gists"]["sample_user"]["last_media_updated_at"],
            new_ts_ms,
        )
        # 修復後はズレ検知が False になること
        self.assertFalse(
            atg.detect_master_child_drift(result, "sample_user", child_tweets)
        )


if __name__ == "__main__":
    unittest.main()
