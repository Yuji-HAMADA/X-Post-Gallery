import json
import os
import sys
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import refresh_media_urls as rmu


class TestRefreshMediaUrls(unittest.TestCase):
    def test_select_expired_tweets_tiktok_only_picks_expired(self):
        now = 1_700_000_000
        expired = {
            "id_str": "1",
            "media_urls": [f"https://p16.tiktokcdn.com/img.jpeg?x-expires={now - 100}"],
        }
        valid = {
            "id_str": "2",
            "media_urls": [f"https://p16.tiktokcdn.com/img.jpeg?x-expires={now + 86400}"],
        }
        picked = rmu.select_expired_tweets([expired, valid], "tiktok", force=False, now=now)
        self.assertEqual([t["id_str"] for t in picked], ["1"])

        forced = rmu.select_expired_tweets([expired, valid], "tiktok", force=True, now=now)
        self.assertEqual([t["id_str"] for t in forced], ["1", "2"])

    def test_select_expired_tweets_instagram_only_picks_expired(self):
        now = 1_700_000_000
        exp_hex = format(now - 60, "X")
        valid_hex = format(now + 200_000, "X")
        expired = {
            "id_str": "10",
            "media_urls": [f"https://scontent.cdninstagram.com/a.jpg?oe={exp_hex}"],
        }
        valid = {
            "id_str": "11",
            "media_urls": [f"https://scontent.cdninstagram.com/b.jpg?oe={valid_hex}"],
        }
        picked = rmu.select_expired_tweets([expired, valid], "instagram", force=False, now=now)
        self.assertEqual([t["id_str"] for t in picked], ["10"])

    def test_extract_item_struct_from_rehydration(self):
        payload = {
            "__DEFAULT_SCOPE__": {
                "webapp.video-detail": {
                    "statusCode": 0,
                    "itemInfo": {
                        "itemStruct": {"id": "77123", "desc": "hello"},
                    },
                }
            }
        }
        struct, code = rmu.extract_item_struct_from_rehydration(json.dumps(payload))
        self.assertEqual(code, 0)
        self.assertEqual(struct["id"], "77123")

        missing_struct, missing_code = rmu.extract_item_struct_from_rehydration(
            json.dumps({"__DEFAULT_SCOPE__": {"webapp.video-detail": {"statusCode": 10204}}})
        )
        self.assertIsNone(missing_struct)
        self.assertEqual(missing_code, 10204)

        bad_struct, bad_code = rmu.extract_item_struct_from_rehydration("not json")
        self.assertIsNone(bad_struct)
        self.assertIsNone(bad_code)

    def test_apply_refreshed_urls_updates_in_place_and_filters_deleted(self):
        existing = [
            {
                "id_str": "1",
                "full_text": "p1",
                "media_urls": ["https://p16.tiktokcdn.com/old1.jpg?x-expires=100"],
                "video_url": "https://v16.tiktokcdn.com/old1.mp4",
            },
            {
                "id_str": "2",
                "full_text": "p2",
                "media_urls": ["https://p16.tiktokcdn.com/old2.jpg?x-expires=100"],
            },
        ]
        refreshed = [
            {
                "id_str": "1",
                "full_text": "p1",
                "media_urls": ["https://p16.tiktokcdn.com/new1.jpg?x-expires=9999999999"],
                "video_url": "https://v16.tiktokcdn.com/new1.mp4",
            },
            {
                "id_str": "2",
                "full_text": "p2",
                "media_urls": ["https://p16.tiktokcdn.com/new2.jpg?x-expires=9999999999"],
            },
            {
                "id_str": "999",
                "full_text": "unknown",
                "media_urls": ["https://p16.tiktokcdn.com/new999.jpg"],
            },
        ]
        updated, changed = rmu.apply_refreshed_urls_to_tweets(
            existing, refreshed, deleted_ids=["2"]
        )
        self.assertEqual(changed, 1)
        self.assertEqual([t["id_str"] for t in updated], ["1"])
        self.assertEqual(
            updated[0]["media_urls"],
            ["https://p16.tiktokcdn.com/new1.jpg?x-expires=9999999999"],
        )
        self.assertEqual(updated[0]["video_url"], "https://v16.tiktokcdn.com/new1.mp4")

    def test_update_master_thumbnail_if_needed(self):
        master = {
            "tweets": [
                {
                    "id_str": "1",
                    "username": "sample_user",
                    "media_urls": ["https://p16.tiktokcdn.com/old.jpg?x-expires=100"],
                    "video_url": "https://v16.tiktokcdn.com/old.mp4",
                },
                {
                    "id_str": "2",
                    "username": "other_user",
                    "media_urls": ["https://p16.tiktokcdn.com/other.jpg?x-expires=100"],
                },
            ]
        }
        updated_user_tweets = [
            {
                "id_str": "1",
                "username": "sample_user",
                "media_urls": ["https://p16.tiktokcdn.com/new.jpg?x-expires=9999999999"],
                "video_url": "https://v16.tiktokcdn.com/new.mp4",
            }
        ]
        self.assertTrue(
            rmu.update_master_thumbnail_if_needed(master, "sample_user", updated_user_tweets)
        )
        self.assertEqual(
            master["tweets"][0]["media_urls"],
            ["https://p16.tiktokcdn.com/new.jpg?x-expires=9999999999"],
        )
        self.assertEqual(master["tweets"][0]["video_url"], "https://v16.tiktokcdn.com/new.mp4")
        self.assertFalse(
            rmu.update_master_thumbnail_if_needed(master, "sample_user", updated_user_tweets)
        )

    def test_main_skips_when_all_urls_valid(self):
        future_exp = 9_999_999_999
        master = {"user_gists": {"sample_user": {"gist_id": "child_1"}}}
        child = {
            "users": {
                "sample_user": {
                    "tweets": [
                        {
                            "id_str": "1",
                            "media_urls": [f"https://p16.tiktokcdn.com/a.jpg?x-expires={future_exp}"],
                        }
                    ]
                }
            }
        }
        with patch.object(
            rmu, "fetch_gist_data", side_effect=[("data.json", master), ("data.json", child)]
        ), patch.object(rmu, "fetch_refreshed_tiktok_posts") as mock_fetch:
            with self.assertRaises(SystemExit) as cm:
                rmu.main(["--platform", "tiktok", "-g", "master_1", "-u", "sample_user"])
            self.assertEqual(cm.exception.code, 0)
            mock_fetch.assert_not_called()

    def test_main_delegates_instagram_refresh_when_expired(self):
        master = {"user_gists": {"ig_user": {"gist_id": "child_ig"}}}
        child = {
            "users": {
                "ig_user": {
                    "tweets": [
                        {
                            "id_str": "10",
                            "media_urls": ["https://scontent.cdninstagram.com/a.jpg?oe=100"],
                        }
                    ]
                }
            }
        }
        with patch.object(
            rmu, "fetch_gist_data", side_effect=[("data.json", master), ("data.json", child)]
        ), patch.object(rmu, "refresh_instagram_user", return_value=0) as mock_ig:
            with self.assertRaises(SystemExit) as cm:
                rmu.main(["--platform", "instagram", "-g", "master_ig", "-u", "ig_user"])
            self.assertEqual(cm.exception.code, 0)
            mock_ig.assert_called_once_with("master_ig", "ig_user", 1)

    def test_persist_skips_master_update_if_user_deleted_during_refresh(self):
        fresh_child = {
            "users": {
                "sample_user": {
                    "tweets": [
                        {
                            "id_str": "1",
                            "media_urls": ["https://p16.tiktokcdn.com/old.jpg?x-expires=100"],
                        }
                    ]
                }
            }
        }
        fresh_master_without_user = {"user_gists": {}, "tweets": []}
        refreshed = [
            {
                "id_str": "1",
                "media_urls": ["https://p16.tiktokcdn.com/new.jpg?x-expires=9999999999"],
            }
        ]
        with patch.object(
            rmu,
            "fetch_gist_data",
            side_effect=[("data.json", fresh_child), ("data.json", fresh_master_without_user)],
        ), patch.object(rmu, "_edit_gist_json") as mock_edit, patch.object(
            rmu, "write_master_gist_safely"
        ) as mock_master_write:
            changed = rmu.persist_refreshed_tiktok_urls(
                "master_1", "child_1", "sample_user", refreshed
            )
            self.assertEqual(changed, 1)
            mock_edit.assert_called_once()
            mock_master_write.assert_not_called()


if __name__ == "__main__":
    unittest.main()
