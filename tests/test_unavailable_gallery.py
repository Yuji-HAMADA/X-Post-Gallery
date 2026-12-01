import os
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import append_to_gist as atg


class TestUnavailableGallery(unittest.TestCase):
    def test_mark_user_unavailable_sets_flag_and_writes_master(self):
        master = {
            "user_screen_name": "master",
            "user_gists": {
                "DeadUser": {"gist_id": "g1", "priority_updated_at": 0},
                "ActiveUser": {"gist_id": "g2", "priority_updated_at": 0},
            },
            "tweets": [],
        }
        with patch.object(atg, "fetch_gist_data", return_value=("data.json", master)), patch.object(
            atg, "write_master_gist_safely"
        ) as mock_write:
            ok = atg.mark_user_unavailable("master_1", "deaduser", platform="x")
            self.assertTrue(ok)
            mock_write.assert_called_once()
            written = mock_write.call_args[0][2]
            self.assertTrue(written["user_gists"]["DeadUser"].get("is_unavailable"))
            self.assertNotIn("is_unavailable", written["user_gists"]["ActiveUser"])

    def test_mark_user_unavailable_noop_when_already_marked_or_missing(self):
        master = {
            "user_screen_name": "master",
            "user_gists": {
                "DeadUser": {
                    "gist_id": "g1",
                    "priority_updated_at": 0,
                    "is_unavailable": True,
                }
            },
            "tweets": [],
        }
        with patch.object(atg, "fetch_gist_data", return_value=("data.json", master)), patch.object(
            atg, "write_master_gist_safely"
        ) as mock_write:
            self.assertTrue(atg.mark_user_unavailable("master_1", "DeadUser"))
            self.assertFalse(atg.mark_user_unavailable("master_1", "UnknownUser"))
            mock_write.assert_not_called()

    def test_process_multi_user_append_preserves_other_unavailable_and_clears_recovered(self):
        master = {
            "user_screen_name": "master",
            "user_gists": {
                "RecoveredUser": {
                    "gist_id": "g1",
                    "priority_updated_at": 0,
                    "is_unavailable": True,
                },
                "StillDeadUser": {
                    "gist_id": "g2",
                    "priority_updated_at": 0,
                    "is_unavailable": True,
                },
            },
            "tweets": [],
        }
        child_g1 = {"users": {"RecoveredUser": {"tweets": []}}}
        cache = {"g1": {"filename": "data.json", "data": child_g1, "is_modified": False}}
        new_tweets = [
            {
                "id_str": "1950000000000000001",
                "full_text": "@RecoveredUser: back online",
                "created_at": "2026-05-20 12:00:00 JST",
                "media_urls": ["https://pbs.twimg.com/media/back.jpg"],
            }
        ]
        with patch("append_to_gist.subprocess.run"):
            updated = atg.process_multi_user_append(
                master, new_tweets=new_tweets, initial_gist_cache=cache
            )
        # 取得成功したアカウントは自動で is_unavailable が解除されること
        self.assertNotIn("is_unavailable", updated["user_gists"]["RecoveredUser"])
        # 他のアカウントの is_unavailable は保持されること
        self.assertTrue(updated["user_gists"]["StillDeadUser"].get("is_unavailable"))


if __name__ == "__main__":
    unittest.main()
