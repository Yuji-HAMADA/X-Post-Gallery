import os
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import append_to_gist as atg
import sort_master_gallery as smg


class TestPinnedThumbnail(unittest.TestCase):
    def test_convert_raw_tweets_preserves_is_pinned(self):
        raw = [
            {
                "tweet": {
                    "id_str": "1800000000000000001",
                    "full_text": "@sample_user: pinned post",
                    "created_at": "2024-06-01 10:00:00 JST",
                    "is_pinned": True,
                    "extended_entities": {
                        "media": [
                            {
                                "type": "photo",
                                "media_url_https": "https://pbs.twimg.com/media/pinned.jpg",
                                "expanded_url": "https://x.com/sample_user/status/1800000000000000001/photo/1",
                            }
                        ]
                    },
                }
            },
            {
                "tweet": {
                    "id_str": "1900000000000000002",
                    "full_text": "@sample_user: latest post",
                    "created_at": "2026-05-01 10:00:00 JST",
                    "is_pinned": False,
                    "extended_entities": {
                        "media": [
                            {
                                "type": "photo",
                                "media_url_https": "https://pbs.twimg.com/media/latest.jpg",
                                "expanded_url": "https://x.com/sample_user/status/1900000000000000002/photo/1",
                            }
                        ]
                    },
                }
            },
        ]
        converted = atg.convert_raw_tweets_to_gist_format(raw)
        self.assertEqual(len(converted), 2)
        self.assertTrue(converted[0].get("is_pinned"))
        self.assertNotIn("is_pinned", converted[1])

    def test_build_master_thumbnail_entry_uses_pinned_media_and_latest_created_at(self):
        tweets = [
            {
                "id_str": "1500000000000000001",  # 古い固定投稿（2022年頃）
                "full_text": "@sample_user: old pinned",
                "created_at": "2022-03-01 12:00:00 JST",
                "media_urls": ["https://pbs.twimg.com/media/pinned_old.jpg"],
                "is_pinned": True,
            },
            {
                "id_str": "1700000000000000002",  # 新しい固定投稿（複数ピン時はこちら優先）
                "full_text": "@sample_user: newer pinned",
                "created_at": "2024-01-15 12:00:00 JST",
                "media_urls": ["https://pbs.twimg.com/media/pinned_newer.jpg"],
                "is_pinned": True,
            },
            {
                "id_str": "1950000000000000003",  # 最新投稿（2026年）
                "full_text": "@sample_user: latest normal",
                "created_at": "2026-05-20 18:00:00 JST",
                "media_urls": ["https://pbs.twimg.com/media/latest.jpg"],
            },
        ]
        entry = atg.build_master_thumbnail_entry("sample_user", tweets)
        self.assertEqual(entry["id_str"], "1700000000000000002")
        self.assertEqual(entry["media_urls"], ["https://pbs.twimg.com/media/pinned_newer.jpg"])
        self.assertTrue(entry.get("is_pinned"))
        # 並び順用の created_at は最新投稿日時を維持すること
        self.assertEqual(entry["created_at"], "2026-05-20 18:00:00 JST")

        # get_tweet_sort_key はピン留めの古い Snowflake ID ではなく created_at を使うこと
        latest_key = atg.get_tweet_sort_key(tweets[2])
        entry_key = atg.get_tweet_sort_key(entry)
        smg_entry_key = smg.get_tweet_sort_key(entry)
        self.assertGreater(entry_key, atg.get_tweet_sort_key(tweets[1]))
        self.assertEqual(entry_key, smg_entry_key)
        # 2026年の時刻（ms）であること
        self.assertGreater(entry_key, 1_770_000_000_000)
        self.assertGreater(latest_key, 0)

    def test_build_master_thumbnail_entry_falls_back_to_latest_when_unpinned(self):
        tweets = [
            {
                "id_str": "1700000000000000001",
                "created_at": "2024-01-01 10:00:00 JST",
                "media_urls": ["https://pbs.twimg.com/media/old.jpg"],
            },
            {
                "id_str": "1950000000000000002",
                "created_at": "2026-05-20 18:00:00 JST",
                "media_urls": ["https://pbs.twimg.com/media/latest.jpg"],
            },
        ]
        entry = atg.build_master_thumbnail_entry("sample_user", tweets)
        self.assertEqual(entry["id_str"], "1950000000000000002")
        self.assertEqual(entry["media_urls"], ["https://pbs.twimg.com/media/latest.jpg"])
        self.assertNotIn("is_pinned", entry)

    def test_process_multi_user_append_syncs_pin_changes_with_zero_new_tweets(self):
        old_media_ts = 1_700_000_000_000
        master_data = {
            "user_screen_name": "master",
            "user_gists": {
                "sample_user": {
                    "gist_id": "child_1",
                    "priority_updated_at": 0,
                    "last_media_updated_at": old_media_ts,
                }
            },
            "tweets": [
                {
                    "id_str": "1950000000000000002",
                    "username": "sample_user",
                    "created_at": "2026-05-20 18:00:00 JST",
                    "media_urls": ["https://pbs.twimg.com/media/latest.jpg"],
                }
            ],
        }
        child_data = {
            "users": {
                "sample_user": {
                    "tweets": [
                        {
                            "id_str": "1950000000000000002",
                            "full_text": "@sample_user: latest",
                            "created_at": "2026-05-20 18:00:00 JST",
                            "media_urls": ["https://pbs.twimg.com/media/latest.jpg"],
                        },
                        {
                            "id_str": "1600000000000000001",
                            "full_text": "@sample_user: pinned",
                            "created_at": "2023-01-01 10:00:00 JST",
                            "media_urls": ["https://pbs.twimg.com/media/pinned.jpg"],
                        },
                    ]
                }
            }
        }
        cache = {"child_1": {"filename": "data.json", "data": child_data, "is_modified": False}}

        with patch("append_to_gist.subprocess.run") as mock_run:
            # 1. 新規投稿0件だが既存投稿 1600...001 がピン留めされたケース
            updated = atg.process_multi_user_append(
                master_data,
                new_tweets=[],
                initial_gist_cache=cache,
                observed_pinned_ids_by_user={"sample_user": {"1600000000000000001"}},
            )
            mock_run.assert_called_once()
            self.assertEqual(updated["tweets"][0]["id_str"], "1600000000000000001")
            self.assertEqual(
                updated["tweets"][0]["media_urls"],
                ["https://pbs.twimg.com/media/pinned.jpg"],
            )
            self.assertEqual(updated["tweets"][0]["created_at"], "2026-05-20 18:00:00 JST")
            self.assertTrue(updated["tweets"][0].get("is_pinned"))
            # ピン変更のみでは last_media_updated_at を進めないこと
            self.assertEqual(
                updated["user_gists"]["sample_user"]["last_media_updated_at"],
                old_media_ts,
            )

        with patch("append_to_gist.subprocess.run") as mock_run:
            # 2. ピン留めが解除されたケース -> 最新投稿サムネイルへ戻る
            cache2 = {
                "child_1": {
                    "filename": "data.json",
                    "data": cache["child_1"]["data"],
                    "is_modified": False,
                }
            }
            updated2 = atg.process_multi_user_append(
                updated,
                new_tweets=[],
                initial_gist_cache=cache2,
                observed_pinned_ids_by_user={"sample_user": set()},
            )
            mock_run.assert_called_once()
            self.assertEqual(updated2["tweets"][0]["id_str"], "1950000000000000002")
            self.assertEqual(
                updated2["tweets"][0]["media_urls"],
                ["https://pbs.twimg.com/media/latest.jpg"],
            )
            self.assertNotIn("is_pinned", updated2["tweets"][0])

    def test_sort_master_gallery_preserves_pinned_thumbnail_and_sorts_by_latest(self):
        master = {
            "user_gists": {
                "pinned_newer_poster": {"gist_id": "g1", "priority_updated_at": 0},
                "unpinned_older_poster": {"gist_id": "g2", "priority_updated_at": 0},
            },
            "tweets": [
                {
                    "id_str": "1500000000000000001",  # 古い固定ID
                    "username": "pinned_newer_poster",
                    "created_at": "2026-05-25 12:00:00 JST",  # 最新投稿は新しい
                    "media_urls": ["https://pbs.twimg.com/media/pinned.jpg"],
                    "is_pinned": True,
                },
                {
                    "id_str": "1900000000000000002",  # Snowflake は新しいが投稿日時は2025年
                    "username": "unpinned_older_poster",
                    "created_at": "2025-05-01 12:00:00 JST",
                    "media_urls": ["https://pbs.twimg.com/media/normal.jpg"],
                },
            ],
        }
        sorted_master, _, unpinned, _ = smg.sort_master_gallery(master, fetch_child=False)
        # pinned_newer_poster が先頭に並び、サムネイルと is_pinned も保持されること
        self.assertEqual(unpinned[0], "pinned_newer_poster")
        self.assertEqual(sorted_master["tweets"][0]["username"], "pinned_newer_poster")
        self.assertTrue(sorted_master["tweets"][0].get("is_pinned"))


if __name__ == "__main__":
    unittest.main()
