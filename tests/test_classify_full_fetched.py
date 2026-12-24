import copy
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))
import classify_full_fetched as cff


class TestClassifyFullFetched(unittest.TestCase):
    def test_resolve_orange_accounts_filters_and_orders(self):
        master_data = {
            "user_gists": {
                "pin_orange": {"gist_id": "g_pin", "full_fetched": True, "priority_updated_at": 1000},
                "fav_orange": {"gist_id": "g_fav", "full_fetched": True, "priority_updated_at": 999999},
                "usr_orange": {"gist_id": "g_usr", "full_fetched": True, "priority_updated_at": 0},
                "already_green": {
                    "gist_id": "g_green",
                    "full_fetched": True,
                    "full_classified": True,
                },
                "plain_user": {"gist_id": "g_plain"},
                "cand_orange": {
                    "gist_id": "g_cand",
                    "full_fetched": True,
                    "is_candidate": True,
                },
                "dead_orange": {
                    "gist_id": "g_dead",
                    "full_fetched": True,
                    "is_unavailable": True,
                },
            }
        }
        fav_data = {
            "favorite_users": ["pin_orange", "fav_orange"],
            "pinned_users": ["pin_orange"],
        }

        # scope=all: Pinned -> Favorites -> Users の順でオレンジのみ抽出
        all_targets = cff.resolve_orange_accounts(master_data, fav_data, scope="all")
        self.assertEqual(
            all_targets,
            [("pin_orange", "g_pin"), ("fav_orange", "g_fav"), ("usr_orange", "g_usr")],
        )

        # scope=pinned / favorites / users
        self.assertEqual(
            cff.resolve_orange_accounts(master_data, fav_data, scope="pinned"),
            [("pin_orange", "g_pin")],
        )
        self.assertEqual(
            cff.resolve_orange_accounts(master_data, fav_data, scope="favorites"),
            [("pin_orange", "g_pin"), ("fav_orange", "g_fav")],
        )
        self.assertEqual(
            cff.resolve_orange_accounts(master_data, fav_data, scope="users"),
            [("usr_orange", "g_usr")],
        )

        # users_filter（@付き・大文字小文字非区別）
        self.assertEqual(
            cff.resolve_orange_accounts(
                master_data, fav_data, scope="all", users_filter=["@USR_ORANGE"]
            ),
            [("usr_orange", "g_usr")],
        )

    def test_apply_classification_and_prune_reuses_existing_cat_and_guards_all_other(self):
        tweets = [
            {"id_str": "10", "media_urls": ["https://example.com/10.jpg"], "cat": "other"},
            {"id_str": "11", "media_urls": ["https://example.com/11.jpg"], "cat": "real"},
            {"id_str": "12", "media_urls": ["https://example.com/12.jpg"]},
        ]
        # 12 のみ新規推論（anime）、10/11 は既存 cat を再利用
        res = cff.apply_classification_and_prune_to_tweets(
            tweets,
            {"12": {"cat": "anime", "margin": 0.4}},
            force=False,
        )
        self.assertFalse(res["kept_all_to_avoid_empty"])
        self.assertEqual(res["pruned_ids"], ["10"])
        self.assertEqual([t["id_str"] for t in res["kept_tweets"]], ["11", "12"])
        self.assertEqual(res["kept_tweets"][1]["cat"], "anime")
        # compute_account_category_metadata は主要カテゴリ + (10%以上かつ3件以上) のみ採用
        self.assertEqual(res["cats"], ["real"])

        # 全件 other の場合は空アカウント回避のため全件保持
        all_other_tweets = [
            {"id_str": "20", "media_urls": ["https://example.com/20.jpg"]},
            {"id_str": "21", "media_urls": ["https://example.com/21.jpg"]},
        ]
        res_all_other = cff.apply_classification_and_prune_to_tweets(
            all_other_tweets,
            {"20": {"cat": "other"}, "21": {"cat": "other"}},
            force=False,
        )
        self.assertTrue(res_all_other["kept_all_to_avoid_empty"])
        self.assertEqual(res_all_other["pruned_ids"], [])
        self.assertEqual(len(res_all_other["kept_tweets"]), 2)
        self.assertEqual(res_all_other["cats"], ["other"])

    def test_apply_orange_to_green_prunes_updates_deleted_ids_and_promotes_master(self):
        child_alice = {
            "users": {
                "alice": {
                    "tweets": [
                        {
                            "id_str": "200",
                            "created_at": "2026-12-10T10:00:00+09:00",
                            "media_urls": ["https://example.com/200_other.jpg"],
                        },
                        {
                            "id_str": "190",
                            "created_at": "2026-12-09T10:00:00+09:00",
                            "media_urls": ["https://example.com/190_real.jpg"],
                            "video_url": "https://example.com/190.mp4",
                        },
                    ]
                }
            },
            "deleted_ids": ["50"],
        }
        # bob は既に全ポストが real タグ済み → 子 Gist PATCH 不要で Master のみグリーン昇格
        child_bob = {
            "users": {
                "bob": {
                    "tweets": [
                        {
                            "id_str": "300",
                            "created_at": "2026-12-08T10:00:00+09:00",
                            "media_urls": ["https://example.com/300_real.jpg"],
                            "cat": "real",
                        }
                    ]
                }
            }
        }
        master_data = {
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "full_fetched": True,
                    "post_count": 2,
                    "media_count": 3,
                    "x_media_count": 10,
                },
                "bob": {
                    "gist_id": "g_bob",
                    "full_fetched": True,
                    "post_count": 1,
                    "media_count": 1,
                },
            },
            "tweets": [
                {
                    "id_str": "200",
                    "username": "alice",
                    "media_urls": ["https://example.com/200_other.jpg"],
                },
                {
                    "id_str": "300",
                    "username": "bob",
                    "media_urls": ["https://example.com/300_real.jpg"],
                },
            ],
        }

        store = {
            "g_alice": ("data.json", child_alice),
            "g_bob": ("data.json", child_bob),
            "master_1": ("data.json", master_data),
        }
        patched_children = {}
        written_master = {}

        def fake_fetch(gid):
            fn, d = store[gid]
            return fn, copy.deepcopy(d)

        def fake_patch(gid, fn, data, session=None):
            patched_children[gid] = copy.deepcopy(data)
            return True, ""

        def fake_write_master(gid, fn, data, asset_path, touched_users=None, platform="x"):
            written_master["data"] = copy.deepcopy(data)
            written_master["touched"] = set(touched_users or [])

        post_results = {
            "200": {"cat": "other", "margin": 0.5},
            "190": {"cat": "real", "margin": 0.6},
            "300": {"cat": "real", "margin": 0.7},
        }

        summary = cff.apply_orange_to_green_updates(
            "master_1",
            [("alice", "g_alice"), ("bob", "g_bob")],
            gist_cache={},
            post_results=post_results,
            apply_delay=0,
            fetch_gist_fn=fake_fetch,
            patch_gist_fn=fake_patch,
            write_master_fn=fake_write_master,
            record_edit_fn=lambda _n=1: 0,
            shared_gist_history_file="",
        )

        # alice のみ子 Gist PATCH され、bob は無変更のため PATCH スキップ
        self.assertEqual(summary["updated_child_count"], 1)
        self.assertEqual(summary["promoted_count"], 2)
        self.assertEqual(summary["pruned_other_count"], 1)
        self.assertTrue(summary["master_updated"])
        self.assertIn("g_alice", patched_children)
        self.assertNotIn("g_bob", patched_children)

        # alice 子 Gist から 200 が削除され、deleted_ids に 50 と 200 が入っていること
        alice_tweets = patched_children["g_alice"]["users"]["alice"]["tweets"]
        self.assertEqual([t["id_str"] for t in alice_tweets], ["190"])
        self.assertEqual(alice_tweets[0]["cat"], "real")
        self.assertEqual(patched_children["g_alice"]["deleted_ids"], ["50", "200"])

        # Master Gist で alice / bob ともに full_classified=True になり、alice のサムネが 190 に更新
        m_ug = written_master["data"]["user_gists"]
        self.assertTrue(m_ug["alice"]["full_fetched"])
        self.assertTrue(m_ug["alice"]["full_classified"])
        self.assertEqual(m_ug["alice"]["post_count"], 1)
        self.assertEqual(m_ug["alice"]["media_count"], 1)
        self.assertTrue(m_ug["alice"]["has_video"])
        self.assertEqual(m_ug["alice"]["cats"], ["real"])
        self.assertEqual(m_ug["alice"]["x_media_count"], 10)  # 既存フィールド維持
        self.assertTrue(m_ug["bob"]["full_classified"])

        alice_thumb = next(t for t in written_master["data"]["tweets"] if t["username"] == "alice")
        self.assertEqual(alice_thumb["id_str"], "190")

    def test_rate_limit_stops_remaining_patches_and_commits_succeeded_only(self):
        child_1 = {
            "users": {
                "u1": {
                    "tweets": [{"id_str": "1", "media_urls": ["https://example.com/1.jpg"]}]
                }
            }
        }
        child_2 = {
            "users": {
                "u2": {
                    "tweets": [{"id_str": "2", "media_urls": ["https://example.com/2.jpg"]}]
                }
            }
        }
        master_data = {
            "user_gists": {
                "u1": {"gist_id": "g1", "full_fetched": True},
                "u2": {"gist_id": "g2", "full_fetched": True},
            },
            "tweets": [
                {"id_str": "1", "username": "u1", "media_urls": ["https://example.com/1.jpg"]},
                {"id_str": "2", "username": "u2", "media_urls": ["https://example.com/2.jpg"]},
            ],
        }
        store = {"g1": ("data.json", child_1), "g2": ("data.json", child_2), "m": ("data.json", master_data)}
        written_master = {}

        def fake_fetch(gid):
            fn, d = store[gid]
            return fn, copy.deepcopy(d)

        def fake_patch(gid, fn, data, session=None):
            if gid == "g2":
                return False, "RATE_LIMIT(retry_after=95): HTTP 403 secondary rate limit"
            return True, ""

        def fake_write_master(gid, fn, data, asset_path, touched_users=None, platform="x"):
            written_master["data"] = copy.deepcopy(data)

        with tempfile.TemporaryDirectory() as tmpdir:
            edit_log = os.path.join(tmpdir, "edits.log")
            summary = cff.apply_orange_to_green_updates(
                "m",
                [("u1", "g1"), ("u2", "g2")],
                gist_cache={},
                post_results={"1": {"cat": "real"}, "2": {"cat": "anime"}},
                apply_delay=0,
                edit_log_file=edit_log,
                fetch_gist_fn=fake_fetch,
                patch_gist_fn=fake_patch,
                write_master_fn=fake_write_master,
                record_edit_fn=lambda _n=1: 0,
                shared_gist_history_file="",
            )
            with open(edit_log, encoding="utf-8") as f:
                logged_lines = [ln.strip() for ln in f if ln.strip()]
            # 成功した g1 のみ 1 件のタイムスタンプが記録されること
            self.assertEqual(len(logged_lines), 1)
            self.assertTrue(logged_lines[0].isdigit())

        self.assertTrue(summary["rate_limit_stopped"])
        self.assertEqual(summary["retry_after_sec"], 95)
        self.assertEqual(summary["updated_child_count"], 1)
        self.assertEqual(summary["failed_child_count"], 1)
        self.assertEqual(summary["promoted_count"], 1)
        # 成功した u1 のみ full_classified=True、失敗した u2 はオレンジのまま維持
        self.assertTrue(written_master["data"]["user_gists"]["u1"]["full_classified"])
        self.assertNotIn("full_classified", written_master["data"]["user_gists"]["u2"])

    def test_platform_env_sliding_window_and_backoff_helpers(self):
        """platform_env.sh のスライディング枠・段階バックオフ・apply_delay 適応調整が正しく動作すること"""
        repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
        platform_env = os.path.join(repo_root, "scripts", "platform_env.sh")
        with tempfile.TemporaryDirectory() as tmpdir:
            edit_log = os.path.join(tmpdir, "edits.log")
            # 1件は期限切れ（4000秒前）、3件は有効（1000秒前, 500秒前, 100秒前）
            script = f"""
set -euo pipefail
source "{platform_env}"
NOW=$(date +%s)
printf '%s\\n%s\\n%s\\n%s\\n' $((NOW - 4000)) $((NOW - 1000)) $((NOW - 500)) $((NOW - 100)) > "{edit_log}"

# 枠 5 に対し有効 3 件 -> REMAINING_BUDGET=2, BUDGET_WAKE_TS=0
compute_sliding_gist_budget "{edit_log}" 5 3600 2
echo "CASE1:$WINDOW_USED:$REMAINING_BUDGET:$BUDGET_WAKE_TS"

# 枠 3 に対し有効 3 件、最小復帰 2 件 -> 2番目に古い (NOW-500) + 3600 + 5 = NOW + 3105
compute_sliding_gist_budget "{edit_log}" 3 3600 2
DIFF=$(( BUDGET_WAKE_TS - NOW ))
echo "CASE2:$WINDOW_USED:$REMAINING_BUDGET:$DIFF"

# 段階バックオフ (Retry-After 優先 / streak 1->180, 2->360, 3->720)
echo "BO_RA:$(compute_rate_limit_backoff_sec 1 95)"
echo "BO_1:$(compute_rate_limit_backoff_sec 1 0)"
echo "BO_2:$(compute_rate_limit_backoff_sec 2 0)"
echo "BO_3:$(compute_rate_limit_backoff_sec 3 0)"

# apply_delay 引き上げ＆緩和
echo "BUMP:$(bump_apply_delay 2.0 2.0 15.0)"
echo "BUMP_CAP:$(bump_apply_delay 14.0 2.0 15.0)"
echo "RELAX:$(relax_apply_delay 4.0 2.0 0.5)"
echo "RELAX_FLOOR:$(relax_apply_delay 2.2 2.0 0.5)"
"""
            proc = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                check=True,
            )
            lines = dict(line.split(":", 1) for line in proc.stdout.strip().splitlines())
            self.assertEqual(lines["CASE1"], "3:2:0")
            used2, rem2, diff2 = [int(x) for x in lines["CASE2"].split(":")]
            self.assertEqual(used2, 3)
            self.assertEqual(rem2, 0)
            self.assertTrue(3100 <= diff2 <= 3110, f"unexpected wake diff: {diff2}")
            self.assertEqual(lines["BO_RA"], "100")
            self.assertEqual(lines["BO_1"], "180")
            self.assertEqual(lines["BO_2"], "360")
            self.assertEqual(lines["BO_3"], "720")
            self.assertEqual(lines["BUMP"], "4.0")
            self.assertEqual(lines["BUMP_CAP"], "15.0")
            self.assertEqual(lines["RELAX"], "3.5")
            self.assertEqual(lines["RELAX_FLOOR"], "2.0")

    def test_main_invokes_run_classification_pipeline_with_valid_kwargs(self):
        """main() から run_classification_pipeline を正しいキーワード引数 (cache_save_interval) で呼べること"""
        master_data = {
            "user_gists": {"alice": {"gist_id": "g_alice", "full_fetched": True}},
            "tweets": [],
        }
        child_data = {
            "users": {
                "alice": {
                    "tweets": [{"id_str": "101", "media_urls": ["https://example.com/101.jpg"]}]
                }
            }
        }
        store = {"master_1": ("data.json", master_data), "g_alice": ("data.json", child_data)}

        class DummyClassifier:
            def classify_batch(self, pixel_batch):
                return [{"cat": "real", "margin": 0.5, "scores": {}} for _ in pixel_batch]

        def fake_pipeline(work_items, classify_batch_fn, cache, *, batch_size=48, workers=32, download_fn=None, cache_path=None, cache_save_interval=30.0, log_every=500):
            for _, tid, _ in work_items:
                cache[tid] = {"cat": "real", "margin": 0.5, "scores": {}}
            return len(work_items)

        with patch.object(cff, "load_env_defaults"), \
             patch.object(cff, "resolve_platform_gists", return_value=("master_1", None)), \
             patch.object(cff, "fetch_gist_data", side_effect=lambda gid: copy.deepcopy(store[gid])), \
             patch.object(cff, "load_cache", return_value={}), \
             patch.object(cff, "save_cache") as mock_save, \
             patch.object(cff, "Siglip2OnnxClassifier", DummyClassifier), \
             patch.object(cff, "run_classification_pipeline", side_effect=fake_pipeline) as mock_pipe:
            cff.main(["--dry-run", "--max-accounts", "1"])
            mock_pipe.assert_called_once()
            self.assertEqual(mock_pipe.call_args.kwargs["cache_save_interval"], 30.0)
            mock_save.assert_called_once()

    def test_lazy_classifier_not_instantiated_when_all_downloads_fail(self):
        """全画像がダウンロード失敗 (404等) のとき ONNX モデルが初期化されないこと"""
        import classify_media as cm

        init_calls = []

        class FailingIfInitClassifier:
            def __init__(self):
                init_calls.append(1)

            def classify_batch(self, pixel_batch):
                return []

        cache = {}
        failed = cm.run_classification_pipeline(
            [("alice", "1", "https://example.com/404.jpg")],
            cm.make_lazy_classify_batch_fn(FailingIfInitClassifier),
            cache,
            workers=1,
            download_fn=lambda sess, tid, url: (tid, None, "HTTP 404"),
        )
        self.assertEqual(failed, 1)
        self.assertEqual(init_calls, [])

    def test_step0_shared_gist_cap_preserves_half_remaining_budget(self):
        """Step 0 は直近 60 分の共有 Gist 編集履歴を参照し、空き枠の半分を上限として Step 1/2 用枠を温存すること"""
        import adaptive_cooldown as ac

        with tempfile.TemporaryDirectory() as tmpdir:
            hist = os.path.join(tmpdir, "gist_hist.json")
            # 90枠中 70 件使用済み -> 空き 20 件 -> 通常(0.5)は 10 件、priority_mode(1.0)は 20 件全振り
            ac.record_gist_edits(70, history_file=hist)
            cap, used = cff.compute_step0_shared_gist_cap(
                40, history_file=hist, limit_per_hour=90
            )
            self.assertEqual(used, 70)
            self.assertEqual(cap, 10)

            cap_prio, used_prio = cff.compute_step0_shared_gist_cap(
                40, history_file=hist, limit_per_hour=90, share_ratio=1.0
            )
            self.assertEqual(used_prio, 70)
            self.assertEqual(cap_prio, 20)

            # 90枠中 90 件使用済み -> Step 0 は 0 件（スキップ）
            ac.record_gist_edits(20, history_file=hist)
            cap_zero, used_full = cff.compute_step0_shared_gist_cap(
                40, history_file=hist, limit_per_hour=90
            )
            self.assertEqual(used_full, 90)
            self.assertEqual(cap_zero, 0)

    def test_main_fast_skips_before_master_fetch_when_shared_budget_below_min(self):
        """--min-shared-budget 指定時に空き枠不足なら Master Gist 取得前に即スキップすること"""
        with patch.object(cff, "compute_step0_shared_gist_cap", return_value=(2, 86)), \
             patch.object(cff, "fetch_gist_data") as mock_fetch:
            cff.main(["--apply", "--max-child-gists", "40", "--min-shared-budget", "5"])
            mock_fetch.assert_not_called()


if __name__ == "__main__":
    unittest.main()
