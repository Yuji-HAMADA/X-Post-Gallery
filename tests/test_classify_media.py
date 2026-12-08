import os
import sys
import unittest
from collections import Counter

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))

import classify_media as cm


class TestClassifyMedia(unittest.TestCase):
    def test_to_fast_thumbnail_url(self):
        url = "https://pbs.twimg.com/media/ABC123?format=jpg&name=large"
        fast = cm.to_fast_thumbnail_url(url)
        self.assertIn("name=small", fast)
        self.assertIn("format=jpg", fast)

        ext_url = "https://pbs.twimg.com/media/ABC123.png"
        fast_ext = cm.to_fast_thumbnail_url(ext_url)
        self.assertIn("name=small", fast_ext)
        self.assertIn("format=png", fast_ext)

        other_url = "https://example.com/image.jpg"
        self.assertEqual(cm.to_fast_thumbnail_url(other_url), other_url)
        self.assertEqual(cm.to_fast_thumbnail_url(""), "")

    def test_score_embedding_batch_collapses_other_art_to_other(self):
        # 4次元直交ベクトルで real / anime / other_photo / other_art を分離検証
        group_text_embs = {
            "real": np.array([[1, 0, 0, 0], [0.95, 0.05, 0, 0]], dtype=np.float32),
            "anime": np.array([[0, 1, 0, 0], [0.05, 0.95, 0, 0]], dtype=np.float32),
            "other_photo": np.array([[0, 0, 1, 0], [0, 0, 0.95, 0.05]], dtype=np.float32),
            "other_art": np.array([[0, 0, 0, 1], [0, 0.05, 0, 0.95]], dtype=np.float32),
        }
        # 正規化
        for k, v in group_text_embs.items():
            group_text_embs[k] = v / np.linalg.norm(v, axis=-1, keepdims=True)

        img_embs = np.array(
            [
                [1, 0, 0, 0],  # real
                [0, 1, 0, 0],  # anime
                [0, 0, 1, 0],  # other_photo -> other
                [0, 0, 0, 1],  # other_art -> other (anime に誤分類されないこと)
            ],
            dtype=np.float32,
        )
        res = cm.score_embedding_batch(img_embs, group_text_embs)
        self.assertEqual([r["cat"] for r in res], ["real", "anime", "other", "other"])
        for r in res:
            self.assertGreater(r["margin"], 0.8)

    def test_resolve_target_accounts(self):
        master_data = {
            "user_gists": {
                "Alice": {"gist_id": "g1", "is_unavailable": False},
                "Bob": {"gist_id": "g2", "is_unavailable": True},
                "Carol": "g3",
                "Dave": {"gist_id": "g4"},
            }
        }
        fav_data = {
            "favorite_users": ["alice", "bob", "carol"],
            "pinned_users": ["ALICE", "bob", "dave"],  # dave は favorite 外、bob は unavailable
        }
        pinned = cm.resolve_target_accounts(master_data, fav_data, scope="pinned")
        self.assertEqual(pinned, [("Alice", "g1")])

        favs = cm.resolve_target_accounts(master_data, fav_data, scope="favorites")
        self.assertEqual(favs, [("Alice", "g1"), ("Carol", "g3")])

    def test_resolve_target_accounts_users_and_skip_classified(self):
        master_data = {
            "user_gists": {
                "Alice": {"gist_id": "g1", "cats": ["real"]},
                "Bob": {"gist_id": "g2", "is_unavailable": True},
                "Cand": {"gist_id": "g3", "is_candidate": True},
                "Carol": "g4",
                "Dave": {"gist_id": "g5", "cats": []},
            }
        }
        users_all = cm.resolve_target_accounts(master_data, None, scope="users")
        self.assertEqual(users_all, [("Alice", "g1"), ("Carol", "g4"), ("Dave", "g5")])

        users_unclassified = cm.resolve_target_accounts(
            master_data, None, scope="users", skip_classified=True
        )
        self.assertEqual(users_unclassified, [("Carol", "g4"), ("Dave", "g5")])

    def test_evaluate_grouping_quality(self):
        acc_counts = {
            "u_pure_real": Counter({"real": 19, "other": 1}),          # 95% -> pure, other is 5% (<10%)
            "u_dom_anime": Counter({"anime": 16, "other": 4}),         # 80% -> dominant, other is 20% (>=10%)
            "u_mixed": Counter({"real": 8, "anime": 6, "other": 6}),   # 40% -> mixed
        }
        margins = [0.005, 0.02, 0.05]
        s = cm.evaluate_grouping_quality(acc_counts, margins)
        self.assertEqual(s["total_accounts"], 3)
        self.assertEqual(s["total_posts_classified"], 60)
        self.assertEqual(s["post_counts"], {"real": 27, "anime": 22, "other": 11})
        self.assertEqual(
            s["account_purity"],
            {"pure_ge90pct": 1, "dominant_75_90pct": 1, "mixed_lt75pct": 1},
        )
        self.assertEqual(s["dominant_category_accounts"], {"real": 2, "anime": 1, "other": 0})
        self.assertEqual(s["any_post_presence_accounts"], {"real": 2, "anime": 2, "other": 3})
        self.assertEqual(s["ge10pct_presence_accounts"], {"real": 2, "anime": 2, "other": 2})
        self.assertEqual(s["margin_stats"]["low_lt_0_01"], 1)
        self.assertEqual(s["margin_stats"]["mid_0_01_to_0_03"], 1)
        self.assertEqual(s["margin_stats"]["high_ge_0_03"], 1)

    def test_compute_account_category_metadata_threshold_and_thumbs(self):
        # 20件中 real=17, other=3 (15% かつ 3件以上 -> 含む), anime=1 (5% < 10% -> 除外)
        tweets = []
        results = {}
        for i in range(17):
            tid = f"r{i}"
            tweets.append({"id_str": tid, "media_urls": [f"https://example.com/{tid}.jpg"]})
            results[tid] = {"cat": "real", "margin": 0.005 if i == 0 else 0.03}
        for i in range(3):
            tid = f"o{i}"
            tweets.append({"id_str": tid, "media_urls": [f"https://example.com/{tid}.jpg"]})
            results[tid] = {"cat": "other", "margin": 0.02}
        tweets.append({"id_str": "a0", "media_urls": ["https://example.com/a0.jpg"]})
        results["a0"] = {"cat": "anime", "margin": 0.02}

        cats, thumbs = cm.compute_account_category_metadata(tweets, results)
        self.assertEqual(cats, ["real", "other"])
        # r0 はマージン低 (<0.01) なので、最新5件中の高マージン r1 が選ばれる
        self.assertEqual(thumbs["real"], "https://example.com/r1.jpg")
        self.assertEqual(thumbs["other"], "https://example.com/o0.jpg")
        self.assertNotIn("anime", thumbs)

    def test_append_to_gist_preserves_cats_and_cat_thumbs(self):
        import append_to_gist as atg

        master_data = {
            "user_screen_name": "x_master",
            "user_gists": {
                "Alice": {
                    "gist_id": "g1",
                    "priority_updated_at": 1000,
                    "cats": ["real", "other"],
                    "cat_thumbs": {"real": "https://example.com/r.jpg"},
                },
                "Bob": {
                    "gist_id": "g2",
                    "priority_updated_at": 0,
                    "cats": ["anime"],
                    "cat_thumbs": {"anime": "https://example.com/a.jpg"},
                },
            },
            "tweets": [],
        }
        initial_gist_cache = {
            "g1": {
                "filename": "data.json",
                "data": {"users": {"Alice": {"tweets": []}}},
                "is_modified": False,
            }
        }
        new_tweets = [
            {
                "id_str": "999",
                "full_text": "@Alice: hi",
                "created_at": "2026-05-01 10:00:00 JST",
                "media_urls": ["https://pbs.twimg.com/media/abc.jpg"],
                "username": "Alice",
            }
        ]
        # subprocess.run をモックして実 Gist 更新をスキップ
        orig_run = atg.subprocess.run
        atg.subprocess.run = lambda *a, **kw: None
        try:
            updated = atg.process_multi_user_append(
                master_data,
                new_tweets,
                initial_gist_cache=initial_gist_cache,
            )
        finally:
            atg.subprocess.run = orig_run

        self.assertEqual(updated["user_gists"]["Alice"]["cats"], ["real", "other"])
        self.assertEqual(
            updated["user_gists"]["Alice"]["cat_thumbs"],
            {"real": "https://example.com/r.jpg"},
        )
        self.assertEqual(updated["user_gists"]["Bob"]["cats"], ["anime"])
        self.assertEqual(
            updated["user_gists"]["Bob"]["cat_thumbs"],
            {"anime": "https://example.com/a.jpg"},
        )

    def test_run_classification_pipeline_batches_and_counts_failures(self):
        work_items = [("u1", f"id_{i}", f"https://example.com/{i}.jpg") for i in range(10)]
        cache = {}
        batch_sizes = []

        def fake_download(_sess, tid, url):
            if tid in ("id_2", "id_7"):
                return tid, None, "HTTP 404"
            return tid, np.zeros((3, 4, 4), dtype=np.float32), None

        def fake_classify(batch_arr):
            batch_sizes.append(batch_arr.shape[0])
            return [
                {"cat": "real", "margin": 0.05, "scores": {"real": 0.1, "anime": 0.0, "other": 0.0}}
                for _ in range(batch_arr.shape[0])
            ]

        failed = cm.run_classification_pipeline(
            work_items,
            fake_classify,
            cache,
            batch_size=3,
            workers=4,
            download_fn=fake_download,
            cache_path=None,
            log_every=100,
        )
        self.assertEqual(failed, 2)
        self.assertEqual(len(cache), 8)
        self.assertNotIn("id_2", cache)
        self.assertNotIn("id_7", cache)
        # 8件が batch_size=3 -> [3, 3, 2] に分割されること
        self.assertEqual(batch_sizes, [3, 3, 2])

    def test_patch_gist_file_uses_rest_api_and_retries_on_429(self):
        calls = []

        class _Resp:
            def __init__(self, status_code, text="", headers=None):
                self.status_code = status_code
                self.text = text
                self.headers = headers or {}

        class _Sess:
            def patch(self, url, headers=None, json=None, timeout=60):
                calls.append((url, headers, json))
                if len(calls) == 1:
                    return _Resp(429, "rate limit", headers={"Retry-After": "0"})
                return _Resp(200, "{}")

        orig_tok = os.environ.get("GITHUB_TOKEN")
        os.environ["GITHUB_TOKEN"] = "dummy_token"
        try:
            ok, err = cm.patch_gist_file("g123", "data.json", {"users": {}}, session=_Sess())
        finally:
            if orig_tok is None:
                os.environ.pop("GITHUB_TOKEN", None)
            else:
                os.environ["GITHUB_TOKEN"] = orig_tok

        self.assertTrue(ok)
        self.assertEqual(err, "")
        self.assertEqual(len(calls), 2)
        self.assertTrue(calls[0][0].endswith("/gists/g123"))

    def test_apply_skips_master_cats_when_child_patch_fails(self):
        written_master = {}
        orig_patch = cm.patch_gist_file
        orig_fetch = cm.fetch_gist_data
        orig_validate = cm.validate_master_gist_update
        orig_write = cm.write_master_gist_safely

        def fake_patch(gid, filename, data, session=None):
            if gid == "g_fail":
                return False, "HTTP 403 rate limit"
            return True, ""

        master_payload = {
            "user_screen_name": "x_master",
            "user_gists": {
                "OkUser": {"gist_id": "g_ok", "priority_updated_at": 0},
                "FailUser": {"gist_id": "g_fail", "priority_updated_at": 0},
            },
            "tweets": [],
        }

        cm.patch_gist_file = fake_patch
        cm.fetch_gist_data = lambda gid: ("data.json", master_payload)
        cm.validate_master_gist_update = lambda init, final, platform="x": (True, "")
        cm.write_master_gist_safely = lambda gid, fn, data, path, **kwargs: written_master.update(data)

        try:
            gist_cache = {
                "g_ok": {
                    "filename": "data.json",
                    "data": {
                        "users": {
                            "OkUser": {
                                "tweets": [{"id_str": "t1", "media_urls": ["https://example.com/1.jpg"]}]
                            }
                        }
                    },
                },
                "g_fail": {
                    "filename": "data.json",
                    "data": {
                        "users": {
                            "FailUser": {
                                "tweets": [{"id_str": "t2", "media_urls": ["https://example.com/2.jpg"]}]
                            }
                        }
                    },
                },
            }
            cm.apply_categories_to_gists(
                "x",
                "m1",
                "data.json",
                master_payload,
                gist_cache,
                [("OkUser", "g_ok"), ("FailUser", "g_fail")],
                {
                    "t1": {"cat": "real", "margin": 0.05},
                    "t2": {"cat": "anime", "margin": 0.05},
                },
                apply_workers=1,
                apply_delay=0.0,
                skip_refetch=True,
            )
        finally:
            cm.patch_gist_file = orig_patch
            cm.fetch_gist_data = orig_fetch
            cm.validate_master_gist_update = orig_validate
            cm.write_master_gist_safely = orig_write

        self.assertEqual(written_master["user_gists"]["OkUser"].get("cats"), ["real"])
        self.assertNotIn("cats", written_master["user_gists"]["FailUser"])


if __name__ == "__main__":
    unittest.main()
