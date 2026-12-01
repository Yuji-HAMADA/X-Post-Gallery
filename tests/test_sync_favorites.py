import unittest
from unittest.mock import patch, MagicMock
import sys
import os
import json

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))

import sync_favorites

class TestSyncFavorites(unittest.TestCase):
    @patch("sync_favorites.update_gist_json")
    @patch("sync_favorites.get_gist_json")
    def test_sync_removes_unfavorited_and_adds_new(self, mock_get_gist, mock_update_gist):
        """お気に入り解除されたユーザーが除外され、新規お気に入りが追加されること"""
        mock_get_gist.side_effect = lambda gist_id, filename: (
            {"favorite_users": ["Alice", "Bob", "Charlie"]}
            if filename == "favorites.json"
            else {
                "default_count": 500,
                "users": [
                    {"user": "Alice", "done": True, "skip_count": 1},
                    {"user": "RemovedFavUser", "done": True, "skip_count": 2}, # 解除済み
                    {"user": "PendingUser", "done": False}, # アプリからの未処理リクエスト
                ]
            }
        )
        mock_update_gist.return_value = True

        ok = sync_favorites.sync_favorites_to_queue("dummy_fav", "dummy_q0", dry_run=False)
        self.assertTrue(ok)
        
        self.assertTrue(mock_update_gist.called)
        call_args = mock_update_gist.call_args[0]
        updated_data = call_args[2]
        updated_users = updated_data["users"]
        user_names = [u["user"] for u in updated_users]

        # Alice: 既存お気に入り（維持、状態保持）
        self.assertIn("Alice", user_names)
        alice_entry = next(u for u in updated_users if u["user"] == "Alice")
        self.assertEqual(alice_entry["skip_count"], 1)

        # RemovedFavUser: お気に入り解除済み（除外）
        self.assertNotIn("RemovedFavUser", user_names)

        # PendingUser: 未処理（done: false）のアプリリクエスト（保護）
        self.assertIn("PendingUser", user_names)

        # Bob, Charlie: 新規お気に入り（追加）
        self.assertIn("Bob", user_names)
        self.assertIn("Charlie", user_names)

    @patch("sync_favorites.update_gist_json")
    @patch("sync_favorites.get_gist_json")
    def test_remove_user_from_favorites_updates_gist_and_cleans_adaptive_state(
        self, mock_get_gist, mock_update_gist
    ):
        """長期無更新ユーザーを favorites.json から大文字小文字不問で削除し adaptive_skip_state も掃除すること"""
        import tempfile

        mock_get_gist.return_value = {"favorite_users": ["Alice", "StaleUser", "Bob"]}
        mock_update_gist.return_value = True

        with tempfile.TemporaryDirectory() as tmpdir:
            state_path = os.path.join(tmpdir, "adaptive_skip_state.json")
            with open(state_path, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "version": 1,
                        "users": {
                            "staleuser": {"user": "StaleUser", "skip_count": 3, "skip_remaining": 0},
                            "alice": {"user": "Alice", "skip_count": 0, "skip_remaining": 0},
                        },
                    },
                    f,
                )

            ok = sync_favorites.remove_user_from_favorites(
                "dummy_fav", "staleuser", state_path=state_path
            )
            self.assertTrue(ok)
            mock_update_gist.assert_called_once()
            saved_data = mock_update_gist.call_args[0][2]
            self.assertEqual(saved_data["favorite_users"], ["Alice", "Bob"])
            self.assertEqual(saved_data["auto_unfavorited_users"], ["StaleUser"])

            with open(state_path, "r", encoding="utf-8") as f:
                cleaned_state = json.load(f)
            self.assertNotIn("staleuser", cleaned_state["users"])
            self.assertIn("alice", cleaned_state["users"])

    @patch("sync_favorites.update_gist_json")
    @patch("sync_favorites.get_gist_json")
    def test_remove_user_from_favorites_dedupes_auto_unfavorited_users(
        self, mock_get_gist, mock_update_gist
    ):
        """既に auto_unfavorited_users に含まれる場合は重複登録せずスキップすること"""
        mock_get_gist.return_value = {
            "favorite_users": ["Alice"],
            "auto_unfavorited_users": ["StaleUser"],
        }
        ok = sync_favorites.remove_user_from_favorites("dummy_fav", "staleuser")
        self.assertTrue(ok)
        mock_update_gist.assert_not_called()

if __name__ == "__main__":
    unittest.main()
