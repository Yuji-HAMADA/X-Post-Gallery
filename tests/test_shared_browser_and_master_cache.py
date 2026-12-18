import asyncio
import copy
import json
import os
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))

import append_to_gist
import expand_timeline_candidates as etc
import shared_browser


class TestMasterCacheAndSharedBrowser(unittest.TestCase):
    def test_save_and_load_master_cache_file(self):
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {"alice": {"gist_id": "g_alice", "priority_updated_at": 100}},
            "tweets": [],
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            cache_path = os.path.join(tmpdir, "master_cache.json")
            self.assertTrue(
                append_to_gist.save_master_cache_file(cache_path, "master_1", "data.json", master_data)
            )

            loaded = append_to_gist.load_master_cache_file(cache_path, "master_1")
            self.assertIsNotNone(loaded)
            fname, data = loaded
            self.assertEqual(fname, "data.json")
            self.assertEqual(data["user_gists"]["alice"]["gist_id"], "g_alice")

            # Gist ID 不一致ならキャッシュミス扱い
            self.assertIsNone(append_to_gist.load_master_cache_file(cache_path, "other_master"))

            # 破損ファイルでも安全に None
            with open(cache_path, "w", encoding="utf-8") as f:
                f.write("{broken json")
            self.assertIsNone(append_to_gist.load_master_cache_file(cache_path, "master_1"))

    def test_main_with_master_cache_and_pending_master_skips_all_master_fetches(self):
        master_data = {
            "user_screen_name": "Master",
            "user_gists": {
                "alice": {"gist_id": "child_alice", "priority_updated_at": 100},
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
        new_tweet = {
            "id_str": "2000000000000000002",
            "username": "alice",
            "created_at": "2026-12-10 10:00:00 JST",
            "media_urls": ["https://img/2.jpg"],
        }

        with tempfile.TemporaryDirectory() as tmpdir:
            cache_path = os.path.join(tmpdir, "master_cache.json")
            pending_path = os.path.join(tmpdir, "pending_master.json")
            append_to_gist.save_master_cache_file(cache_path, "master_1", "data.json", master_data)

            fetched_ids = []

            def fake_fetch_gist(gist_id):
                fetched_ids.append(gist_id)
                if gist_id == "child_alice":
                    return "data.json", copy.deepcopy(child_data)
                raise AssertionError(f"Master Gist should not be fetched when cache + pending are active: {gist_id}")

            with patch.object(
                sys,
                "argv",
                [
                    "append_to_gist.py",
                    "-g",
                    "master_1",
                    "-u",
                    "alice",
                    "-n",
                    "200",
                    "-s",
                    "--skip-queue-check",
                    "--pending-master-file",
                    pending_path,
                    "--master-cache-file",
                    cache_path,
                ],
            ), patch.object(
                append_to_gist, "fetch_gist_data", side_effect=fake_fetch_gist
            ), patch.object(
                append_to_gist, "run_extraction"
            ), patch.object(
                append_to_gist, "read_observed_pinned_ids", return_value=None
            ), patch.object(
                append_to_gist, "read_observed_x_media_count", return_value=None
            ), patch.object(
                append_to_gist, "parse_tweets_js", return_value=[copy.deepcopy(new_tweet)]
            ), patch.object(
                append_to_gist, "flush_child_gist_updates"
            ), patch.object(
                append_to_gist, "write_fetch_result"
            ):
                append_to_gist.main()

            # Master Gist は一度もフェッチされず、子 Gist のみ取得されたこと
            self.assertEqual(fetched_ids, ["child_alice"])
            # pending ファイルに差分が記録され、ローカルキャッシュも最新サムネイルへ更新されたこと
            self.assertEqual(append_to_gist.count_pending_master_updates(pending_path), 1)
            _, updated_cached = append_to_gist.load_master_cache_file(cache_path, "master_1")
            self.assertEqual(updated_cached["tweets"][0]["id_str"], "2000000000000000002")

    def test_run_extraction_forwards_cdp_url_only_for_x(self):
        with patch("append_to_gist.subprocess.run") as mock_run:
            mock_run.return_value.returncode = 0
            args_x = MagicMock(
                platform="x",
                num=200,
                user="alice",
                stop_on_existing=True,
                max_no_new_scrolls=None,
                max_runtime=None,
                cdp_url="ws://127.0.0.1:12345/devtools/browser/abc",
            )
            append_to_gist.run_extraction(args_x, "/tmp/skip.txt")
            cmd_x = mock_run.call_args[0][0]
            self.assertIn("--cdp-url", cmd_x)
            self.assertIn("ws://127.0.0.1:12345/devtools/browser/abc", cmd_x)

            args_ig = MagicMock(
                platform="instagram",
                num=200,
                user="alice",
                stop_on_existing=True,
                max_no_new_scrolls=None,
                max_runtime=None,
                cdp_url="ws://127.0.0.1:12345/devtools/browser/abc",
            )
            append_to_gist.run_extraction(args_ig, "/tmp/skip.txt")
            cmd_ig = mock_run.call_args[0][0]
            self.assertNotIn("--cdp-url", cmd_ig)

    def test_expand_timeline_process_account_forwards_cache_and_cdp_url(self):
        with patch("expand_timeline_candidates.subprocess.run") as mock_run:
            mock_run.return_value.returncode = 0
            etc.process_account(
                "master_1",
                "alice",
                200,
                is_existing=True,
                platform="x",
                pending_master_file="/tmp/pending.json",
                master_cache_file="/tmp/cache.json",
                cdp_url="ws://127.0.0.1:54321/devtools/browser/xyz",
            )
            cmd = mock_run.call_args[0][0]
            self.assertIn("--master-cache-file", cmd)
            self.assertIn("/tmp/cache.json", cmd)
            self.assertIn("--cdp-url", cmd)
            self.assertIn("ws://127.0.0.1:54321/devtools/browser/xyz", cmd)

    def test_shared_chromium_server_cdp_reuse_and_cleanup(self):
        from playwright.async_api import async_playwright

        async def _run():
            with tempfile.TemporaryDirectory() as tmpdir:
                auth_path = os.path.join(tmpdir, "auth.json")
                with open(auth_path, "w", encoding="utf-8") as f:
                    json.dump(
                        {
                            "cookies": [
                                {
                                    "name": "auth_token",
                                    "value": "dummy_tok",
                                    "domain": ".x.com",
                                    "path": "/",
                                }
                            ]
                        },
                        f,
                    )

                async with async_playwright() as p:
                    server = shared_browser.SharedChromiumServer(
                        p.chromium.executable_path,
                        headless=True,
                    )
                    ws_url = server.start()
                    user_data_dir = server.user_data_dir
                    try:
                        self.assertTrue(ws_url.startswith("ws://127.0.0.1:"))
                        # Playwright に headless_shell が導入されている環境では軽量版が自動選択されること
                        if shared_browser.resolve_headless_shell_executable(p.chromium.executable_path):
                            self.assertTrue(server.using_headless_shell)
                        _, ctx1 = await shared_browser.connect_shared_cdp_context(
                            p, ws_url, auth_path=auth_path
                        )
                        p1 = await ctx1.new_page()
                        cdp_blocker = await shared_browser.enable_native_cdp_resource_blocking(ctx1, p1)
                        self.assertIsNotNone(cdp_blocker)
                        await cdp_blocker.detach()
                        await p1.set_content("<h1>parent</h1>")

                        # 2本目の接続で Cookie が共有され、子タブ終了後も親が生きていること
                        _, ctx2 = await shared_browser.connect_shared_cdp_context(
                            p, ws_url, auth_path=auth_path
                        )
                        cks = await ctx2.cookies("https://x.com")
                        self.assertTrue(any(c["name"] == "auth_token" for c in cks))
                        p2 = await ctx2.new_page()
                        await p2.set_content("<h1>child</h1>")
                        self.assertEqual(await p2.locator("h1").inner_text(), "child")
                        await p2.close()

                        self.assertEqual(await p1.locator("h1").inner_text(), "parent")
                        await p1.close()
                    finally:
                        server.close()

                    self.assertFalse(os.path.exists(user_data_dir))

        asyncio.run(_run())

    def test_lightweight_chromium_args_disables_image_decoding(self):
        self.assertIn("--blink-settings=imagesEnabled=false", shared_browser.LIGHTWEIGHT_CHROMIUM_ARGS)
        self.assertIn("--disable-dev-shm-usage", shared_browser.LIGHTWEIGHT_CHROMIUM_ARGS)
        self.assertIn("--disable-gpu", shared_browser.LIGHTWEIGHT_CHROMIUM_ARGS)
        self.assertIn("--no-sandbox", shared_browser.LIGHTWEIGHT_CHROMIUM_ARGS)

    def test_expand_timeline_parse_args_browser_restart_every(self):
        with patch.object(sys, "argv", ["expand_timeline_candidates.py"]):
            args = etc.parse_args()
            self.assertEqual(args.browser_restart_every, shared_browser.DEFAULT_BROWSER_RESTART_EVERY)
            self.assertEqual(args.browser_restart_every, 50)

        with patch.object(sys, "argv", ["expand_timeline_candidates.py", "--browser-restart-every", "0"]):
            args = etc.parse_args()
            self.assertEqual(args.browser_restart_every, 0)

    def test_restart_shared_cdp_session_replaces_server_and_cleans_old_dir(self):
        from playwright.async_api import async_playwright

        async def _run():
            with tempfile.TemporaryDirectory() as tmpdir:
                auth_path = os.path.join(tmpdir, "auth.json")
                with open(auth_path, "w", encoding="utf-8") as f:
                    json.dump(
                        {
                            "cookies": [
                                {
                                    "name": "auth_token",
                                    "value": "dummy_tok",
                                    "domain": ".x.com",
                                    "path": "/",
                                }
                            ]
                        },
                        f,
                    )

                async with async_playwright() as p:
                    old_server = shared_browser.SharedChromiumServer(
                        p.chromium.executable_path,
                        headless=True,
                    )
                    old_ws_url = old_server.start()
                    old_dir = old_server.user_data_dir
                    _, old_ctx = await shared_browser.connect_shared_cdp_context(
                        p, old_ws_url, auth_path=auth_path
                    )
                    old_page = await old_ctx.new_page()
                    handler = lambda resp: None
                    old_page.on("response", handler)

                    new_server = None
                    try:
                        (
                            new_server,
                            new_ws_url,
                            _,
                            new_ctx,
                            new_page,
                        ) = await etc.restart_shared_cdp_session(
                            p,
                            old_server=old_server,
                            old_page=old_page,
                            auth_path=auth_path,
                            headless=True,
                            response_handler=handler,
                        )
                        self.assertNotEqual(new_ws_url, old_ws_url)
                        self.assertFalse(os.path.exists(old_dir))
                        self.assertEqual(new_page.url, "about:blank")
                        cks = await new_ctx.cookies("https://x.com")
                        self.assertTrue(any(c["name"] == "auth_token" for c in cks))
                        await new_page.close()
                    finally:
                        if new_server is not None:
                            new_server.close()
                        elif os.path.exists(old_dir):
                            old_server.close()

        asyncio.run(_run())


if __name__ == "__main__":
    unittest.main()
