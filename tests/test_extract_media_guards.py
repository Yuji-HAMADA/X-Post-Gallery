import unittest
from unittest.mock import patch
import sys
import os

# scripts ディレクトリを path に追加
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts")))

from unittest.mock import MagicMock
try:
    import playwright
except ImportError:
    mock_playwright = MagicMock()
    sys.modules["playwright"] = mock_playwright
    sys.modules["playwright.async_api"] = mock_playwright.async_api

import extract_media
import append_to_gist

class TestExtractMediaGuards(unittest.TestCase):
    def test_extract_media_default_guards(self):
        """extract_media.py のデフォルトセーフティガード値が正しく設定されていること"""
        test_args = ["extract_media.py", "-u", "test_user"]
        with patch.object(sys, "argv", test_args):
            args = extract_media.parse_args()
            self.assertFalse(hasattr(args, "max_scrolls"))
            self.assertEqual(args.max_no_new_scrolls, 40)
            self.assertEqual(args.max_runtime, 7200)

    def test_extract_media_custom_guards(self):
        """extract_media.py のカスタムセーフティガード値が正しくパースされること"""
        test_args = [
            "extract_media.py",
            "-u", "test_user",
            "--max-no-new-scrolls", "20",
            "--max-runtime", "300",
        ]
        with patch.object(sys, "argv", test_args):
            args = extract_media.parse_args()
            self.assertEqual(args.max_no_new_scrolls, 20)
            self.assertEqual(args.max_runtime, 300)

    def test_append_to_gist_guard_options(self):
        """append_to_gist.py がガード引数を正しく受け取ること"""
        test_args = [
            "append_to_gist.py",
            "-g", "dummy_gist_id",
            "-u", "test_user",
            "--max-no-new-scrolls", "25",
            "--max-runtime", "400",
        ]
        with patch.object(sys, "argv", test_args):
            args = append_to_gist.parse_args()
            self.assertFalse(hasattr(args, "max_scrolls"))
            self.assertEqual(args.max_no_new_scrolls, 25)
            self.assertEqual(args.max_runtime, 400)

    @patch("subprocess.run")
    def test_run_extraction_passes_guards(self, mock_run):
        """run_extraction が extract_media.py にセーフティガード引数を伝搬すること"""
        mock_run.return_value.returncode = 0

        test_args = [
            "append_to_gist.py",
            "-g", "dummy_gist_id",
            "-u", "test_user",
            "--max-no-new-scrolls", "33",
            "--max-runtime", "555",
        ]
        with patch.object(sys, "argv", test_args):
            args = append_to_gist.parse_args()
            append_to_gist.run_extraction(args, "/tmp/dummy_skip_ids.txt")

            called_cmd = mock_run.call_args[0][0]
            self.assertNotIn("--max-scrolls", called_cmd)
            self.assertIn("--max-no-new-scrolls", called_cmd)
            self.assertIn("33", called_cmd)
            self.assertIn("--max-runtime", called_cmd)
            self.assertIn("555", called_cmd)

    def test_build_tweet_data_from_raw_photo(self):
        """raw_info から画像付きツイートデータが正しく構築されること"""
        import asyncio
        raw_info = {
            "origin_user": "test_user",
            "origin_status_id": "1234567890",
            "is_pinned": False,
            "raw_text": "Hello world",
            "photo_urls": ["https://pbs.twimg.com/media/abc?format=jpg"],
            "has_video": False,
            "timestamp": "2026-11-10T00:00:00.000Z"
        }
        mock_page = MagicMock()
        data = asyncio.run(extract_media.build_tweet_data_from_raw(mock_page, raw_info))
        self.assertIsNotNone(data)
        self.assertEqual(data["tweet"]["id_str"], "1234567890")
        self.assertEqual(data["tweet"]["full_text"], "@test_user: Hello world")
        self.assertEqual(len(data["tweet"]["entities"]["media"]), 1)
        self.assertEqual(data["tweet"]["entities"]["media"][0]["type"], "photo")
        self.assertEqual(data["is_pinned"], False)
        # UTC 00:00:00 -> JST 09:00:00
        self.assertEqual(data["tweet"]["created_at"], "2026-11-10 09:00:00 JST")

    def test_to_jst_timestamp(self):
        """to_jst_timestamp が ISO UTC 文字列を JST に変換すること"""
        self.assertEqual(extract_media.to_jst_timestamp("2026-11-10T15:30:00.000Z"), "2026-11-11 00:30:00 JST")
        self.assertEqual(extract_media.to_jst_timestamp("Tue Nov 24 22:04:39 +0000 2026"), "2026-11-25 07:04:39 JST")
        self.assertEqual(extract_media.to_jst_timestamp("2026-11-10 09:00:00 JST"), "2026-11-10 09:00:00 JST")
        self.assertEqual(extract_media.to_jst_timestamp(""), "")
        self.assertEqual(extract_media.to_jst_timestamp("invalid_date"), "invalid_date")

    def test_extract_tweets_from_graphql_payload(self):
        """UserOriginalsTimeline / UserTweets GraphQL から画像・動画・固定を抽出しRT/広告を除外すること"""
        self.assertTrue(extract_media.is_user_tweets_graphql_url(
            "https://x.com/i/api/graphql/ZFKu1DFS63hgrkLzR3Hsdw/UserOriginalsTimeline?variables=%7B%7D"
        ))
        payload = {
            "data": {
                "user": {
                    "result": {
                        "timeline": {
                            "timeline": {
                                "instructions": [
                                    {
                                        "type": "TimelinePinEntry",
                                        "entry": {
                                            "entryId": "tweet-100",
                                            "content": {
                                                "itemContent": {
                                                    "tweet_results": {
                                                        "result": {
                                                            "rest_id": "100",
                                                            "core": {"user_results": {"result": {"core": {"screen_name": "creator_x"}}}},
                                                            "legacy": {
                                                                "full_text": "pinned photo",
                                                                "created_at": "Tue Nov 24 00:00:00 +0000 2026",
                                                                "extended_entities": {
                                                                    "media": [{"type": "photo", "media_url_https": "https://pbs.twimg.com/media/pin.jpg&name=small"}]
                                                                },
                                                            },
                                                        }
                                                    }
                                                }
                                            },
                                        },
                                    },
                                    {
                                        "type": "TimelineAddEntries",
                                        "entries": [
                                            {
                                                "entryId": "tweet-200",
                                                "content": {
                                                    "itemContent": {
                                                        "tweet_results": {
                                                            "result": {
                                                                "rest_id": "200",
                                                                "core": {"user_results": {"result": {"core": {"screen_name": "creator_x"}}}},
                                                                "legacy": {
                                                                    "full_text": "video post",
                                                                    "created_at": "Tue Nov 24 15:00:00 +0000 2026",
                                                                    "extended_entities": {
                                                                        "media": [{
                                                                            "type": "video",
                                                                            "media_url_https": "https://pbs.twimg.com/media/poster.jpg",
                                                                            "video_info": {
                                                                                "variants": [
                                                                                    {"content_type": "video/mp4", "bitrate": 832000, "url": "https://video.twimg.com/low.mp4"},
                                                                                    {"content_type": "video/mp4", "bitrate": 2176000, "url": "https://video.twimg.com/hi.mp4"},
                                                                                ]
                                                                            },
                                                                        }]
                                                                    },
                                                                },
                                                            }
                                                        }
                                                    }
                                                },
                                            },
                                            {
                                                "entryId": "tweet-300",
                                                "content": {
                                                    "itemContent": {
                                                        "tweet_results": {
                                                            "result": {
                                                                "rest_id": "300",
                                                                "core": {"user_results": {"result": {"core": {"screen_name": "creator_x"}}}},
                                                                "legacy": {
                                                                    "full_text": "RT @other: skip me",
                                                                    "retweeted_status_result": {"result": {}},
                                                                    "extended_entities": {"media": [{"type": "photo", "media_url_https": "https://pbs.twimg.com/media/rt.jpg"}]},
                                                                },
                                                            }
                                                        }
                                                    }
                                                },
                                            },
                                            {
                                                "entryId": "promoted-tweet-400",
                                                "content": {"itemContent": {"promotedMetadata": {}, "tweet_results": {"result": {"rest_id": "400"}}}},
                                            },
                                            {
                                                "entryId": "cursor-bottom-1",
                                                "content": {"cursorType": "Bottom", "value": "CUR_NEXT"},
                                            },
                                        ],
                                    },
                                ]
                            }
                        }
                    }
                }
            }
        }

        records, tids, cursor = extract_media.extract_tweets_from_graphql_payload(payload, fallback_user="creator_x")
        self.assertEqual(cursor, "CUR_NEXT")
        self.assertEqual(tids, ["200"])
        self.assertEqual(len(records), 2)
        # 1. Pinned photo
        tid0, pin0, item0 = records[0]
        self.assertEqual(tid0, "100")
        self.assertTrue(pin0)
        self.assertEqual(item0["tweet"]["created_at"], "2026-11-24 09:00:00 JST")
        self.assertEqual(item0["tweet"]["entities"]["media"][0]["media_url_https"], "https://pbs.twimg.com/media/pin.jpg")
        # 2. Video (highest bitrate MP4 directly from GraphQL)
        tid1, pin1, item1 = records[1]
        self.assertEqual(tid1, "200")
        self.assertFalse(pin1)
        self.assertEqual(item1["tweet"]["created_at"], "2026-11-25 00:00:00 JST")
        self.assertEqual(
            item1["tweet"]["extended_entities"]["media"][0]["video_info"]["variants"][0]["url"],
            "https://video.twimg.com/hi.mp4",
        )

    def test_build_tweet_data_from_raw_no_media(self):
        """メディアがない場合は None が返ること"""
        import asyncio
        raw_info = {
            "origin_user": "test_user",
            "origin_status_id": "1234567890",
            "is_pinned": False,
            "raw_text": "No media tweet",
            "photo_urls": [],
            "has_video": False,
            "timestamp": "2026-11-10T00:00:00.000Z"
        }
        mock_page = MagicMock()
        data = asyncio.run(extract_media.build_tweet_data_from_raw(mock_page, raw_info))
        self.assertIsNone(data)

    def test_extract_article_js_ad_filtering(self):
        """EXTRACT_ARTICLE_JS がプロモーションテキストを除外し、placementTracking を持つ動画ポストは除外せず抽出すること"""
        import asyncio
        from playwright.async_api import async_playwright

        async def _run():
            async with async_playwright() as p:
                browser = await p.chromium.launch(headless=True)
                page = await browser.new_page()

                # 通常のツイート、プロモーションツイート、placementTrackingを含む動画ポスト
                await page.set_content('''
                    <article id="normal">
                        <time datetime="2026-11-15T00:00:00.000Z"><a href="/user1/status/100">now</a></time>
                        <div data-testid="tweetPhoto"><img src="https://pbs.twimg.com/media/test?format=jpg" /></div>
                        <div data-testid="tweetText">Normal tweet</div>
                    </article>
                    <article id="ad_promo_ja">
                        <time datetime="2026-11-15T00:00:00.000Z"><a href="/aduser/status/200">now</a></time>
                        <div data-testid="tweetPhoto"><img src="https://pbs.twimg.com/media/ad?format=jpg" /></div>
                        <div>プロモーション</div>
                    </article>
                    <article id="ad_promoted_en">
                        <time datetime="2026-11-15T00:00:00.000Z"><a href="/aduser2/status/300">now</a></time>
                        <div data-testid="tweetPhoto"><img src="https://pbs.twimg.com/media/ad2?format=jpg" /></div>
                        <span>Promoted</span>
                    </article>
                    <article id="video_placement_attr">
                        <time datetime="2026-11-15T00:00:00.000Z"><a href="/videouser/status/400">now</a></time>
                        <div data-testid="placementTracking">
                            <div data-testid="videoPlayer"></div>
                        </div>
                        <div data-testid="tweetText">Video tweet</div>
                    </article>
                ''')

                normal_el = await page.query_selector('#normal')
                promo_ja_el = await page.query_selector('#ad_promo_ja')
                promoted_en_el = await page.query_selector('#ad_promoted_en')
                video_placement_el = await page.query_selector('#video_placement_attr')

                res_normal = await normal_el.evaluate(extract_media.EXTRACT_ARTICLE_JS)
                res_promo_ja = await promo_ja_el.evaluate(extract_media.EXTRACT_ARTICLE_JS)
                res_promoted_en = await promoted_en_el.evaluate(extract_media.EXTRACT_ARTICLE_JS)
                res_video = await video_placement_el.evaluate(extract_media.EXTRACT_ARTICLE_JS)

                await browser.close()
                return res_normal, res_promo_ja, res_promoted_en, res_video

        normal, promo_ja, promo_en, video = asyncio.run(_run())
        self.assertIsNotNone(normal)
        self.assertEqual(normal["origin_user"], "user1")
        self.assertIsNone(promo_ja)
        self.assertIsNone(promo_en)
        self.assertIsNotNone(video)
        self.assertEqual(video["origin_user"], "videouser")
        self.assertEqual(video["origin_status_id"], "400")
        self.assertTrue(video["has_video"])

    def test_dismiss_modals_skips_hidden_buttons_and_uses_short_timeout(self):
        """dismiss_modals が非表示ボタンのクリックをスキップし、可視ボタンには短い timeout を渡すこと"""
        import asyncio
        from unittest.mock import AsyncMock

        hidden_btn = MagicMock()
        hidden_btn.is_visible = AsyncMock(return_value=False)
        hidden_btn.click = AsyncMock()

        visible_btn = MagicMock()
        visible_btn.is_visible = AsyncMock(return_value=True)
        visible_btn.click = AsyncMock()

        async def _qs(selector):
            if "プロフィールを表示" in selector:
                return hidden_btn
            if "app-bar-close" in selector:
                return visible_btn
            return None

        page = MagicMock()
        page.query_selector = AsyncMock(side_effect=_qs)
        page.keyboard.press = AsyncMock()
        page.evaluate = AsyncMock()

        with patch("extract_media.asyncio.sleep", new=AsyncMock()):
            asyncio.run(extract_media.dismiss_modals(page, click_timeout_ms=1500))

        hidden_btn.click.assert_not_awaited()
        visible_btn.click.assert_awaited_once_with(timeout=1500)

    def test_wait_for_timeline_returns_immediately_when_graphql_ready(self):
        """GraphQL 直接抽出が既にデータ受信済みなら DOM 待機せず即 ready を返すこと"""
        import asyncio
        from unittest.mock import AsyncMock

        page = MagicMock()
        page.query_selector = AsyncMock(return_value=None)
        res = asyncio.run(
            extract_media.wait_for_timeline(page, timeout=25, is_ready_fn=lambda: True)
        )
        self.assertEqual(res, "ready")
        page.query_selector.assert_not_awaited()

    def test_extract_tweets_handles_timeline_replace_entry_cursor(self):
        """TimelineReplaceEntry で更新された Bottom カーソルも抽出できること"""
        payload = {
            "data": {
                "user": {
                    "result": {
                        "timeline_v2": {
                            "timeline": {
                                "instructions": [
                                    {
                                        "type": "TimelineReplaceEntry",
                                        "entry": {
                                            "entryId": "cursor-bottom-1",
                                            "content": {
                                                "cursorType": "Bottom",
                                                "value": "CURSOR_REPLACED_123",
                                            },
                                        },
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
        records, tids, bottom_cursor = extract_media.extract_tweets_from_graphql_payload(
            payload, fallback_user="alice"
        )
        self.assertEqual(records, [])
        self.assertEqual(tids, [])
        self.assertEqual(bottom_cursor, "CURSOR_REPLACED_123")

    def test_graphql_timeline_tracker_end_detection_and_error_safety(self):
        """GraphQLTimelineTracker が真の終端・エラー・カーソル有無・進行中リクエストを正確に判定すること"""
        tracker = extract_media.GraphQLTimelineTracker()
        self.assertIsNone(tracker.confirmed_end_reason())

        # 通常ページ1: 新規IDと新カーソルあり -> 未終端
        tracker.on_request_start()
        tracker.on_response_200(["101", "102"], "CUR_1")
        self.assertEqual(tracker.inflight_requests, 0)
        self.assertIsNone(tracker.confirmed_end_reason(stall_count=0))
        self.assertIn("has_bottom_cursor=yes", tracker.summary())

        # GraphQL errors を含む応答は終端と誤判定しない
        tracker.on_request_start()
        tracker.on_response_200([], None, has_graphql_errors=True)
        self.assertEqual(tracker.http_error_count, 1)
        self.assertIsNone(tracker.confirmed_end_reason(stall_count=2))

        # 2回連続で新規ID 0件 -> empty_pages で終端確定
        tracker.on_response_200([], "CUR_2")
        self.assertIsNone(tracker.confirmed_end_reason(stall_count=0))
        tracker.on_response_200([], "CUR_3")
        self.assertEqual(tracker.confirmed_end_reason(stall_count=0), "empty_pages")

        # bottom_cursor=None の最終ページ: stall_count=0 では継続、stall_count=1 で no_bottom_cursor 確定
        t2 = extract_media.GraphQLTimelineTracker()
        t2.on_response_200(["201"], None)
        self.assertIsNone(t2.confirmed_end_reason(stall_count=0))
        self.assertEqual(t2.confirmed_end_reason(stall_count=1), "no_bottom_cursor")

        # 失敗カウントが負にならないこと
        t2.on_request_failed()
        self.assertEqual(t2.inflight_requests, 0)

    def test_click_timeline_retry_button_clicks_visible_retry_only(self):
        """タイムライン内の可視『やり直す / Retry』ボタンのみをクリックすること"""
        import asyncio
        from unittest.mock import AsyncMock

        hidden_btn = MagicMock()
        hidden_btn.is_visible = AsyncMock(return_value=False)
        hidden_btn.click = AsyncMock()

        visible_btn = MagicMock()
        visible_btn.is_visible = AsyncMock(return_value=True)
        visible_btn.click = AsyncMock()

        async def _qs(selector):
            if "やり直す" in selector:
                return hidden_btn
            if "Retry" in selector:
                return visible_btn
            return None

        page = MagicMock()
        page.query_selector = AsyncMock(side_effect=_qs)
        clicked = asyncio.run(extract_media.click_timeline_retry_button(page, click_timeout_ms=1000))
        self.assertTrue(clicked)
        hidden_btn.click.assert_not_awaited()
        visible_btn.click.assert_awaited_once_with(timeout=1000)

    def test_perform_timeline_scroll_jiggles_and_clicks_retry_on_stall(self):
        """ストール時はモーダル解除・Retry確認・上戻し→最下部スクロールの揺さぶりを行うこと"""
        import asyncio
        from unittest.mock import AsyncMock

        page = MagicMock()
        page.evaluate = AsyncMock()
        page.mouse.wheel = AsyncMock()
        page.keyboard.press = AsyncMock()

        with patch("extract_media.dismiss_modals", new=AsyncMock()) as mock_dismiss, \
             patch("extract_media.click_timeline_retry_button", new=AsyncMock(return_value=True)) as mock_retry, \
             patch("extract_media.asyncio.sleep", new=AsyncMock()):
            clicked = asyncio.run(
                extract_media.perform_timeline_scroll(page, stall_count=1, graphql_mode_active=True)
            )

        self.assertTrue(clicked)
        mock_dismiss.assert_awaited_once_with(page)
        mock_retry.assert_awaited_once_with(page)
        eval_calls = [c.args[0] for c in page.evaluate.await_args_list]
        self.assertEqual(eval_calls[0], "window.scrollBy(0, -600)")
        self.assertEqual(eval_calls[1], "window.scrollTo(0, document.body.scrollHeight)")

    def test_wait_after_scroll_wakes_immediately_on_new_response_during_stall(self):
        """ストール回復待機中に GraphQL 応答が到着した場合はバックオフ満了を待たず即復帰すること"""
        import asyncio
        from unittest.mock import AsyncMock

        tracker = extract_media.GraphQLTimelineTracker()
        tracker.responses_count = 5
        page = MagicMock()
        page.query_selector = AsyncMock(return_value=None)

        # prev_responses=4 < tracker.responses_count=5 なので即復帰する
        with patch("extract_media.asyncio.sleep", new=AsyncMock()) as mock_sleep:
            asyncio.run(
                extract_media.wait_after_scroll(
                    page,
                    stall_count=3,
                    graphql_mode_active=True,
                    gql_tracker=tracker,
                    prev_responses=4,
                    has_queued_records_fn=lambda: False,
                    is_rate_limited_fn=lambda: False,
                    poll_interval=0.05,
                )
            )
        mock_sleep.assert_not_awaited()

    def test_next_no_new_scrolls_resets_while_skipping_known_posts_in_skip_mode(self):
        """スキップモードで既知投稿を通過中は no_new_scrolls がリセットされ40スクロールで途中終了しないこと"""
        # スキップモード: 既知投稿を通過したスクロールはカウンタをリセット
        self.assertEqual(
            extract_media.next_no_new_scrolls(
                39,
                added_new_count=0,
                saw_resumed=False,
                saw_skipped_known=True,
                stop_on_existing=False,
            ),
            0,
        )
        # スキップモード: 新規も既知投稿もない空振りスクロールは加算される
        self.assertEqual(
            extract_media.next_no_new_scrolls(
                39,
                added_new_count=0,
                saw_resumed=False,
                saw_skipped_known=False,
                stop_on_existing=False,
            ),
            40,
        )
        # stop_on_existing モードでは saw_skipped_known 単独でリセットしない
        self.assertEqual(
            extract_media.next_no_new_scrolls(
                5,
                added_new_count=0,
                saw_resumed=False,
                saw_skipped_known=True,
                stop_on_existing=True,
            ),
            6,
        )
        # 新規取得・再開済み範囲通過時はモードに関わらずリセット
        self.assertEqual(
            extract_media.next_no_new_scrolls(
                10,
                added_new_count=1,
                saw_resumed=False,
                saw_skipped_known=False,
                stop_on_existing=True,
            ),
            0,
        )
        self.assertEqual(
            extract_media.next_no_new_scrolls(
                10,
                added_new_count=0,
                saw_resumed=True,
                saw_skipped_known=False,
                stop_on_existing=True,
            ),
            0,
        )

    def test_fetch_all_args_and_unlimited_target_handling(self):
        """--fetch-all 指定時は2000件上限を解除し、stop_on_existing/from_scratch を無効化して -n 0 を渡すこと"""
        with patch.object(
            sys,
            "argv",
            ["append_to_gist.py", "-g", "dummy_gist", "-u", "alice", "--fetch-all", "-s", "--from-scratch"],
        ):
            args = append_to_gist.parse_args()
            self.assertTrue(args.fetch_all)
            self.assertEqual(args.num, 0)
            self.assertFalse(args.stop_on_existing)
            self.assertFalse(args.from_scratch)

        with patch("subprocess.run") as mock_run:
            mock_run.return_value.returncode = 0
            append_to_gist.run_extraction(args, "/tmp/dummy_skip_ids.txt")
            called_cmd = mock_run.call_args[0][0]
            self.assertIn("-n", called_cmd)
            self.assertEqual(called_cmd[called_cmd.index("-n") + 1], "0")
            self.assertNotIn("--stop-on-existing", called_cmd)

        # target_num == 0 は上限なし（常に False）
        self.assertFalse(extract_media.has_reached_target(0, 0))
        self.assertFalse(extract_media.has_reached_target(5000, 0))
        self.assertTrue(extract_media.has_reached_target(2000, 2000))
        self.assertEqual(extract_media.format_target_num(0), "all")
        self.assertEqual(extract_media.format_target_num(500), "500")

    def test_append_tweets_keeps_existing_and_sorts_newest_first_when_adding_older_posts(self):
        """全件取得で過去ポストを追記しても既存Gistポストを保持したまま新しい順に並ぶこと"""
        existing = [
            {
                "id_str": "2000000000000000000",
                "created_at": "2026-12-10 18:00:00 JST",
                "media_urls": ["https://img/newest.jpg"],
            },
            {
                # X上で削除済みで再取得されない既存ポスト
                "id_str": "1950000000000000000",
                "created_at": "2026-06-01 12:00:00 JST",
                "media_urls": ["https://img/deleted_on_x.jpg"],
            },
        ]
        older_fetched = [
            {
                "id_str": "1800000000000000000",
                "created_at": "2025-01-10 09:00:00 JST",
                "media_urls": ["https://img/older1.jpg"],
            },
            {
                "id_str": "1700000000000000000",
                "created_at": "2024-01-01 00:00:00 JST",
                "media_urls": ["https://img/oldest.jpg"],
            },
        ]

        merged = append_to_gist.append_tweets(existing, older_fetched)
        self.assertEqual(
            [t["id_str"] for t in merged],
            [
                "2000000000000000000",
                "1950000000000000000",
                "1800000000000000000",
                "1700000000000000000",
            ],
        )

    def test_network_diagnostics_records_main_status_and_filters_noise(self):
        """NetworkDiagnostics がメインHTTPステータスとX/CDNエラーを記録し、ERR_ABORTEDや外部ドメインを除外すること"""
        diag = extract_media.NetworkDiagnostics(max_errors=3)
        diag.record_navigation("initial", response=MagicMock(status=200))
        diag.record_navigation("reload", error=TimeoutError("Page.reload: Timeout 30000ms exceeded."))

        # 外部ドメイン・正常200・意図的遮断ERR_ABORTEDは記録しない
        diag.record_http_error(200, "https://x.com/alice")
        diag.record_http_error(500, "https://analytics.example.com/pixel")
        diag.record_request_failed("https://pbs.twimg.com/media/1.jpg", "net::ERR_ABORTED")

        # X / twimg のエラーのみ記録される
        diag.record_http_error(503, "https://x.com/i/api/graphql/abc/UserTweets?variables=1")
        diag.record_request_failed("https://abs.twimg.com/responsive-web/client-web/main.js", "net::ERR_TIMED_OUT")

        lines = diag.format_lines(gql_summary="responses=0, inflight=0, errors=1")
        joined = "\n".join(lines)
        self.assertIn("initial=200", joined)
        self.assertIn("reload=none", joined)
        self.assertIn("reload_err=Page.reload: Timeout 30000ms exceeded.", joined)
        self.assertIn("GraphQL summary: responses=0, inflight=0, errors=1", joined)
        self.assertIn("HTTP 503 https://x.com/i/api/graphql/abc/UserTweets", joined)
        self.assertIn("FAIL(net::ERR_TIMED_OUT) https://abs.twimg.com/responsive-web/client-web/main.js", joined)
        self.assertNotIn("ERR_ABORTED", joined)
        self.assertNotIn("analytics.example.com", joined)

    def test_user_originals_timeline_429_is_core_rate_limit_and_blocked_resources_ignored(self):
        """UserOriginalsTimeline の 429 をレート制限コア対象とみなし、遮断リソース失敗は診断から除外すること"""
        self.assertTrue(
            extract_media.is_core_x_rate_limit_url(
                "https://x.com/i/api/graphql/Rf7jALCjMzGchW8lPvEIEw/UserOriginalsTimeline?variables=%7B%7D"
            )
        )

        tracker = extract_media.GraphQLTimelineTracker()
        tracker.on_http_error(429)
        self.assertIn("last_status=429", tracker.summary())

        diag = extract_media.NetworkDiagnostics()
        diag.record_http_error(429, "https://x.com/i/api/graphql/abc/UserOriginalsTimeline?variables=1")
        # enable_fast_resource_blocking による route.abort() の net::ERR_FAILED は image/media/font なら除外
        for i in range(6):
            diag.record_request_failed(
                f"https://pbs.twimg.com/profile_images/{i}/a.jpg",
                "net::ERR_FAILED",
                resource_type="image",
            )
        diag.record_request_failed(
            "https://abs.twimg.com/fonts/x.woff2",
            "net::ERR_FAILED",
            resource_type="font",
        )
        # 一方、script/xhr の失敗は記録される
        diag.record_request_failed(
            "https://abs.twimg.com/responsive-web/client-web/main.js",
            "net::ERR_FAILED",
            resource_type="script",
        )
        joined = "\n".join(diag.format_lines())
        self.assertIn("HTTP 429 https://x.com/i/api/graphql/abc/UserOriginalsTimeline", joined)
        self.assertIn("main.js", joined)
        self.assertNotIn("profile_images", joined)
        self.assertNotIn("fonts/x.woff2", joined)

    def test_adaptive_rate_limit_pacer_measured_interval_slowdown_and_reset_wait(self):
        """AdaptiveRateLimitPacer が実測間隔下限・残枠連動減速・枯渇直前リセット待機を正しく計算すること"""
        import asyncio
        from unittest.mock import AsyncMock

        pacer = extract_media.AdaptiveRateLimitPacer(
            min_page_interval=1.6,
            slowdown_threshold=60,
            pause_threshold=5,
            safety_buffer=10,
            max_step_delay=12.0,
            reset_padding_sec=5.0,
            jitter_enabled=False,
        )

        # 1. 残枠に余裕がある間: 速すぎるとき(0.4s)だけ差分(1.2s)待機、十分遅いとき(2.0s)は0s
        pacer.update_from_headers(
            {
                "x-rate-limit-limit": "250",
                "x-rate-limit-remaining": "200",
                "x-rate-limit-reset": "2000",
            },
            mono_now=100.0,
        )
        delay_fast, mode_fast, _ = pacer.compute_delay(now_ts=1500.0, mono_now=100.4)
        self.assertEqual(mode_fast, "min_interval")
        self.assertAlmostEqual(delay_fast, 1.2, places=2)

        delay_slow, mode_slow, _ = pacer.compute_delay(now_ts=1500.0, mono_now=102.0)
        self.assertIsNone(mode_slow)
        self.assertEqual(delay_slow, 0.0)

        # 2. 残枠低下 (30/250, resetまで160s -> usable=20 -> target=8.0s, elapsed=1.0s -> 7.0s待機)
        pacer.update_from_headers(
            {
                "x-rate-limit-limit": "250",
                "x-rate-limit-remaining": "30",
                "x-rate-limit-reset": "1660",
            },
            mono_now=110.0,
        )
        delay_sd, mode_sd, _ = pacer.compute_delay(now_ts=1500.0, mono_now=111.0)
        self.assertEqual(mode_sd, "slowdown")
        self.assertAlmostEqual(delay_sd, 7.0, places=2)

        # 3. 枯渇直前 (4/250, resetまで180s -> 185s待機して新ウィンドウへ切替)
        pacer.update_from_headers(
            {
                "x-rate-limit-limit": "250",
                "x-rate-limit-remaining": "4",
                "x-rate-limit-reset": "1680",
            },
            mono_now=120.0,
        )
        delay_rst, mode_rst, _ = pacer.compute_delay(now_ts=1500.0, mono_now=120.5)
        self.assertEqual(mode_rst, "reset_wait")
        self.assertAlmostEqual(delay_rst, 185.0, places=2)

        # sleep_if_needed 実行後は remaining がクリアされること
        with patch.object(pacer, "compute_delay", return_value=(2.0, "reset_wait", "remaining=4/250, reset_in=1s")), \
             patch("extract_media.asyncio.sleep", new=AsyncMock()) as mock_sleep:
            slept = asyncio.run(pacer.sleep_if_needed())
        self.assertAlmostEqual(slept, 2.0, places=2)
        self.assertEqual(mock_sleep.await_count, 2)
        self.assertIsNone(pacer.remaining)

        # 4. ヘッダ欠損時も実測インターバル下限が効くこと
        pacer_no_hdr = extract_media.AdaptiveRateLimitPacer(min_page_interval=1.6, jitter_enabled=False)
        pacer_no_hdr.update_from_headers({}, mono_now=50.0)
        delay_fb, mode_fb, _ = pacer_no_hdr.compute_delay(now_ts=1500.0, mono_now=50.5)
        self.assertEqual(mode_fb, "min_interval")
        self.assertAlmostEqual(delay_fb, 1.1, places=2)

        # 5. CLI 引数パース確認
        with patch.object(sys, "argv", ["extract_media.py", "-u", "alice"]):
            self.assertAlmostEqual(extract_media.parse_args().min_page_interval, 1.6, places=2)
        with patch.object(sys, "argv", ["extract_media.py", "-u", "alice", "--min-page-interval", "2.5"]):
            self.assertAlmostEqual(extract_media.parse_args().min_page_interval, 2.5, places=2)

    def test_fetch_all_stops_at_max_storage_cap_20000(self):
        """全件取得 (target_num=0) でも保存上限 MAX_FETCH_ALL_TWEETS (20,000件) で停止判定になること"""
        self.assertEqual(extract_media.MAX_FETCH_ALL_TWEETS, 20000)
        self.assertEqual(extract_media.effective_target_limit(0), 20000)
        self.assertEqual(extract_media.effective_target_limit(500), 500)
        self.assertFalse(extract_media.has_reached_target(19999, 0))
        self.assertTrue(extract_media.has_reached_target(20000, 0))
        self.assertTrue(extract_media.has_reached_target(20500, 0))


if __name__ == "__main__":
    unittest.main()
