import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))

import sync_x_following as sxf


class TestSyncXFollowing(unittest.TestCase):
    def test_extract_following_handles_from_graphql(self):
        payload = {
            "data": {
                "user": {
                    "result": {
                        "timeline": {
                            "timeline": {
                                "instructions": [
                                    {
                                        "entries": [
                                            {
                                                "content": {
                                                    "itemContent": {
                                                        "user_results": {
                                                            "result": {
                                                                "__typename": "User",
                                                                "legacy": {"screen_name": "Alice_1"},
                                                            }
                                                        }
                                                    }
                                                }
                                            },
                                            {
                                                "content": {
                                                    "itemContent": {
                                                        "user_results": {
                                                            "result": {
                                                                "__typename": "User",
                                                                "core": {"screen_name": "Bob_2"},
                                                            }
                                                        }
                                                    }
                                                }
                                            },
                                            {
                                                "content": {
                                                    "itemContent": {
                                                        "user_results": {
                                                            "result": {
                                                                "__typename": "User",
                                                                "legacy": {"screen_name": "alice_1"},
                                                            }
                                                        }
                                                    }
                                                }
                                            },
                                        ]
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
        handles = sxf.extract_following_handles_from_graphql(payload)
        self.assertEqual(sorted(h.lower() for h in handles), ["alice_1", "bob_2"])

    def test_build_following_payload_dedups_and_sorts(self):
        payload = sxf.build_following_payload(
            ["@Zed", "alice", "ALICE", "home", "invalid/path", "bob_99"],
            updated_at="2026-12-04T14:00:00+09:00",
        )
        self.assertEqual(payload["following_users"], ["alice", "bob_99", "Zed"])
        self.assertEqual(payload["count"], 3)
        self.assertEqual(payload["updated_at"], "2026-12-04T14:00:00+09:00")

    def test_should_skip_by_interval(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            state_path = os.path.join(tmpdir, "state.json")
            # 初回はスキップしない
            skip, elapsed = sxf.should_skip_by_interval(state_path, 6.0, now_ts=100000.0)
            self.assertFalse(skip)
            self.assertIsNone(elapsed)

            # 2時間経過 -> 6時間未満なのでスキップ
            sxf.save_sync_state(state_path, 123, now_ts=100000.0)
            skip, elapsed = sxf.should_skip_by_interval(state_path, 6.0, now_ts=100000.0 + 2 * 3600)
            self.assertTrue(skip)
            self.assertAlmostEqual(elapsed, 2.0, places=2)

            # 7時間経過 -> 実行する
            skip, elapsed = sxf.should_skip_by_interval(state_path, 6.0, now_ts=100000.0 + 7 * 3600)
            self.assertFalse(skip)
            self.assertAlmostEqual(elapsed, 7.0, places=2)

    def test_extract_bottom_cursor_and_build_url(self):
        payload = {
            "entries": [
                {"entryId": "cursor-top-1", "content": {"cursorType": "Top", "value": "999|111"}},
                {"entryId": "cursor-bottom-2", "content": {"cursorType": "Bottom", "value": "12345|67890"}},
            ]
        }
        self.assertEqual(sxf.extract_bottom_cursor_from_graphql(payload), "12345|67890")

        end_payload = {
            "entries": [
                {"entryId": "cursor-bottom-3", "content": {"cursorType": "Bottom", "value": "0|67890"}},
            ]
        }
        self.assertIsNone(sxf.extract_bottom_cursor_from_graphql(end_payload))

        template = "https://x.com/i/api/graphql/abc/Following?variables=%7B%22userId%22%3A%221%22%2C%22count%22%3A20%7D&features=%7B%22a%22%3Atrue%7D"
        next_url = sxf.build_following_graphql_url(template, "12345|67890", count=50)
        self.assertIn("12345%7C67890", next_url)
        self.assertIn("%22count%22%3A50", next_url)
        self.assertIn("features=", next_url)

    def test_imports_without_requests_installed(self):
        """requests 未導入のクローラー専用 venv でも gist_media_utils / sync_x_following が import できること"""
        import importlib
        from unittest.mock import patch

        saved = {
            name: sys.modules.pop(name, None)
            for name in ("sync_x_following", "gist_media_utils", "requests", "requests.adapters")
        }
        try:
            with patch.dict(sys.modules, {"requests": None, "requests.adapters": None}):
                gmu_mod = importlib.import_module("gist_media_utils")
                sxf_mod = importlib.import_module("sync_x_following")
                self.assertTrue(callable(gmu_mod.load_env_defaults))
                self.assertTrue(callable(sxf_mod.build_following_payload))
        finally:
            for name in ("sync_x_following", "gist_media_utils", "requests", "requests.adapters"):
                sys.modules.pop(name, None)
                if saved[name] is not None:
                    sys.modules[name] = saved[name]


if __name__ == "__main__":
    unittest.main()
