import json
import os
import sys
import tempfile
import unittest
from unittest.mock import patch, MagicMock

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))

import append_to_gist

class TestAppendToGistQueueDefense(unittest.TestCase):
    def setUp(self):
        self.original_env = os.environ.copy()

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.original_env)

    @patch("append_to_gist.fetch_queue_data")
    def test_fetch_all_queue_users_single_slot(self, mock_fetch_queue_data):
        os.environ["FETCH_QUEUE_GIST_ID"] = "slot0_gist"
        os.environ.pop("FETCH_QUEUE_SLOT1_GIST_ID", None)

        mock_fetch_queue_data.side_effect = lambda gist_id: {
            "users": [{"user": "User_A"}, {"user": "User_B"}]
        } if gist_id == "slot0_gist" else None

        users = append_to_gist.fetch_all_queue_users()
        self.assertIsNotNone(users)
        self.assertEqual(users, {"user_a", "user_b"})
        self.assertEqual(mock_fetch_queue_data.call_count, 1)

    @patch("append_to_gist.fetch_queue_data")
    def test_fetch_all_queue_users_with_sibling_gist_id(self, mock_fetch_queue_data):
        os.environ["FETCH_QUEUE_GIST_ID"] = "slot0_gist"
        os.environ.pop("FETCH_QUEUE_SLOT1_GIST_ID", None)

        def mock_fetch(gist_id):
            if gist_id == "slot0_gist":
                return {
                    "sibling_gist_id": "slot1_gist",
                    "users": [{"user": "Alice"}]
                }
            elif gist_id == "slot1_gist":
                return {
                    "users": [{"user": "TestTargetUser"}, {"user": "Bob"}]
                }
            return None

        mock_fetch_queue_data.side_effect = mock_fetch

        users = append_to_gist.fetch_all_queue_users()
        self.assertIsNotNone(users)
        self.assertIn("alice", users)
        self.assertIn("testtargetuser", users)
        self.assertIn("bob", users)

    @patch("append_to_gist.fetch_queue_data")
    def test_fetch_all_queue_users_with_slot1_env_var(self, mock_fetch_queue_data):
        os.environ["FETCH_QUEUE_GIST_ID"] = "slot0_gist"
        os.environ["FETCH_QUEUE_SLOT1_GIST_ID"] = "custom_slot1_gist"

        def mock_fetch(gist_id):
            if gist_id == "slot0_gist":
                return {"users": [{"user": "User0"}]}
            elif gist_id == "custom_slot1_gist":
                return {"users": [{"user": "User1"}]}
            return None

        mock_fetch_queue_data.side_effect = mock_fetch

        users = append_to_gist.fetch_all_queue_users()
        self.assertIsNotNone(users)
        self.assertEqual(users, {"user0", "user1"})

    @patch("append_to_gist.write_fetch_result")
    @patch("append_to_gist.fetch_all_queue_users")
    @patch("append_to_gist.fetch_gist_data")
    @patch("append_to_gist.parse_tweets_js")
    @patch("append_to_gist.run_extraction")
    @patch("append_to_gist.write_skip_ids_file")
    @patch("append_to_gist.parse_args")
    def test_slot1_user_preserved_not_aborted(
        self,
        mock_parse_args,
        mock_write_skip_ids_file,
        mock_run_extraction,
        mock_parse_tweets_js,
        mock_fetch_gist_data,
        mock_fetch_all_queue_users,
        mock_write_fetch_result,
    ):
        """Slot 1 に登録されているユーザーがクロール中も存在し続ける場合、正常に処理が進むこと"""
        args = MagicMock()
        args.gist_id = "master_gist"
        args.user = "testtargetuser"
        args.from_scratch = False
        args.stop_on_existing = True
        args.promote_gist_id = None
        mock_parse_args.return_value = args

        master_data = {
            "user_gists": {},
            "tweets": []
        }
        mock_fetch_gist_data.return_value = ("data.json", master_data)
        mock_write_skip_ids_file.return_value = "/tmp/dummy_skip_ids.txt"

        # クロール前もクロール後も Slot 1 に testtargetuser が存在している
        mock_fetch_all_queue_users.return_value = {"testtargetuser", "other_user"}
        mock_parse_tweets_js.return_value = [
            {"id_str": "123", "full_text": "hello", "media_urls": ["http://example.com/1.jpg"]}
        ]

        with patch("append_to_gist.process_multi_user_append") as mock_append, \
             patch("append_to_gist.has_user_gists_id_changed", return_value=False), \
             patch("os.unlink"), patch("builtins.open", unittest.mock.mock_open()):
            mock_append.return_value = {"user_gists": {"testtargetuser": "child_1"}, "tweets": []}
            append_to_gist.main()

        # 中断されずに success が書き込まれていること
        mock_write_fetch_result.assert_called_with("testtargetuser", 1, status="success")

    @patch("append_to_gist.write_fetch_result")
    @patch("append_to_gist.fetch_all_queue_users")
    @patch("append_to_gist.fetch_gist_data")
    @patch("append_to_gist.parse_tweets_js")
    @patch("append_to_gist.run_extraction")
    @patch("append_to_gist.write_skip_ids_file")
    @patch("append_to_gist.parse_args")
    def test_slot1_user_deleted_during_crawl_aborts(
        self,
        mock_parse_args,
        mock_write_skip_ids_file,
        mock_run_extraction,
        mock_parse_tweets_js,
        mock_fetch_gist_data,
        mock_fetch_all_queue_users,
        mock_write_fetch_result,
    ):
        """Slot 1 に登録されていたユーザーがクロール中にキューから削除された場合、中断されること"""
        args = MagicMock()
        args.gist_id = "master_gist"
        args.user = "testtargetuser"
        args.from_scratch = False
        args.stop_on_existing = True
        args.promote_gist_id = None
        mock_parse_args.return_value = args

        master_data = {
            "user_gists": {},
            "tweets": []
        }
        mock_fetch_gist_data.return_value = ("data.json", master_data)
        mock_write_skip_ids_file.return_value = "/tmp/dummy_skip_ids.txt"

        # 開始時はキューに存在していたが、クロール完了時に消えている
        call_count = 0
        def side_effect_queue_users():
            nonlocal call_count
            call_count += 1
            if call_count == 1:
                return {"testtargetuser"} # クロール前
            else:
                return set() # クロール後（削除された）

        mock_fetch_all_queue_users.side_effect = side_effect_queue_users
        mock_parse_tweets_js.return_value = [
            {"id_str": "123", "full_text": "hello", "media_urls": ["http://example.com/1.jpg"]}
        ]

        with patch("os.unlink"), self.assertRaises(SystemExit) as cm:
            append_to_gist.main()

        self.assertEqual(cm.exception.code, 0)
        # cancelled_user_deleted が書き込まれていること
        mock_write_fetch_result.assert_called_with("testtargetuser", 0, status="cancelled_user_deleted")

    @patch("append_to_gist.write_fetch_result")
    @patch("append_to_gist.fetch_all_queue_users")
    @patch("append_to_gist.fetch_gist_data")
    @patch("append_to_gist.parse_tweets_js")
    @patch("append_to_gist.run_extraction")
    @patch("append_to_gist.write_skip_ids_file")
    @patch("append_to_gist.parse_args")
    def test_manual_crawl_user_not_in_queue_not_aborted(
        self,
        mock_parse_args,
        mock_write_skip_ids_file,
        mock_run_extraction,
        mock_parse_tweets_js,
        mock_fetch_gist_data,
        mock_fetch_all_queue_users,
        mock_write_fetch_result,
    ):
        """キューに元々いないユーザーを手動クロールした場合、誤検知で中断されず正常完了すること"""
        args = MagicMock()
        args.gist_id = "master_gist"
        args.user = "manual_user"
        args.from_scratch = False
        args.stop_on_existing = True
        args.promote_gist_id = None
        mock_parse_args.return_value = args

        master_data = {
            "user_gists": {},
            "tweets": []
        }
        mock_fetch_gist_data.return_value = ("data.json", master_data)
        mock_write_skip_ids_file.return_value = "/tmp/dummy_skip_ids.txt"

        # 開始時も完了時もキューにはいない
        mock_fetch_all_queue_users.return_value = {"other_user"}
        mock_parse_tweets_js.return_value = [
            {"id_str": "999", "full_text": "manual post", "media_urls": ["http://example.com/m.jpg"]}
        ]

        with patch("append_to_gist.process_multi_user_append") as mock_append, \
             patch("append_to_gist.has_user_gists_id_changed", return_value=False), \
             patch("os.unlink"), patch("builtins.open", unittest.mock.mock_open()):
            mock_append.return_value = {"user_gists": {"manual_user": "child_1"}, "tweets": []}
            append_to_gist.main()

        # 中断されずに success が書き込まれていること
        mock_write_fetch_result.assert_called_with("manual_user", 1, status="success")

    @patch("append_to_gist.write_fetch_result")
    @patch("append_to_gist.fetch_all_queue_users")
    @patch("append_to_gist.fetch_gist_data")
    @patch("append_to_gist.parse_tweets_js")
    @patch("append_to_gist.run_extraction")
    @patch("append_to_gist.write_skip_ids_file")
    @patch("append_to_gist.parse_args")
    def test_skip_queue_check_skips_queue_fetch(
        self,
        mock_parse_args,
        mock_write_skip_ids_file,
        mock_run_extraction,
        mock_parse_tweets_js,
        mock_fetch_gist_data,
        mock_fetch_all_queue_users,
        mock_write_fetch_result,
    ):
        """--skip-queue-check 指定時は fetch_all_queue_users() を一切呼ばないこと"""
        args = MagicMock()
        args.gist_id = "master_gist"
        args.user = "timeline_user"
        args.from_scratch = False
        args.stop_on_existing = True
        args.promote_gist_id = None
        args.skip_extract = False
        args.skip_queue_check = True
        args.platform = "x"
        mock_parse_args.return_value = args

        master_data = {"user_gists": {}, "tweets": []}
        mock_fetch_gist_data.return_value = ("data.json", master_data)
        mock_write_skip_ids_file.return_value = "/tmp/dummy_skip_ids.txt"
        mock_parse_tweets_js.return_value = []

        with patch("os.unlink"), self.assertRaises(SystemExit) as cm:
            append_to_gist.main()

        self.assertEqual(cm.exception.code, 0)
        mock_fetch_all_queue_users.assert_not_called()
        mock_write_fetch_result.assert_called_with("timeline_user", 0, status="no_new_tweets")

    @patch("append_to_gist.subprocess.run")
    def test_fetch_gist_data_uses_inline_content_when_not_truncated(self, mock_run):
        """truncated=False の場合は gh api 応答の content を使い curl を省略すること"""
        import json as _json

        inline_payload = {"users": {"alice": {"tweets": []}}}
        mock_api = MagicMock(returncode=0)
        mock_api.stdout = _json.dumps({
            "files": {
                "data.json": {
                    "truncated": False,
                    "content": _json.dumps(inline_payload),
                    "raw_url": "https://gist.githubusercontent.com/raw/data.json",
                }
            }
        })
        mock_run.return_value = mock_api

        filename, data = append_to_gist.fetch_gist_data("gist_inline")
        self.assertEqual(filename, "data.json")
        self.assertEqual(data, inline_payload)
        self.assertEqual(mock_run.call_count, 1)

    @patch("append_to_gist.subprocess.run")
    def test_fetch_gist_data_falls_back_to_curl_when_truncated(self, mock_run):
        """truncated=True の場合は raw_url から curl 取得へフォールバックすること"""
        import json as _json

        full_payload = {"users": {"bob": {"tweets": [{"id_str": "1"}]}}}
        mock_api = MagicMock(returncode=0)
        mock_api.stdout = _json.dumps({
            "files": {
                "data.json": {
                    "truncated": True,
                    "content": "{truncated...",
                    "raw_url": "https://gist.githubusercontent.com/raw/data.json",
                }
            }
        })
        mock_curl = MagicMock(returncode=0)
        mock_curl.stdout = _json.dumps(full_payload)
        mock_run.side_effect = [mock_api, mock_curl]

        filename, data = append_to_gist.fetch_gist_data("gist_truncated")
        self.assertEqual(filename, "data.json")
        self.assertEqual(data, full_payload)
        self.assertEqual(mock_run.call_count, 2)

    def test_case_insensitive_lookup_and_prefetched_cache_reuse(self):
        """大文字・小文字違いでも user_gists / get_user_tweets が一致し、事前取得キャッシュが再利用されること"""
        master_data = {
            "user_gists": {"SampleUser": {"gist_id": "child_1", "priority_updated_at": 100}},
            "tweets": [],
        }
        canonical, entry = append_to_gist.find_user_gist_entry(master_data["user_gists"], "sampleuser")
        self.assertEqual(canonical, "SampleUser")
        self.assertEqual(append_to_gist.get_gist_id_from_entry(entry), "child_1")

        child_data = {
            "users": {
                "SampleUser": {
                    "tweets": [{"id_str": "10", "media_urls": ["https://example.com/10.jpg"]}]
                }
            }
        }
        self.assertEqual(len(append_to_gist.get_user_tweets(child_data, "sampleuser")), 1)

        prefetched = {"child_1": {"filename": "data.json", "data": child_data, "is_modified": False}}
        incoming = [
            {"username": "sampleuser", "id_str": "20", "media_urls": ["https://example.com/20.jpg"]}
        ]
        with patch("append_to_gist.fetch_gist_data") as mock_fetch, \
             patch("append_to_gist.subprocess.run"):
            append_to_gist.process_multi_user_append(
                master_data,
                incoming,
                initial_gist_cache=prefetched,
            )
            mock_fetch.assert_not_called()

    def test_merge_master_gist_updates_preserves_concurrent_cats_and_other_users(self):
        """子Gist更新中に別プロセスがMaster Gistへ書き込んだ cats/cat_thumbs や新規ユーザーを巻き戻さないこと"""
        # latest: classify_media.py が bob と alice に cats/cat_thumbs を追記し、carol も追加された最新状態
        latest_master = {
            "user_screen_name": "master",
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "priority_updated_at": 0,
                    "last_media_updated_at": 100,
                    "cats": ["anime"],
                    "cat_thumbs": {"anime": "https://img/a1.jpg"},
                },
                "bob": {
                    "gist_id": "g_bob",
                    "priority_updated_at": 0,
                    "cats": ["real"],
                    "cat_thumbs": {"real": "https://img/b1.jpg"},
                },
                "carol": {
                    "gist_id": "g_carol",
                    "priority_updated_at": 0,
                },
            },
            "tweets": [
                {"id_str": "10", "username": "alice", "media_urls": ["https://img/a_old.jpg"]},
                {"id_str": "20", "username": "bob", "media_urls": ["https://img/b.jpg"]},
                {"id_str": "30", "username": "carol", "media_urls": ["https://img/c.jpg"]},
            ],
        }
        # updated: 古いスナップショット基準で alice だけ最新ツイート・時刻を更新した結果（bob/alice の cats も carol も無い）
        stale_updated = {
            "user_screen_name": "master",
            "user_gists": {
                "alice": {
                    "gist_id": "g_alice",
                    "priority_updated_at": 0,
                    "last_media_updated_at": 200,
                },
                "bob": {
                    "gist_id": "g_bob",
                    "priority_updated_at": 0,
                },
            },
            "tweets": [
                {"id_str": "11", "username": "alice", "media_urls": ["https://img/a_new.jpg"]},
                {"id_str": "20", "username": "bob", "media_urls": ["https://img/b.jpg"]},
            ],
        }

        merged = append_to_gist.merge_master_gist_updates(
            latest_master, stale_updated, touched_users={"alice"}
        )

        # alice の更新（last_media_updated_at & tweet）は反映されつつ、並列付与された cats/cat_thumbs も温存
        self.assertEqual(merged["user_gists"]["alice"]["last_media_updated_at"], 200)
        self.assertEqual(merged["user_gists"]["alice"]["cats"], ["anime"])
        self.assertEqual(merged["user_gists"]["alice"]["cat_thumbs"], {"anime": "https://img/a1.jpg"})
        # 未変更ユーザー bob の cats/cat_thumbs と並列追加された carol が消えないこと
        self.assertEqual(merged["user_gists"]["bob"]["cats"], ["real"])
        self.assertEqual(merged["user_gists"]["bob"]["cat_thumbs"], {"real": "https://img/b1.jpg"})
        self.assertIn("carol", merged["user_gists"])
        # tweets も alice のみ差し替わり、bob・carol は維持されること
        tweet_ids = {t["username"]: t["id_str"] for t in merged["tweets"]}
        self.assertEqual(tweet_ids, {"alice": "11", "bob": "20", "carol": "30"})

    def test_single_user_child_gist_accumulates_up_to_20000_without_truncating_at_2000(self):
        """単独占有の子Gistは2,000件超でも新規Gist乱立や切り捨てをせず20,000件まで蓄積し、相乗り時は単独Gistへ全件移行すること"""
        make_tweets = lambda n: [{"id_str": str(i), "media_urls": [f"https://img/{i}.jpg"]} for i in range(n)]

        # 1. 単独占有Gist: 3,500件になっても同一Gistにそのまま保存され、create_gist_for_user は呼ばれない
        solo_data = {"users": {"alice": {"tweets": make_tweets(2100)}}, "deleted_ids": ["999999"]}
        solo_cache = {"g_solo": {"filename": "data.json", "data": solo_data, "is_modified": False}}
        with patch("append_to_gist.create_gist_for_user") as mock_create:
            final_id, updated = append_to_gist.update_or_migrate_user_gist_in_memory(
                "g_solo", solo_data, "alice", make_tweets(3500), solo_cache
            )
            mock_create.assert_not_called()
        self.assertEqual(final_id, "g_solo")
        self.assertEqual(len(updated["users"]["alice"]["tweets"]), 3500)
        self.assertEqual(updated.get("deleted_ids"), ["999999"])

        # 2. 相乗りGistで合計2,000件超: 新規単独Gistへ移行しつつ 2,500件が2,000件に切り捨てられないこと
        shared_data = {
            "users": {
                "alice": {"tweets": make_tweets(1500)},
                "bob": {"tweets": make_tweets(400)},
            }
        }
        shared_cache = {"g_shared": {"filename": "data.json", "data": shared_data, "is_modified": False}}
        with patch("append_to_gist.create_gist_for_user", return_value="g_new_alice") as mock_create:
            final_id, updated = append_to_gist.update_or_migrate_user_gist_in_memory(
                "g_shared", shared_data, "alice", make_tweets(2500), shared_cache
            )
            mock_create.assert_called_once()
            self.assertEqual(len(mock_create.call_args[0][1]), 2500)
        self.assertEqual(final_id, "g_new_alice")
        self.assertEqual(len(updated["users"]["alice"]["tweets"]), 2500)
        self.assertNotIn("alice", shared_cache["g_shared"]["data"]["users"])
        self.assertIn("bob", shared_cache["g_shared"]["data"]["users"])
        self.assertTrue(shared_cache["g_shared"]["is_modified"])

        # 3. 20,000件超過時は USER_MAX_TWEETS (20,000件) で上限キャップされること
        with patch("append_to_gist.create_gist_for_user") as mock_create:
            final_id, updated = append_to_gist.update_or_migrate_user_gist_in_memory(
                "g_solo", solo_data, "alice", make_tweets(20500), solo_cache
            )
            mock_create.assert_not_called()
        self.assertEqual(len(updated["users"]["alice"]["tweets"]), append_to_gist.USER_MAX_TWEETS)
        self.assertEqual(append_to_gist.USER_MAX_TWEETS, 20000)

    @patch("append_to_gist.subprocess.run")
    def test_fetch_gist_data_retries_transient_gh_api_error_and_fast_fails_404(self, mock_run):
        """fetch_gist_data が一時的な gh api 失敗(502等)をリトライ回復し、404は即終了すること"""
        import json as _json
        import subprocess as _sp

        err_502 = _sp.CalledProcessError(1, ["gh", "api", "gists/g1"], stderr="gh: HTTP 502 Bad Gateway")
        ok_res = MagicMock(returncode=0)
        ok_res.stdout = _json.dumps({
            "files": {
                "data.json": {
                    "truncated": False,
                    "content": _json.dumps({"users": {"alice": {"tweets": []}}}),
                }
            }
        })
        mock_run.side_effect = [err_502, ok_res]
        fn, data = append_to_gist.fetch_gist_data("g1", max_retries=3, retry_delays=(0, 0))
        self.assertEqual(fn, "data.json")
        self.assertIn("alice", data["users"])
        self.assertEqual(mock_run.call_count, 2)

        # 404 はリトライせず 1 回で即終了
        mock_run.reset_mock()
        mock_run.side_effect = _sp.CalledProcessError(1, ["gh", "api", "gists/missing"], stderr="gh: Not Found (HTTP 404)")
        with self.assertRaises(SystemExit) as cm:
            append_to_gist.fetch_gist_data("missing", max_retries=3, retry_delays=(0, 0))
        self.assertEqual(cm.exception.code, 1)
        self.assertEqual(mock_run.call_count, 1)

        # 401 (Bad credentials) はリトライせず 1 回で専用コード 45 で即終了
        mock_run.reset_mock()
        mock_run.side_effect = _sp.CalledProcessError(
            1, ["gh", "api", "gists/authfail"], stderr="gh: Bad credentials (HTTP 401)"
        )
        with self.assertRaises(SystemExit) as cm_401:
            append_to_gist.fetch_gist_data("authfail", max_retries=3, retry_delays=(0, 0))
        self.assertEqual(cm_401.exception.code, append_to_gist.GITHUB_AUTH_EXIT_CODE)
        self.assertEqual(mock_run.call_count, 1)

    @patch("append_to_gist.subprocess.run")
    def test_fetch_gist_data_reuses_raw_cache_when_updated_at_unchanged(self, mock_run):
        """大容量(truncated)Gistは同一updated_atならraw_urlのcurl再ダウンロードを省略し、updated_at変化時のみ再取得すること"""
        import json as _json

        append_to_gist._GIST_RAW_CACHE.clear()
        meta_v1 = MagicMock(returncode=0)
        meta_v1.stdout = _json.dumps({
            "updated_at": "2026-12-07T07:00:00Z",
            "files": {
                "data.json": {
                    "truncated": True,
                    "raw_url": "https://gist.githubusercontent.com/raw/v1/data.json",
                }
            },
        })
        curl_v1 = MagicMock(returncode=0)
        curl_v1.stdout = _json.dumps({"user_gists": {"alice": {"gist_id": "g1"}}, "tweets": []})

        meta_v2 = MagicMock(returncode=0)
        meta_v2.stdout = _json.dumps({
            "updated_at": "2026-12-07T07:01:00Z",
            "files": {
                "data.json": {
                    "truncated": True,
                    "raw_url": "https://gist.githubusercontent.com/raw/v2/data.json",
                }
            },
        })
        curl_v2 = MagicMock(returncode=0)
        curl_v2.stdout = _json.dumps({"user_gists": {"alice": {"gist_id": "g1"}, "bob": {"gist_id": "g2"}}, "tweets": []})

        # 1回目(v1: gh api + curl) -> 2回目(v1: gh api のみ、curl 省略) -> 3回目(v2: gh api + curl)
        mock_run.side_effect = [meta_v1, curl_v1, meta_v1, meta_v2, curl_v2]

        _, d1 = append_to_gist.fetch_gist_data("master_cached")
        d1["user_gists"]["mutated"] = {"gist_id": "x"}  # 呼び出し側ミューテーションがキャッシュを汚さないこと
        _, d2 = append_to_gist.fetch_gist_data("master_cached")
        self.assertEqual(list(d2["user_gists"].keys()), ["alice"])
        self.assertEqual(mock_run.call_count, 3)  # 2回目は curl されていない

        _, d3 = append_to_gist.fetch_gist_data("master_cached")
        self.assertEqual(sorted(d3["user_gists"].keys()), ["alice", "bob"])
        self.assertEqual(mock_run.call_count, 5)
        append_to_gist._GIST_RAW_CACHE.clear()

    def test_pending_master_record_and_flush_merges_safely_and_recovers_on_failure(self):
        """保留ファイルへの記録→一括フラッシュが並列cats保持・削除防御・新規追加・失敗時ファイル保持を満たすこと"""
        import tempfile

        with tempfile.TemporaryDirectory() as tmpdir:
            pending_path = os.path.join(tmpdir, ".pending_master_updates_x.json")

            # 1. 既存ユーザー alice と 削除予定ユーザー ghost を保留記録
            upd1 = {
                "user_gists": {
                    "alice": {"gist_id": "g_alice", "priority_updated_at": 0, "last_media_updated_at": 200},
                    "ghost": {"gist_id": "g_ghost", "priority_updated_at": 0, "last_media_updated_at": 201},
                },
                "tweets": [
                    {"id_str": "11", "username": "alice", "media_urls": ["https://img/a_new.jpg"]},
                    {"id_str": "99", "username": "ghost", "media_urls": ["https://img/g.jpg"]},
                ],
            }
            cnt = append_to_gist.record_pending_master_updates(
                pending_path, "master_1", "x", upd1, {"alice", "ghost"}, existing_users_before={"alice", "ghost"}
            )
            self.assertEqual(cnt, 2)

            # 2. 新規候補ユーザー newcand を追加記録
            upd2 = {
                "user_gists": {
                    "newcand": {"gist_id": "g_new", "priority_updated_at": 300, "is_candidate": True, "last_media_updated_at": 300},
                },
                "tweets": [
                    {"id_str": "30", "username": "newcand", "media_urls": ["https://img/n.jpg"]},
                ],
            }
            cnt = append_to_gist.record_pending_master_updates(
                pending_path, "master_1", "x", upd2, {"newcand"}, existing_users_before={"alice", "ghost"}
            )
            self.assertEqual(cnt, 3)
            self.assertEqual(append_to_gist.count_pending_master_updates(pending_path), 3)

            # 最新 Master Gist: ghost は削除済み、alice と bob には並列分類で cats が付与されている
            latest_master = {
                "user_screen_name": "master",
                "user_gists": {
                    "alice": {
                        "gist_id": "g_alice",
                        "priority_updated_at": 0,
                        "last_media_updated_at": 100,
                        "cats": ["anime"],
                        "cat_thumbs": {"anime": "https://img/a_cat.jpg"},
                    },
                    "bob": {
                        "gist_id": "g_bob",
                        "priority_updated_at": 0,
                        "cats": ["real"],
                    },
                },
                "tweets": [
                    {"id_str": "10", "username": "alice", "media_urls": ["https://img/a_old.jpg"]},
                    {"id_str": "20", "username": "bob", "media_urls": ["https://img/b.jpg"]},
                ],
            }

            # 3. 書き込み失敗時は保留ファイルが消えないこと（次回起動時リカバリ用）
            with patch("append_to_gist.fetch_gist_data", return_value=("data.json", latest_master)), \
                 patch("append_to_gist.write_master_gist_safely", side_effect=RuntimeError("network down")):
                with self.assertRaises(RuntimeError):
                    append_to_gist.flush_pending_master_updates(pending_path, master_gist_id="master_1", platform="x")
            self.assertTrue(os.path.exists(pending_path))

            # 4. 正常フラッシュ時は1回の書き込みで alice更新(cats温存)・newcand追加・bob維持・ghost復活防止され、ファイル削除
            written = {}
            def _capture_write(gid, fn, data, path, **kwargs):
                written["gid"] = gid
                written["data"] = data

            with patch("append_to_gist.fetch_gist_data", return_value=("data.json", latest_master)), \
                 patch("append_to_gist.write_master_gist_safely", side_effect=_capture_write):
                flushed = append_to_gist.flush_pending_master_updates(
                    pending_path, master_gist_id="master_1", platform="x"
                )
            self.assertEqual(flushed, 2)  # alice + newcand (ghost は削除済みのためスキップ)
            self.assertFalse(os.path.exists(pending_path))
            ug = written["data"]["user_gists"]
            self.assertEqual(ug["alice"]["last_media_updated_at"], 200)
            self.assertEqual(ug["alice"]["cats"], ["anime"])
            self.assertEqual(ug["alice"]["cat_thumbs"], {"anime": "https://img/a_cat.jpg"})
            self.assertEqual(ug["bob"]["cats"], ["real"])
            self.assertIn("newcand", ug)
            self.assertTrue(ug["newcand"]["is_candidate"])
            self.assertNotIn("ghost", ug)
            tweet_ids = {t["username"]: t["id_str"] for t in written["data"]["tweets"]}
            self.assertEqual(tweet_ids, {"alice": "11", "bob": "20", "newcand": "30"})

    def test_extract_x_media_count_and_persist_counts_in_master_gist(self):
        """UserByScreenName の tweet_counts.media_tweets 抽出と Master Gist への media_count/post_count/x_media_count 保存を検証"""
        import extract_media

        # 2026 新スキーマ (tweet_counts.media_tweets)
        payload_new = {
            "data": {
                "user": {
                    "result": {
                        "core": {"screen_name": "Alice"},
                        "tweet_counts": {"media_tweets": 850, "tweets": 2000},
                    }
                }
            }
        }
        self.assertEqual(
            extract_media.extract_x_media_count_from_user_payload(payload_new, expected_user="alice"),
            850,
        )
        # 別ユーザーの応答は誤取得しない
        self.assertIsNone(
            extract_media.extract_x_media_count_from_user_payload(payload_new, expected_user="bob")
        )

        # 旧スキーマフォールバック (legacy.media_count)
        payload_legacy = {
            "data": {"user": {"result": {"legacy": {"screen_name": "Alice", "media_count": 321}}}}
        }
        self.assertEqual(
            extract_media.extract_x_media_count_from_user_payload(payload_legacy, expected_user="alice"),
            321,
        )

        # process_multi_user_append が media_count / post_count / x_media_count を Master Gist に記録すること
        master_data = {
            "user_screen_name": "master",
            "user_gists": {"alice": {"gist_id": "g_alice", "priority_updated_at": 0}},
            "tweets": [],
        }
        prefetched = {
            "g_alice": {
                "filename": "data.json",
                "data": {
                    "users": {
                        "alice": {
                            "tweets": [
                                {"id_str": "1", "username": "alice", "media_urls": ["https://img/1a.jpg", "https://img/1b.jpg"]},
                            ]
                        }
                    }
                },
                "is_modified": False,
            }
        }
        incoming = [
            {
                "id_str": "2",
                "username": "alice",
                "media_urls": ["https://img/2_thumb.jpg"],
                "video_urls": ["https://vid/2.mp4"],
            }
        ]
        with patch("append_to_gist.subprocess.run"):
            res = append_to_gist.process_multi_user_append(
                master_data,
                incoming,
                initial_gist_cache=prefetched,
                observed_x_media_counts_by_user={"alice": 850},
            )
        entry = res["user_gists"]["alice"]
        self.assertEqual(entry["media_count"], 3)   # 2枚 + 動画1本
        self.assertEqual(entry["post_count"], 2)    # 2投稿
        self.assertEqual(entry["x_media_count"], 850)

    def test_write_master_gist_safely_retries_409_with_refetch_and_remerge(self):
        """HTTP 409 競合時に最新 Master Gist を再取得・対象ユーザー差分だけ再マージしてリトライ成功し、競合相手の更新を温存する"""
        initial_payload = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {"gist_id": "g_a", "priority_updated_at": 0, "media_count": 20},
                "bob": {"gist_id": "g_b", "priority_updated_at": 0},
            },
            "tweets": [
                {"id_str": "101", "username": "alice", "media_urls": ["https://img/a_new.jpg"]},
                {"id_str": "200", "username": "bob", "media_urls": ["https://img/b_old.jpg"]},
            ],
        }
        # 1回目 409 の間に別プロセス（分類バッチ等）が bob に cats を追加し、charlie も追加した最新 Master Gist
        concurrent_latest = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {"gist_id": "g_a", "priority_updated_at": 0, "media_count": 10},
                "bob": {"gist_id": "g_b", "priority_updated_at": 0, "cats": ["real"]},
                "charlie": {"gist_id": "g_c", "priority_updated_at": 0},
            },
            "tweets": [
                {"id_str": "100", "username": "alice", "media_urls": ["https://img/a_old.jpg"]},
                {"id_str": "200", "username": "bob", "media_urls": ["https://img/b_old.jpg"]},
                {"id_str": "300", "username": "charlie", "media_urls": ["https://img/c.jpg"]},
            ],
        }

        uploaded_payloads = []
        call_count = {"n": 0}

        def fake_run(cmd, capture_output=True, text=True):
            call_count["n"] += 1
            with open(cmd[-1], "r", encoding="utf-8") as f:
                uploaded_payloads.append(json.load(f))
            res = MagicMock()
            if call_count["n"] == 1:
                res.returncode = 1
                res.stderr = "HTTP 409: Gist cannot be updated. (https://api.github.com/gists/master_1)"
                res.stdout = ""
            else:
                res.returncode = 0
                res.stderr = ""
                res.stdout = ""
            return res

        with tempfile.TemporaryDirectory() as tmpdir:
            mirror_path = os.path.join(tmpdir, "data.json")
            with patch("append_to_gist.subprocess.run", side_effect=fake_run), \
                 patch("append_to_gist.fetch_gist_data", return_value=("data.json", concurrent_latest)) as mock_fetch:
                append_to_gist.write_master_gist_safely(
                    "master_1",
                    "data.json",
                    initial_payload,
                    mirror_path,
                    touched_users=["alice"],
                    platform="x",
                    max_attempts=3,
                    base_delay=0.0,
                )

            self.assertEqual(call_count["n"], 2)
            mock_fetch.assert_called_once_with("master_1")
            self.assertEqual(len(uploaded_payloads), 2)
            # 2回目のアップロードでは alice の更新を反映しつつ、競合相手の bob.cats と charlie が温存されている
            final_ug = uploaded_payloads[1]["user_gists"]
            self.assertEqual(final_ug["alice"]["media_count"], 20)
            self.assertEqual(final_ug["bob"]["cats"], ["real"])
            self.assertIn("charlie", final_ug)
            # ローカルミラーも再マージ後ペイロードで保存されている
            with open(mirror_path, "r", encoding="utf-8") as f:
                mirrored = json.load(f)
            self.assertEqual(mirrored["user_gists"]["bob"]["cats"], ["real"])
            self.assertIn("charlie", mirrored["user_gists"])

    def test_write_master_gist_safely_does_not_retry_non_transient_error(self):
        """HTTP 401/404 等の非一時エラーはリトライせず即座に RuntimeError を送出する"""
        payload = {"user_screen_name": "Master", "user_gists": {}, "tweets": []}
        res = MagicMock(returncode=1, stderr="HTTP 401: Bad credentials", stdout="")
        with tempfile.TemporaryDirectory() as tmpdir:
            mirror_path = os.path.join(tmpdir, "data.json")
            with patch("append_to_gist.subprocess.run", return_value=res) as mock_run:
                with self.assertRaises(RuntimeError) as ctx:
                    append_to_gist.write_master_gist_safely(
                        "master_1",
                        "data.json",
                        payload,
                        mirror_path,
                        touched_users=["alice"],
                        max_attempts=4,
                        base_delay=0.0,
                    )
            self.assertEqual(mock_run.call_count, 1)
            self.assertIn("401", str(ctx.exception))

    def test_write_master_gist_safely_raises_after_exhausting_409_retries(self):
        """HTTP 409 が max_attempts 回連続した場合は RuntimeError を送出する"""
        payload = {
            "user_screen_name": "Master",
            "user_gists": {"alice": {"gist_id": "g_a", "priority_updated_at": 0}},
            "tweets": [],
        }
        res = MagicMock(returncode=1, stderr="HTTP 409: Gist cannot be updated.", stdout="")
        with tempfile.TemporaryDirectory() as tmpdir:
            mirror_path = os.path.join(tmpdir, "data.json")
            with patch("append_to_gist.subprocess.run", return_value=res) as mock_run, \
                 patch("append_to_gist.fetch_gist_data", return_value=("data.json", payload)):
                with self.assertRaises(RuntimeError) as ctx:
                    append_to_gist.write_master_gist_safely(
                        "master_1",
                        "data.json",
                        payload,
                        mirror_path,
                        touched_users=["alice"],
                        max_attempts=3,
                        base_delay=0.0,
                    )
            self.assertEqual(mock_run.call_count, 3)
            self.assertIn("409", str(ctx.exception))

    def test_migration_defers_old_shared_gist_cleanup_until_after_master_update(self):
        """共有Gistから単独Gistへ移行時、deferred_child_updates が渡されれば旧共有Gist削除を保留する"""
        make_tweets = lambda prefix, n: [
            {
                "id_str": f"{prefix}_{i}",
                "username": prefix,
                "created_at": "2026-12-10 10:00:00 JST",
                "media_urls": [f"https://img/{prefix}_{i}.jpg"],
            }
            for i in range(n)
        ]
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {"gist_id": "g_shared", "priority_updated_at": 100},
                "bob": {"gist_id": "g_shared", "priority_updated_at": 50},
            },
            "tweets": [],
        }
        shared_data = {
            "users": {
                "alice": {"tweets": make_tweets("alice", 1500)},
                "bob": {"tweets": make_tweets("bob", 400)},
            }
        }
        incoming = make_tweets("alice_new", 300)
        for t in incoming:
            t["username"] = "alice"

        deferred = {}
        with patch("append_to_gist.fetch_gist_data", return_value=("data.json", shared_data)), \
             patch("append_to_gist.create_gist_for_user", return_value="g_new_alice") as mock_create, \
             patch("append_to_gist.subprocess.run") as mock_run:
            result = append_to_gist.process_multi_user_append(
                master_data,
                incoming,
                deferred_child_updates=deferred,
            )

        mock_create.assert_called_once()
        # process_multi_user_append 内では旧共有Gistに対する gh gist edit を実行しない
        mock_run.assert_not_called()
        self.assertEqual(result["user_gists"]["alice"]["gist_id"], "g_new_alice")
        self.assertIn("g_shared", deferred)
        self.assertNotIn("alice", deferred["g_shared"]["data"]["users"])
        self.assertIn("bob", deferred["g_shared"]["data"]["users"])

    def test_main_migration_commits_master_before_cleaning_old_shared_gist_even_with_pending_file(self):
        """移行発生時は --pending-master-file 指定時でも Master Gist を即時更新し、完了後に旧共有Gistを掃除する"""
        make_tweets = lambda prefix, n: [
            {
                "id_str": f"{prefix}_{i}",
                "username": prefix,
                "created_at": "2026-12-10 10:00:00 JST",
                "media_urls": [f"https://img/{prefix}_{i}.jpg"],
            }
            for i in range(n)
        ]
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {"gist_id": "g_shared", "priority_updated_at": 100},
                "bob": {"gist_id": "g_shared", "priority_updated_at": 50},
            },
            "tweets": [],
        }
        shared_data = {
            "users": {
                "alice": {"tweets": make_tweets("alice", 1500)},
                "bob": {"tweets": make_tweets("bob", 400)},
            }
        }
        incoming = make_tweets("alice_new", 300)
        for t in incoming:
            t["username"] = "alice"

        call_order = []

        def fake_fetch_gist(gid):
            if gid == "master_1":
                return "data.json", json.loads(json.dumps(master_data))
            if gid == "g_shared":
                return "data.json", json.loads(json.dumps(shared_data))
            raise AssertionError(f"Unexpected gist id: {gid}")

        def fake_create(user, tweets):
            call_order.append(("create_new_gist", user, len(tweets)))
            return "g_new_alice"

        def fake_write_master(gist_id, gist_filename, final_output, local_asset_path, **kwargs):
            call_order.append(("write_master", final_output["user_gists"]["alice"]["gist_id"]))

        def fake_flush_child(updates):
            if updates:
                call_order.append(("flush_old_shared", sorted(updates.keys())))

        with tempfile.TemporaryDirectory() as tmpdir:
            pending_file = os.path.join(tmpdir, "pending.json")
            # 事前に alice (古い gist_id) と carol が保留ファイルにある状態を模擬
            with open(pending_file, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "gist_id": "master_1",
                        "platform": "x",
                        "entries": {
                            "alice": {"gist_id": "g_shared", "priority_updated_at": 100},
                            "carol": {"gist_id": "g_carol", "priority_updated_at": 200},
                        },
                        "tweets": {"alice": [{"id_str": "old"}], "carol": [{"id_str": "c1"}]},
                        "was_existing": {"alice": True, "carol": True},
                    },
                    f,
                )

            argv = [
                "append_to_gist.py",
                "-g", "master_1",
                "-u", "alice",
                "--skip-extract",
                "--skip-queue-check",
                "--pending-master-file", pending_file,
            ]
            with patch.object(sys, "argv", argv), \
                 patch("append_to_gist.fetch_gist_data", side_effect=fake_fetch_gist), \
                 patch("append_to_gist.parse_tweets_js", return_value=incoming), \
                 patch("append_to_gist.create_gist_for_user", side_effect=fake_create), \
                 patch("append_to_gist.write_master_gist_safely", side_effect=fake_write_master), \
                 patch("append_to_gist.flush_child_gist_updates", side_effect=fake_flush_child), \
                 patch("append_to_gist.write_fetch_result"):
                append_to_gist.main()

            self.assertEqual(
                call_order,
                [
                    ("create_new_gist", "alice", 1800),
                    ("write_master", "g_new_alice"),
                    ("flush_old_shared", ["g_shared"]),
                ],
            )
            # 保留ファイルから alice だけが除外され、carol は残っていること
            with open(pending_file, "r", encoding="utf-8") as f:
                remaining = json.load(f)
            self.assertNotIn("alice", remaining["entries"])
            self.assertIn("carol", remaining["entries"])

    def test_trim_child_gist_payload_and_flush_child_gist_error_handling(self):
        """子Gistがバイト上限超過時は古い投稿からトリミングされ、gh gist edit 失敗時は409リトライ・非一時エラーで例外送出すること"""
        tweets = [
            {
                "id_str": str(1000 - i),
                "full_text": f"@alice: {'x' * 200}",
                "media_urls": [f"https://pbs.twimg.com/media/{i}.jpg"],
            }
            for i in range(50)
        ]
        payload = {"users": {"alice": {"tweets": tweets}}}
        trimmed, json_str, trimmed_cnt = append_to_gist.trim_child_gist_payload_to_byte_limit(
            payload, max_bytes=3000
        )
        self.assertGreater(trimmed_cnt, 0)
        self.assertLessEqual(len(json_str.encode("utf-8")), 3000)
        kept = trimmed["users"]["alice"]["tweets"]
        self.assertEqual(kept[0]["id_str"], "1000")
        self.assertEqual(len(kept), 50 - trimmed_cnt)

        calls = {"n": 0}
        def fake_run_409(cmd, capture_output=True, text=True):
            calls["n"] += 1
            if calls["n"] == 1:
                return MagicMock(returncode=1, stderr="HTTP 409: Gist cannot be updated.", stdout="")
            return MagicMock(returncode=0, stderr="", stdout="")

        updates = {"child_1": {"filename": "data.json", "data": trimmed, "is_modified": True}}
        with patch("append_to_gist.subprocess.run", side_effect=fake_run_409):
            append_to_gist.flush_child_gist_updates(updates, max_attempts=3, base_delay=0.0)
        self.assertEqual(calls["n"], 2)

        fail_res = MagicMock(returncode=1, stderr="HTTP 422: Validation Failed", stdout="")
        with patch("append_to_gist.subprocess.run", return_value=fail_res):
            with self.assertRaises(RuntimeError) as ctx:
                append_to_gist.flush_child_gist_updates(updates, max_attempts=3, base_delay=0.0)
        self.assertIn("422", str(ctx.exception))

if __name__ == "__main__":
    unittest.main()
