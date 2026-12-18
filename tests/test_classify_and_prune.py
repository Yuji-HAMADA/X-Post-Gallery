import os
import sys
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))

try:
    import numpy as np
except ImportError:
    np = None

import append_to_gist
import classify_media


class _FakeClassifier:
    def __init__(self, cat_by_marker):
        self.cat_by_marker = cat_by_marker
        self.calls = 0

    def classify_batch(self, pixel_batch):
        self.calls += 1
        out = []
        for row in pixel_batch:
            marker = int(round(float(row[0, 0, 0])))
            cat = self.cat_by_marker.get(marker, "other")
            out.append({"cat": cat, "margin": 0.05, "scores": {cat: 0.9}})
        return out


class TestClassifyAndPrune(unittest.TestCase):
    def test_classify_and_prune_user_tweets_prunes_other_including_video_and_tags_kept(self):
        if np is None:
            self.skipTest("numpy not installed")

        marker_by_id = {"101": 1, "102": 2, "103": 3, "104": 4}
        clf = _FakeClassifier({1: "real", 2: "other", 3: "anime", 4: "other"})

        def fake_download(_sess, tid, _url):
            m = marker_by_id[tid]
            arr = np.full((3, 2, 2), float(m), dtype=np.float32)
            return tid, arr, None

        tweets = [
            {"id_str": "101", "media_urls": ["https://img/101.jpg"]},
            {"id_str": "102", "media_urls": ["https://img/102.jpg"], "video_url": "https://vid/102.mp4"},
            {"id_str": "103", "media_urls": ["https://img/103.jpg"]},
            {"id_str": "104", "media_urls": ["https://img/104.jpg"]},
        ]

        res = classify_media.classify_and_prune_user_tweets(
            tweets,
            username="alice",
            target_ids=None,
            classifier=clf,
            download_fn=fake_download,
            cache_dict={},
            batch_size=4,
            workers=1,
        )

        self.assertFalse(res["kept_all_to_avoid_empty"])
        self.assertEqual([t["id_str"] for t in res["kept_tweets"]], ["101", "103"])
        self.assertEqual(res["kept_tweets"][0]["cat"], "real")
        self.assertEqual(res["kept_tweets"][1]["cat"], "anime")
        self.assertEqual(res["pruned_ids"], ["102", "104"])
        self.assertIn("real", res["cats"])

    def test_classify_and_prune_keeps_all_when_all_posts_are_other(self):
        if np is None:
            self.skipTest("numpy not installed")

        clf = _FakeClassifier({1: "other", 2: "other"})

        def fake_download(_sess, tid, _url):
            m = 1 if tid == "201" else 2
            return tid, np.full((3, 2, 2), float(m), dtype=np.float32), None

        tweets = [
            {"id_str": "201", "media_urls": ["https://img/201.jpg"]},
            {"id_str": "202", "media_urls": ["https://img/202.jpg"]},
        ]

        res = classify_media.classify_and_prune_user_tweets(
            tweets,
            username="all_other_user",
            target_ids=None,
            classifier=clf,
            download_fn=fake_download,
            cache_dict={},
            batch_size=4,
            workers=1,
        )

        self.assertTrue(res["kept_all_to_avoid_empty"])
        self.assertEqual(res["pruned_ids"], [])
        self.assertEqual([t["id_str"] for t in res["kept_tweets"]], ["201", "202"])

    def test_classify_and_prune_scoped_to_target_ids_leaves_existing_untouched(self):
        cache = {
            "301": {"cat": "other", "margin": 0.05},
            "302": {"cat": "real", "margin": 0.05},
            "303": {"cat": "other", "margin": 0.05},
        }
        tweets = [
            {"id_str": "301", "media_urls": ["https://img/301.jpg"]},
            {"id_str": "302", "media_urls": ["https://img/302.jpg"]},
            {"id_str": "303", "media_urls": ["https://img/303.jpg"], "cat": "other"},
        ]

        res = classify_media.classify_and_prune_user_tweets(
            tweets,
            username="scoped_user",
            target_ids=["301", "302"],
            cache_dict=cache,
        )

        # target_ids に含まれる 301 のみ削除され、範囲外の既存 303 は保持される
        self.assertEqual([t["id_str"] for t in res["kept_tweets"]], ["302", "303"])
        self.assertEqual(res["pruned_ids"], ["301"])

    def test_process_multi_user_append_fetch_all_classifies_existing_and_sets_full_classified(self):
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "priority_updated_at": 100,
                    "media_count": 2,
                    "post_count": 2,
                }
            },
            "tweets": [
                {
                    "id_str": "2000000000000000002",
                    "username": "alice",
                    "media_urls": ["https://img/2.jpg"],
                }
            ],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "2000000000000000002",
                            "created_at": "2026-12-10 10:00:00 JST",
                            "media_urls": ["https://img/2.jpg"],
                        },
                        {
                            "id_str": "2000000000000000001",
                            "created_at": "2026-12-09 10:00:00 JST",
                            "media_urls": ["https://img/1.jpg"],
                        },
                    ]
                }
            }
        }
        gist_cache = {"g_alice": {"filename": "data.json", "data": child_data, "is_modified": False}}

        def fake_classify(tweets, *, username="", target_ids=None, platform="x"):
            self.assertIsNone(target_ids)
            return {
                "kept_tweets": [dict(tweets[0], cat="anime")],
                "pruned_ids": ["2000000000000000001"],
                "classified_count": 2,
                "cats": ["anime"],
                "cat_thumbs": {"anime": "https://img/2.jpg"},
                "kept_all_to_avoid_empty": False,
                "modified": True,
            }

        with patch("append_to_gist.flush_child_gist_updates") as mock_flush:
            res = append_to_gist.process_multi_user_append(
                master_data,
                [],
                initial_gist_cache=gist_cache,
                classify_and_prune=True,
                fetch_all=True,
                force_users={"alice"},
                classify_fn=fake_classify,
            )

        mock_flush.assert_called_once()
        updated_child = mock_flush.call_args[0][0]["g_alice"]["data"]
        self.assertEqual(len(updated_child["users"]["alice"]["tweets"]), 1)
        self.assertEqual(updated_child["deleted_ids"], ["2000000000000000001"])
        alice_entry = res["user_gists"]["alice"]
        self.assertTrue(alice_entry.get("full_classified"))
        self.assertEqual(alice_entry.get("post_count"), 1)
        self.assertEqual(alice_entry.get("cats"), ["anime"])

    def test_full_classified_cleared_on_unclassified_append_and_kept_on_classified_append(self):
        base_master = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "priority_updated_at": 100,
                    "full_classified": True,
                    "cats": ["real"],
                }
            },
            "tweets": [],
        }
        base_child = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "2000000000000000001",
                            "created_at": "2026-12-09 10:00:00 JST",
                            "media_urls": ["https://img/1.jpg"],
                            "cat": "real",
                        }
                    ]
                }
            }
        }
        incoming = [
            {
                "id_str": "2000000000000000002",
                "username": "alice",
                "created_at": "2026-12-10 10:00:00 JST",
                "media_urls": ["https://img/2.jpg"],
            }
        ]

        # 1. 未分類追記（classify_and_prune=False）では full_classified が外れること
        import copy
        with patch("append_to_gist.flush_child_gist_updates"):
            res_unclassified = append_to_gist.process_multi_user_append(
                copy.deepcopy(base_master),
                copy.deepcopy(incoming),
                initial_gist_cache={"g_alice": {"filename": "data.json", "data": copy.deepcopy(base_child), "is_modified": False}},
                classify_and_prune=False,
            )
        self.assertNotIn("full_classified", res_unclassified["user_gists"]["alice"])

        # 2. 分類付き追記（classify_and_prune=True）では full_classified が維持されること
        def fake_classify(tweets, *, username="", target_ids=None, platform="x"):
            self.assertEqual(target_ids, ["2000000000000000002"])
            return {
                "kept_tweets": [dict(t, cat="real") for t in tweets],
                "pruned_ids": [],
                "classified_count": 1,
                "cats": ["real"],
                "cat_thumbs": {"real": "https://img/2.jpg"},
                "kept_all_to_avoid_empty": False,
                "modified": True,
            }

        with patch("append_to_gist.flush_child_gist_updates"):
            res_classified = append_to_gist.process_multi_user_append(
                copy.deepcopy(base_master),
                copy.deepcopy(incoming),
                initial_gist_cache={"g_alice": {"filename": "data.json", "data": copy.deepcopy(base_child), "is_modified": False}},
                classify_and_prune=True,
                classify_fn=fake_classify,
            )
        self.assertTrue(res_classified["user_gists"]["alice"].get("full_classified"))

    def test_candidate_account_is_excluded_from_classify_and_prune(self):
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "cand_user": {
                    "gist_id": "g_cand",
                    "priority_updated_at": 100,
                    "is_candidate": True,
                }
            },
            "tweets": [],
        }
        child_data = {"users": {"cand_user": {"tweets": []}}}
        incoming = [
            {
                "id_str": "2000000000000000010",
                "username": "cand_user",
                "created_at": "2026-12-10 10:00:00 JST",
                "media_urls": ["https://img/10.jpg"],
            }
        ]
        mock_classify = MagicMock()

        with patch("append_to_gist.flush_child_gist_updates"):
            res = append_to_gist.process_multi_user_append(
                master_data,
                incoming,
                initial_gist_cache={"g_cand": {"filename": "data.json", "data": child_data, "is_modified": False}},
                classify_and_prune=True,
                fetch_all=True,
                classify_fn=mock_classify,
            )

        mock_classify.assert_not_called()
        self.assertNotIn("full_classified", res["user_gists"]["cand_user"])

    def test_parse_args_accepts_classify_and_prune(self):
        with patch.object(
            sys,
            "argv",
            ["append_to_gist.py", "-g", "master_1", "-u", "alice", "--classify-and-prune"],
        ):
            args = append_to_gist.parse_args()
        self.assertTrue(args.classify_and_prune)

    def test_missing_classifier_dependency_falls_back_and_saves_tweets(self):
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "priority_updated_at": 100,
                    "full_classified": True,
                }
            },
            "tweets": [],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "1000000000000000001",
                            "username": "alice",
                            "created_at": "2026-12-01 10:00:00 JST",
                            "media_urls": ["https://img/1.jpg"],
                            "cat": "real",
                        }
                    ]
                }
            }
        }
        incoming = [
            {
                "id_str": "2000000000000000002",
                "username": "alice",
                "created_at": "2026-12-10 10:00:00 JST",
                "media_urls": ["https://img/2.jpg"],
            }
        ]
        cache = {"g_alice": {"filename": "data.json", "data": child_data, "is_modified": False}}

        def broken_classify(*_args, **_kwargs):
            raise ModuleNotFoundError("No module named 'numpy'")

        with patch("append_to_gist.flush_child_gist_updates"):
            res = append_to_gist.process_multi_user_append(
                master_data,
                incoming,
                initial_gist_cache=cache,
                classify_and_prune=True,
                fetch_all=True,
                classify_fn=broken_classify,
            )

        saved_ids = [t["id_str"] for t in cache["g_alice"]["data"]["users"]["alice"]["tweets"]]
        self.assertEqual(saved_ids, ["2000000000000000002", "1000000000000000001"])
        # 分類スキップ時は新規未分類ポストがあるため full_classified を維持/付与しない
        self.assertNotIn("full_classified", res["user_gists"]["alice"])

    def test_missing_classify_media_import_falls_back_and_saves_tweets(self):
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "priority_updated_at": 100,
                }
            },
            "tweets": [],
        }
        child_data = {"users": {"alice": {"tweets": []}}}
        incoming = [
            {
                "id_str": "2000000000000000003",
                "username": "alice",
                "created_at": "2026-12-10 10:00:00 JST",
                "media_urls": ["https://img/3.jpg"],
            }
        ]
        cache = {"g_alice": {"filename": "data.json", "data": child_data, "is_modified": False}}

        real_import = __import__

        def fake_import(name, *args, **kwargs):
            if name == "classify_media":
                raise ModuleNotFoundError("No module named 'numpy'")
            return real_import(name, *args, **kwargs)

        with patch("builtins.__import__", side_effect=fake_import), patch("append_to_gist.flush_child_gist_updates"):
            res = append_to_gist.process_multi_user_append(
                master_data,
                incoming,
                initial_gist_cache=cache,
                classify_and_prune=True,
                fetch_all=False,
            )

        saved_ids = [t["id_str"] for t in cache["g_alice"]["data"]["users"]["alice"]["tweets"]]
        self.assertEqual(saved_ids, ["2000000000000000003"])
        self.assertNotIn("full_classified", res["user_gists"]["alice"])

    def test_fetch_all_sets_full_fetched_independent_of_classify_and_preserves_on_incremental(self):
        import copy

        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "priority_updated_at": 100,
                }
            },
            "tweets": [],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "1000000000000000001",
                            "username": "alice",
                            "created_at": "2026-12-01 10:00:00 JST",
                            "media_urls": ["https://img/1.jpg"],
                        }
                    ]
                }
            }
        }

        # 1. 新規0件の --fetch-all（分類なし）でも full_fetched=True が立ち、full_classified は付かない
        cache = {"g_alice": {"filename": "data.json", "data": copy.deepcopy(child_data), "is_modified": False}}
        with patch("append_to_gist.flush_child_gist_updates"):
            res = append_to_gist.process_multi_user_append(
                copy.deepcopy(master_data),
                [],
                initial_gist_cache=cache,
                classify_and_prune=False,
                fetch_all=True,
                force_users={"alice"},
            )
        self.assertTrue(res["user_gists"]["alice"].get("full_fetched"))
        self.assertNotIn("full_classified", res["user_gists"]["alice"])

        # 2. その後の通常差分追記（分類なし）でも full_fetched=True は維持される
        incoming = [
            {
                "id_str": "2000000000000000002",
                "username": "alice",
                "created_at": "2026-12-10 10:00:00 JST",
                "media_urls": ["https://img/2.jpg"],
            }
        ]
        with patch("append_to_gist.flush_child_gist_updates"):
            res2 = append_to_gist.process_multi_user_append(
                copy.deepcopy(res),
                incoming,
                initial_gist_cache=cache,
                classify_and_prune=False,
                fetch_all=False,
            )
        self.assertTrue(res2["user_gists"]["alice"].get("full_fetched"))
        self.assertNotIn("full_classified", res2["user_gists"]["alice"])

        # 3. 件数上限付き --from-scratch（fetch_all=False）では full_fetched が解除される
        with patch("append_to_gist.flush_child_gist_updates"):
            res3 = append_to_gist.process_multi_user_append(
                copy.deepcopy(res2),
                incoming,
                initial_gist_cache=cache,
                from_scratch=True,
                classify_and_prune=False,
                fetch_all=False,
            )
        self.assertNotIn("full_fetched", res3["user_gists"]["alice"])

    def test_expand_timeline_process_account_passes_classify_and_prune_only_for_existing(self):
        """expand_timeline_candidates は既存(非Candidate)アカウントのみ --classify-and-prune を渡し、新規Candidateには渡さないこと"""
        import expand_timeline_candidates as etc

        with patch.object(sys, "argv", ["expand_timeline_candidates.py", "--classify-and-prune"]):
            parsed = etc.parse_args()
            self.assertTrue(parsed.classify_and_prune)

        with patch("expand_timeline_candidates.subprocess.run") as mock_run:
            mock_run.return_value.returncode = 0
            # 既存アカウント: --classify-and-prune を付与
            etc.process_account("master_1", "fav_user", 2000, is_existing=True, classify_and_prune=True)
            cmd_existing = mock_run.call_args[0][0]
            self.assertIn("-s", cmd_existing)
            self.assertIn("--classify-and-prune", cmd_existing)
            self.assertNotIn("--is-candidate", cmd_existing)

            # 新規アカウント（Candidate）: --classify-and-prune を付与しない
            etc.process_account("master_1", "new_cand", 20, is_existing=False, classify_and_prune=True)
            cmd_new = mock_run.call_args[0][0]
            self.assertIn("--is-candidate", cmd_new)
            self.assertNotIn("--classify-and-prune", cmd_new)

    def test_should_skip_redundant_fetch_all_matrix(self):
        """full_fetched/full_classified 済みアカウントに対する --classify-and-prune なしの --fetch-all のみスキップ判定すること"""
        fetched_only = {"gist_id": "g1", "full_fetched": True}
        classified = {"gist_id": "g2", "full_fetched": True, "full_classified": True}
        plain = {"gist_id": "g3"}

        # スキップすべきケース: full_fetched/full_classified かつ fetch_all かつ classify_and_prune なし かつ from_scratch なし
        self.assertTrue(append_to_gist.should_skip_redundant_fetch_all(fetched_only, True, False, False))
        self.assertTrue(append_to_gist.should_skip_redundant_fetch_all(classified, True, False, False))

        # 実行すべきケース
        self.assertFalse(append_to_gist.should_skip_redundant_fetch_all(fetched_only, True, True, False))
        self.assertFalse(append_to_gist.should_skip_redundant_fetch_all(plain, True, False, False))
        self.assertFalse(append_to_gist.should_skip_redundant_fetch_all(fetched_only, False, False, False))
        self.assertFalse(append_to_gist.should_skip_redundant_fetch_all(fetched_only, True, False, True))
        self.assertFalse(append_to_gist.should_skip_redundant_fetch_all(None, True, False, False))

    def test_main_skips_extraction_before_browser_when_already_full_fetched_without_classify(self):
        """main() は full_fetched 済み + --fetch-all + --classify-and-prune なしで run_extraction 前に終了し status=skipped_already_full_fetched を記録すること"""
        master_data = {
            "user_gists": {
                "alice": {"gist_id": "child_alice", "full_fetched": True},
            },
            "tweets": [],
        }
        with patch.object(
            sys,
            "argv",
            ["append_to_gist.py", "-g", "master_1", "-u", "alice", "--fetch-all"],
        ), patch.object(
            append_to_gist, "fetch_gist_data", return_value=("data.json", master_data)
        ) as mock_fetch, patch.object(
            append_to_gist, "run_extraction"
        ) as mock_extract, patch.object(
            append_to_gist, "write_fetch_result"
        ) as mock_write_result:
            with self.assertRaises(SystemExit) as cm:
                append_to_gist.main()
            self.assertEqual(cm.exception.code, 0)
            # マスターGistの1回のみフェッチし、子Gistやブラウザ抽出は呼ばれないこと
            self.assertEqual(mock_fetch.call_count, 1)
            mock_extract.assert_not_called()
            mock_write_result.assert_called_once_with(
                "alice",
                0,
                status="skipped_already_full_fetched",
                platform="x",
            )

    def test_should_stop_on_existing_for_full_fetched_matrix(self):
        """オレンジ/グリーン済み + 既存ポストあり + --fetch-all --classify-and-prune のみ stop_on_existing を有効化すること"""
        orange = {"gist_id": "g1", "full_fetched": True}
        green = {"gist_id": "g2", "full_fetched": True, "full_classified": True}
        plain = {"gist_id": "g3"}

        # 有効化すべきケース
        self.assertTrue(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                orange,
                fetch_all=True,
                classify_and_prune=True,
                from_scratch=False,
                refresh_urls=False,
                has_existing_tweets=True,
            )
        )
        self.assertTrue(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                green,
                fetch_all=True,
                classify_and_prune=True,
                from_scratch=False,
                refresh_urls=False,
                has_existing_tweets=True,
            )
        )

        # 無効であるべきケース（未全件取得 / 既存0件 / 分類なし / from_scratch / refresh_urls / fetch_allなし / None）
        self.assertFalse(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                plain,
                fetch_all=True,
                classify_and_prune=True,
                from_scratch=False,
                has_existing_tweets=True,
            )
        )
        self.assertFalse(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                orange,
                fetch_all=True,
                classify_and_prune=True,
                from_scratch=False,
                has_existing_tweets=False,
            )
        )
        self.assertFalse(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                orange,
                fetch_all=True,
                classify_and_prune=False,
                from_scratch=False,
                has_existing_tweets=True,
            )
        )
        self.assertFalse(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                orange,
                fetch_all=True,
                classify_and_prune=True,
                from_scratch=True,
                has_existing_tweets=True,
            )
        )
        self.assertFalse(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                orange,
                fetch_all=True,
                classify_and_prune=True,
                from_scratch=False,
                refresh_urls=True,
                has_existing_tweets=True,
            )
        )
        self.assertFalse(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                orange,
                fetch_all=False,
                classify_and_prune=True,
                from_scratch=False,
                has_existing_tweets=True,
            )
        )
        self.assertFalse(
            append_to_gist.should_stop_on_existing_for_full_fetched(
                None,
                fetch_all=True,
                classify_and_prune=True,
                from_scratch=False,
                has_existing_tweets=True,
            )
        )

    def test_main_uses_stop_on_existing_for_orange_badge_classify_promotion(self):
        """オレンジバッジ (full_fetched=True) への --fetch-all --classify-and-prune では、
        run_extraction に stop_on_existing=True が渡されつつ、後段は fetch_all=True で全件分類されること"""
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {"gist_id": "child_alice", "full_fetched": True},
            },
            "tweets": [
                {
                    "id_str": "1000000000000000001",
                    "username": "alice",
                    "created_at": "2026-12-01 10:00:00 JST",
                    "media_urls": ["https://img/1.jpg"],
                }
            ],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "1000000000000000001",
                            "username": "alice",
                            "created_at": "2026-12-01 10:00:00 JST",
                            "media_urls": ["https://img/1.jpg"],
                        }
                    ]
                }
            }
        }

        def fake_fetch_gist(gist_id):
            if gist_id == "master_1":
                import copy
                return "data.json", copy.deepcopy(master_data)
            if gist_id == "child_alice":
                import copy
                return "data.json", copy.deepcopy(child_data)
            raise AssertionError(f"Unexpected gist_id: {gist_id}")

        captured_extract_stop = []

        def fake_run_extraction(parsed_args, _skip_ids_file):
            captured_extract_stop.append(parsed_args.stop_on_existing)

        def fake_process_multi_user_append(master, tweets, *_args, **kwargs):
            self.assertTrue(kwargs.get("fetch_all"))
            self.assertTrue(kwargs.get("classify_and_prune"))
            self.assertEqual(kwargs.get("force_users"), {"alice"})
            master["user_gists"]["alice"]["full_classified"] = True
            return master

        with patch.object(
            sys,
            "argv",
            [
                "append_to_gist.py",
                "-g",
                "master_1",
                "-u",
                "alice",
                "--fetch-all",
                "--classify-and-prune",
                "--skip-queue-check",
            ],
        ), patch.object(
            append_to_gist, "fetch_gist_data", side_effect=fake_fetch_gist
        ), patch.object(
            append_to_gist, "run_extraction", side_effect=fake_run_extraction
        ), patch.object(
            append_to_gist, "read_observed_pinned_ids", return_value=None
        ), patch.object(
            append_to_gist, "read_observed_x_media_count", return_value=None
        ), patch.object(
            append_to_gist, "parse_tweets_js", return_value=[]
        ), patch.object(
            append_to_gist,
            "process_multi_user_append",
            side_effect=fake_process_multi_user_append,
        ) as mock_process, patch.object(
            append_to_gist, "validate_master_gist_update", return_value=(True, "")
        ), patch.object(
            append_to_gist, "write_master_gist_safely"
        ) as mock_write_master, patch.object(
            append_to_gist, "write_fetch_result"
        ):
            append_to_gist.main()

        self.assertEqual(captured_extract_stop, [True])
        mock_process.assert_called_once()
        mock_write_master.assert_called_once()


if __name__ == "__main__":
    unittest.main()
