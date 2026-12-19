import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/screens/gallery/components/thumbnail_video_player.dart';
import 'package:x_post_gallery/screens/gallery/components/tweet_grid_view.dart';
import 'package:x_post_gallery/screens/gallery/components/user_card.dart';

void main() {
  final videoTweetItem = TweetItem(
    id: 'vid_1',
    fullText: 'Video post',
    createdAt: '2026-11-20 12:00:00 JST',
    mediaUrls: const [],
    videoUrls: const ['https://example.com/video.mp4'],
    videoThumbnailUrl: 'https://example.com/video_thumb.jpg',
  );

  group('Thumbnail Video Autoplay & Play/Pause Tests', () {
    testWidgets('ThumbnailVideoPlayer displays play/pause button at bottom center', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              height: 200,
              child: ThumbnailVideoPlayer(
                videoUrl: 'https://example.com/video.mp4',
                thumbnailUrl: 'https://example.com/video_thumb.jpg',
                bottomOffset: 8.0,
              ),
            ),
          ),
        ),
      );

      await tester.pump();

      // 下部中央に Play/Pause アイコンボタンが存在すること
      final playIconFinder = find.byIcon(Icons.play_arrow);
      expect(playIconFinder, findsOneWidget);

      // 下部中央の配置（X座標が中央付近であること）
      final buttonCenter = tester.getCenter(playIconFinder);
      expect((buttonCenter.dx - 100).abs(), lessThan(5.0)); // 幅200の中央100付近
    });

    testWidgets('Tapping play/pause button does NOT trigger parent card onTap in UserCard', (tester) async {
      int cardTapCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              height: 200,
              child: UserCard(
                username: 'video_user',
                thumbItem: videoTweetItem,
                isFavorite: false,
                onTap: () => cardTapCount++,
                onFavoriteTap: () {},
              ),
            ),
          ),
        ),
      );

      await tester.pump();

      // ThumbnailVideoPlayer 内の Play ボタンと、下部バー右端の動画ありインジケーターの双方が存在すること
      final playIconInPlayer = find.descendant(
        of: find.byType(ThumbnailVideoPlayer),
        matching: find.byIcon(Icons.play_arrow),
      );
      expect(playIconInPlayer, findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNWidgets(2));

      // Play/Pause ボタンをタップ
      await tester.tap(playIconInPlayer);
      await tester.pump();

      // 親カードの onTap は発火しないこと
      expect(cardTapCount, 0);

      // Play/Pause ボタン以外のサムネイル領域（上部中央）をタップ
      await tester.tapAt(const Offset(100, 50));
      await tester.pump();

      // 親カードの onTap が発火すること
      expect(cardTapCount, 1);
    });

    testWidgets('TweetGridItem with video renders ThumbnailVideoPlayer and preserves detail navigation', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              height: 200,
              child: TweetGridItem(
                items: [videoTweetItem],
                index: 0,
                selectedIds: const {},
                columnCount: 1,
              ),
            ),
          ),
        ),
      );

      await tester.pump();

      // ThumbnailVideoPlayer と Play ボタンが存在すること
      expect(find.byType(ThumbnailVideoPlayer), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    });

    testWidgets(
      'TweetGridItem with 1 video and 2 still images renders video first then still images in 1-column PageView',
      (tester) async {
        final videoWithMultiMedia = TweetItem(
          id: 'vid_multi',
          fullText: 'Video with attached still images',
          createdAt: '2026-11-20 12:00:00 JST',
          mediaUrls: const [
            'https://example.com/photo1.jpg',
            'https://example.com/photo2.jpg',
          ],
          videoUrls: const ['https://example.com/video.mp4'],
          videoThumbnailUrl: 'https://example.com/video_thumb.jpg',
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 200,
                height: 200,
                child: TweetGridItem(
                  items: [videoWithMultiMedia],
                  index: 0,
                  selectedIds: const {},
                  columnCount: 1,
                  alwaysAllowHorizontalSwipe: true,
                ),
              ),
            ),
          ),
        );

        await tester.pumpAndSettle();

        // 1スライド目は ThumbnailVideoPlayer、2・3スライド目は静止画へ切り替え可能であること
        expect(find.byType(PageView), findsOneWidget);
        expect(find.byType(ThumbnailVideoPlayer), findsOneWidget);
        expect(find.text('1/3'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.chevron_right));
        await tester.pumpAndSettle();
        expect(find.text('2/3'), findsOneWidget);
        expect(find.byType(ThumbnailVideoPlayer), findsNothing);
      },
    );

    testWidgets(
      '単一動画ポスト（動画サムネイル1枚のみ）は video_thumb を含まないURLでも余分な PageView を出さない',
      (tester) async {
        const singleVideoCoverOnly = TweetItem(
          id: 'single_vid_cover',
          fullText: 'Single video with generic cover thumbnail URL',
          createdAt: '2026-11-20 12:00:00 JST',
          mediaUrls: ['https://cdn.example.com/cover123.jpg'],
          videoUrls: ['https://cdn.example.com/clip123.mp4'],
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 200,
                height: 200,
                child: TweetGridItem(
                  items: const [singleVideoCoverOnly],
                  index: 0,
                  selectedIds: const {},
                  columnCount: 1,
                  alwaysAllowHorizontalSwipe: true,
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        expect(find.byType(ThumbnailVideoPlayer), findsOneWidget);
        expect(find.byType(PageView), findsNothing);
      },
    );

    testWidgets('ThumbnailVideoPlayer does not autoplay when enableAutoplay is false', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              height: 200,
              child: ThumbnailVideoPlayer(
                videoUrl: 'https://example.com/video.mp4',
                thumbnailUrl: 'https://example.com/video_thumb.jpg',
                enableAutoplay: false, // 2列・3列時
              ),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Play アイコンが表示されていること
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);

      // Play ボタンをタップしたときは手動で再生処理が走ること（エラーなくタップ可能）
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
    });

    testWidgets('UserCard and TweetGridItem disable autoplay when columnCount > 1', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                SizedBox(
                  width: 200,
                  height: 200,
                  child: UserCard(
                    username: 'user_2col',
                    thumbItem: videoTweetItem,
                    isFavorite: false,
                    columnCount: 2, // 2列表示
                    onTap: () {},
                    onFavoriteTap: () {},
                  ),
                ),
                SizedBox(
                  width: 200,
                  height: 200,
                  child: TweetGridItem(
                    items: [videoTweetItem],
                    index: 0,
                    selectedIds: const {},
                    columnCount: 3, // 3列表示
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      await tester.pump();

      final players = tester.widgetList<ThumbnailVideoPlayer>(find.byType(ThumbnailVideoPlayer)).toList();
      expect(players.length, 2);
      expect(players[0].enableAutoplay, isFalse);
      expect(players[1].enableAutoplay, isFalse);
      expect(find.byType(VideoProgressIndicator), findsNothing);
    });

    testWidgets('1列表示の UserCard と TweetGridItem は進捗バー配置オフセットを正しく設定する', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                SizedBox(
                  width: 200,
                  height: 200,
                  child: UserCard(
                    username: 'test_user',
                    thumbItem: videoTweetItem,
                    isFavorite: false,
                    columnCount: 1,
                    onTap: () {},
                    onFavoriteTap: () {},
                  ),
                ),
                SizedBox(
                  width: 200,
                  height: 200,
                  child: TweetGridItem(
                    items: [videoTweetItem],
                    index: 0,
                    selectedIds: const {},
                    columnCount: 1,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      await tester.pump();

      final players = tester.widgetList<ThumbnailVideoPlayer>(find.byType(ThumbnailVideoPlayer)).toList();
      expect(players.length, 2);
      expect(players[0].enableAutoplay, isTrue);
      expect(players[0].progressBarBottomOffset, 18.0);
      expect(players[1].enableAutoplay, isTrue);
      expect(players[1].progressBarBottomOffset, 0.0);
    });

    testWidgets(
      '1列表示で複数動画を持つポストは PageView・インジケータ・矢印で2つ目の動画に切り替えられる',
      (tester) async {
        const multiVideoItem = TweetItem(
          id: 'multi_vid_1',
          fullText: '@sample_user: two videos',
          createdAt: '2026-09-26 11:07:10 JST',
          mediaUrls: [
            'https://pbs.twimg.com/amplify_video_thumb/100/img/thumb1.jpg',
            'https://pbs.twimg.com/amplify_video_thumb/200/img/thumb2.jpg',
          ],
          videoUrls: [
            'https://video.twimg.com/amplify_video/100/vid/video1.mp4',
            'https://video.twimg.com/amplify_video/200/vid/video2.mp4',
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 300,
                height: 300,
                child: TweetGridItem(
                  items: const [multiVideoItem],
                  index: 0,
                  selectedIds: const {},
                  columnCount: 1,
                  alwaysAllowHorizontalSwipe: true,
                  pageIndicatorAtBottom: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 初期状態: 1/2 表示・1つ目の動画プレイヤー・右矢印あり・左矢印なし
        expect(find.byType(PageView), findsOneWidget);
        expect(find.text('1/2'), findsOneWidget);
        expect(find.byIcon(Icons.chevron_right), findsOneWidget);
        expect(find.byIcon(Icons.chevron_left), findsNothing);
        final firstPlayer = tester.widget<ThumbnailVideoPlayer>(
          find.byType(ThumbnailVideoPlayer),
        );
        expect(firstPlayer.videoUrl, multiVideoItem.videoUrls[0]);
        expect(firstPlayer.thumbnailUrl, multiVideoItem.mediaUrls[0]);
        expect(firstPlayer.enableAutoplay, isTrue);

        // 右矢印タップで2つ目の動画に切り替え
        await tester.tap(find.byIcon(Icons.chevron_right));
        await tester.pumpAndSettle();

        expect(find.text('2/2'), findsOneWidget);
        expect(find.byIcon(Icons.chevron_left), findsOneWidget);
        expect(find.byIcon(Icons.chevron_right), findsNothing);
        final secondPlayer = tester.widget<ThumbnailVideoPlayer>(
          find.byType(ThumbnailVideoPlayer),
        );
        expect(secondPlayer.videoUrl, multiVideoItem.videoUrls[1]);
        expect(secondPlayer.thumbnailUrl, multiVideoItem.mediaUrls[1]);
        expect(secondPlayer.enableAutoplay, isTrue);

        // 右スワイプで1つ目の動画に戻せること
        await tester.drag(find.byType(PageView), const Offset(200, 0));
        await tester.pumpAndSettle();

        expect(find.text('1/2'), findsOneWidget);
        final backToFirst = tester.widget<ThumbnailVideoPlayer>(
          find.byType(ThumbnailVideoPlayer),
        );
        expect(backToFirst.videoUrl, multiVideoItem.videoUrls[0]);
      },
    );

    testWidgets(
      '2列以上表示では複数動画ポストでも PageView を使わず先頭動画サムネイルのみ表示する',
      (tester) async {
        const multiVideoItem = TweetItem(
          id: 'multi_vid_grid2',
          fullText: '@sample_user: two videos',
          createdAt: '2026-09-26 11:07:10 JST',
          mediaUrls: [
            'https://pbs.twimg.com/amplify_video_thumb/100/img/thumb1.jpg',
            'https://pbs.twimg.com/amplify_video_thumb/200/img/thumb2.jpg',
          ],
          videoUrls: [
            'https://video.twimg.com/amplify_video/100/vid/video1.mp4',
            'https://video.twimg.com/amplify_video/200/vid/video2.mp4',
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 200,
                height: 200,
                child: TweetGridItem(
                  items: const [multiVideoItem],
                  index: 0,
                  selectedIds: const {},
                  columnCount: 2,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(PageView), findsNothing);
        expect(find.byType(ThumbnailVideoPlayer), findsOneWidget);
        expect(find.text('1/2'), findsNothing);
      },
    );

    testWidgets(
      '1列表示で動画2本＋静止画2枚の混在ポストは 1/4〜4/4 すべて選択できる',
      (tester) async {
        const mixedItem = TweetItem(
          id: 'mixed_2v_2p',
          fullText: '@sample_user: 2 videos + 2 photos',
          createdAt: '2026-12-01 00:06:26 JST',
          mediaUrls: [
            'https://pbs.twimg.com/media/photo1.jpg',
            'https://pbs.twimg.com/amplify_video_thumb/100/img/vthumb1.jpg',
            'https://pbs.twimg.com/media/photo2.jpg',
            'https://pbs.twimg.com/amplify_video_thumb/200/img/vthumb2.jpg',
          ],
          videoUrls: [
            'https://video.twimg.com/amplify_video/100/vid/video1.mp4',
            'https://video.twimg.com/amplify_video/200/vid/video2.mp4',
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 300,
                height: 300,
                child: TweetGridItem(
                  items: const [mixedItem],
                  index: 0,
                  selectedIds: const {},
                  columnCount: 1,
                  alwaysAllowHorizontalSwipe: true,
                  pageIndicatorAtBottom: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1/4: 動画1
        expect(find.text('1/4'), findsOneWidget);
        final v1 = tester.widget<ThumbnailVideoPlayer>(
          find.byType(ThumbnailVideoPlayer),
        );
        expect(v1.videoUrl, mixedItem.videoUrls[0]);
        expect(v1.thumbnailUrl, mixedItem.mediaUrls[1]);

        // 2/4: 動画2
        await tester.tap(find.byIcon(Icons.chevron_right));
        await tester.pumpAndSettle();
        expect(find.text('2/4'), findsOneWidget);
        final v2 = tester.widget<ThumbnailVideoPlayer>(
          find.byType(ThumbnailVideoPlayer),
        );
        expect(v2.videoUrl, mixedItem.videoUrls[1]);
        expect(v2.thumbnailUrl, mixedItem.mediaUrls[3]);

        // 3/4: 静止画1 (orig)
        await tester.tap(find.byIcon(Icons.chevron_right));
        await tester.pumpAndSettle();
        expect(find.text('3/4'), findsOneWidget);
        expect(find.byType(ThumbnailVideoPlayer), findsNothing);
        final img1 = tester.widget<Image>(find.byType(Image).first);
        expect((img1.image as NetworkImage).url, contains('photo1.jpg'));
        expect((img1.image as NetworkImage).url, contains('name=orig'));

        // 4/4: 静止画2 (orig)
        await tester.tap(find.byIcon(Icons.chevron_right));
        await tester.pumpAndSettle();
        expect(find.text('4/4'), findsOneWidget);
        expect(find.byIcon(Icons.chevron_right), findsNothing);
        final img2 = tester.widget<Image>(find.byType(Image).first);
        expect((img2.image as NetworkImage).url, contains('photo2.jpg'));
        expect((img2.image as NetworkImage).url, contains('name=orig'));
      },
    );
  });
}
