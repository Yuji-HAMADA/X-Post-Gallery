import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/models/gallery_tab.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/screens/gallery/components/tweet_grid_view.dart';
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
import 'package:x_post_gallery/screens/gallery/latest_gallery_feed_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

const _transparentPng = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49,
  0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06,
  0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44,
  0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D,
  0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42,
  0x60, 0x82,
];

class _MockHttpClient extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _MockHttpClientRequest();

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _MockHttpClientRequest();
}

class _MockHttpClientRequest extends Fake implements HttpClientRequest {
  @override
  final HttpHeaders headers = _MockHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _MockHttpClientResponse();
}

class _MockHttpHeaders extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
}

class _MockHttpClientResponse extends Fake implements HttpClientResponse {
  @override
  int get statusCode => 200;

  @override
  int get contentLength => _transparentPng.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.fromIterable([_transparentPng]).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

class _TestHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _MockHttpClient();
}

class _StubRepo extends GalleryRepository {
  final GalleryData data;
  final Map<String, List<TweetItem>> userItems;
  final List<String> fetchedGistIds = [];

  _StubRepo({required this.data, required this.userItems});

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    fetchedGistIds.add(gistId);
    return data;
  }

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async {
    fetchedGistIds.add(gistId);
    return List<TweetItem>.from(userItems[username] ?? const []);
  }
}

class _StubGitHubService extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
    'exists': true,
    'updatedAt': '2026-12-19T00:00:00Z',
  };
}

Widget _wrapApp(GalleryViewModel vm, Widget home) {
  return ChangeNotifierProvider<GalleryViewModel>.value(
    value: vm,
    child: MaterialApp(
      locale: const Locale('ja'),
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: home,
    ),
  );
}

void main() {
  setUpAll(() {
    HttpOverrides.global = _TestHttpOverrides();
  });

  tearDownAll(() {
    HttpOverrides.global = null;
  });

  group('LatestGalleryFeedPage & GalleryPage 最新順1列表示モード', () {
    testWidgets('複数アカウントの投稿を厳密に新しい順で1列表示する（All モード）', (tester) async {
      SharedPreferences.setMockInitialValues({});
      dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_1');

      final repo = _StubRepo(
        data: GalleryData(
          userName: 'Master',
          items: const [
            TweetItem(
              id: 'a2',
              fullText: '@alice: newest',
              createdAt: '2026-12-19 10:00:00 JST',
              mediaUrls: ['https://example.com/a2.jpg'],
              username: 'alice',
            ),
            TweetItem(
              id: 'b2',
              fullText: '@bob: second',
              createdAt: '2026-12-19 09:00:00 JST',
              mediaUrls: ['https://example.com/b2.jpg'],
              username: 'bob',
            ),
            TweetItem(
              id: 'c1',
              fullText: '@carol: older',
              createdAt: '2026-12-18 12:00:00 JST',
              mediaUrls: ['https://example.com/c1.jpg'],
              username: 'carol',
            ),
          ],
          userGists: const {
            'alice': 'g_alice',
            'bob': 'g_bob',
            'carol': 'g_carol',
          },
          userGistEntries: {
            'alice': const UserGistEntry(gistId: 'g_alice'),
            'bob': const UserGistEntry(gistId: 'g_bob'),
            'carol': const UserGistEntry(gistId: 'g_carol'),
          },
        ),
        userItems: const {
          'alice': [
            TweetItem(
              id: 'a2',
              fullText: '@alice: newest',
              createdAt: '2026-12-19 10:00:00 JST',
              mediaUrls: ['https://example.com/a2.jpg'],
              username: 'alice',
            ),
            TweetItem(
              id: 'a1',
              fullText: '@alice: middle',
              createdAt: '2026-12-19 08:00:00 JST',
              mediaUrls: ['https://example.com/a1.jpg'],
              username: 'alice',
            ),
          ],
          'bob': [
            TweetItem(
              id: 'b2',
              fullText: '@bob: second',
              createdAt: '2026-12-19 09:00:00 JST',
              mediaUrls: ['https://example.com/b2.jpg'],
              username: 'bob',
            ),
            TweetItem(
              id: 'b1',
              fullText: '@bob: oldest',
              createdAt: '2026-12-17 08:00:00 JST',
              mediaUrls: ['https://example.com/b1.jpg'],
              username: 'bob',
            ),
          ],
          'carol': [
            TweetItem(
              id: 'c1',
              fullText: '@carol: older',
              createdAt: '2026-12-18 12:00:00 JST',
              mediaUrls: ['https://example.com/c1.jpg'],
              username: 'carol',
            ),
          ],
        },
      );

      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubService(),
      );
      await vm.loadGallery('master_1');

      await tester.pumpWidget(
        _wrapApp(
          vm,
          const LatestGalleryFeedPage(
            usernames: ['carol', 'bob', 'alice'],
            title: '最新順（すべて） (ユーザー)',
            videosOnly: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final firstGridItem = tester.widgetList<TweetGridItem>(
        find.byType(TweetGridItem),
      ).first;
      expect(firstGridItem.columnCount, 1);
      // 厳密に新しい順: a2 (12/19 10:00) -> b2 (12/19 09:00) -> a1 (12/19 08:00) -> c1 (12/18 12:00) -> b1 (12/17 08:00)
      expect(
        firstGridItem.items.map((e) => e.id).toList(),
        ['a2', 'b2', 'a1', 'c1', 'b1'],
      );
    });

    testWidgets('Videos モードは動画投稿のみ新しい順で表示し、hasVideo=false アカウントをフェッチしない', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_1');

      final repo = _StubRepo(
        data: GalleryData(
          userName: 'Master',
          items: const [
            TweetItem(
              id: 'photo_u_1',
              fullText: '@photo_only: pic',
              createdAt: '2026-12-19 11:00:00 JST',
              mediaUrls: ['https://example.com/p.jpg'],
              username: 'photo_only',
            ),
            TweetItem(
              id: 'vid_a_1',
              fullText: '@vid_alice: vid',
              createdAt: '2026-12-19 10:00:00 JST',
              mediaUrls: ['https://pbs.twimg.com/amplify_video_thumb/1/img/a.jpg'],
              videoUrls: ['https://video.twimg.com/amplify_video/1/vid/a.mp4'],
              username: 'vid_alice',
            ),
            TweetItem(
              id: 'vid_b_1',
              fullText: '@vid_bob: vid',
              createdAt: '2026-12-19 08:00:00 JST',
              mediaUrls: ['https://pbs.twimg.com/amplify_video_thumb/2/img/b.jpg'],
              videoUrls: ['https://video.twimg.com/amplify_video/2/vid/b.mp4'],
              username: 'vid_bob',
            ),
          ],
          userGists: const {
            'photo_only': 'g_photo',
            'vid_alice': 'g_va',
            'vid_bob': 'g_vb',
          },
          userGistEntries: {
            'photo_only': UserGistEntry(gistId: 'g_photo', hasVideo: false),
            'vid_alice': UserGistEntry(gistId: 'g_va', hasVideo: true),
            'vid_bob': UserGistEntry(gistId: 'g_vb', hasVideo: true),
          },
        ),
        userItems: const {
          'photo_only': [
            TweetItem(
              id: 'photo_u_1',
              fullText: '@photo_only: pic',
              createdAt: '2026-12-19 11:00:00 JST',
              mediaUrls: ['https://example.com/p.jpg'],
              username: 'photo_only',
            ),
          ],
          'vid_alice': [
            TweetItem(
              id: 'vid_a_photo',
              fullText: '@vid_alice: photo',
              createdAt: '2026-12-19 10:30:00 JST',
              mediaUrls: ['https://example.com/non_video.jpg'],
              username: 'vid_alice',
            ),
            TweetItem(
              id: 'vid_a_1',
              fullText: '@vid_alice: vid1',
              createdAt: '2026-12-19 09:00:00 JST',
              mediaUrls: ['https://pbs.twimg.com/amplify_video_thumb/1/img/a.jpg'],
              videoUrls: ['https://video.twimg.com/amplify_video/1/vid/a.mp4'],
              username: 'vid_alice',
            ),
          ],
          'vid_bob': [
            TweetItem(
              id: 'vid_b_1',
              fullText: '@vid_bob: vid2',
              createdAt: '2026-12-19 09:30:00 JST',
              mediaUrls: ['https://pbs.twimg.com/amplify_video_thumb/2/img/b.jpg'],
              videoUrls: ['https://video.twimg.com/amplify_video/2/vid/b.mp4'],
              username: 'vid_bob',
            ),
          ],
        },
      );

      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubService(),
      );
      await vm.loadGallery('master_1');
      repo.fetchedGistIds.clear();

      await tester.pumpWidget(
        _wrapApp(
          vm,
          const LatestGalleryFeedPage(
            usernames: ['photo_only', 'vid_alice', 'vid_bob'],
            title: '最新順（動画のみ） (お気に入り)',
            videosOnly: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // hasVideo=false のアカウントはフェッチされないこと
      expect(repo.fetchedGistIds, isNot(contains('g_photo')));

      final firstGridItem = tester.widgetList<TweetGridItem>(
        find.byType(TweetGridItem),
      ).first;
      // 動画のみが新しい順: vid_b_1 (09:30) -> vid_a_1 (09:00)
      expect(
        firstGridItem.items.map((e) => e.id).toList(),
        ['vid_b_1', 'vid_a_1'],
      );
    });

    testWidgets(
      'GalleryPage のハンバーガーメニューでは Pinned/Favorites 等に最新順（すべて／動画のみ）を表示し、Candidates/Unavailable では非表示にする',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_1');

        final repo = _StubRepo(
          data: GalleryData(
            userName: 'Master',
            items: const [
              TweetItem(
                id: 't1',
                fullText: '@fav_user: hello',
                createdAt: '2026-12-19 10:00:00 JST',
                mediaUrls: ['https://example.com/1.jpg'],
                username: 'fav_user',
              ),
              TweetItem(
                id: 't2',
                fullText: '@cand_user: hello',
                createdAt: '2026-12-19 09:00:00 JST',
                mediaUrls: ['https://example.com/2.jpg'],
                username: 'cand_user',
              ),
              TweetItem(
                id: 't3',
                fullText: '@dead_user: hello',
                createdAt: '2026-12-19 08:00:00 JST',
                mediaUrls: ['https://example.com/3.jpg'],
                username: 'dead_user',
              ),
            ],
            userGists: const {
              'fav_user': 'g_fav',
              'cand_user': 'g_cand',
              'dead_user': 'g_dead',
            },
            userGistEntries: {
              'fav_user': UserGistEntry(gistId: 'g_fav'),
              'cand_user': UserGistEntry(gistId: 'g_cand', isCandidate: true),
              'dead_user': UserGistEntry(gistId: 'g_dead', isUnavailable: true),
            },
          ),
          userItems: const {
            'fav_user': [
              TweetItem(
                id: 't1',
                fullText: '@fav_user: hello',
                createdAt: '2026-12-19 10:00:00 JST',
                mediaUrls: ['https://example.com/1.jpg'],
                username: 'fav_user',
              ),
            ],
          },
        );

        final vm = GalleryViewModel(
          repository: repo,
          githubService: _StubGitHubService(),
        );
        await vm.loadGallery('master_1');
        await vm.toggleFavorite('fav_user');
        await vm.togglePin('fav_user');

        await tester.pumpWidget(_wrapApp(vm, const GalleryPage()));
        await tester.pumpAndSettle();

        // 初期タブ (Pinned): 最新順（すべて / 動画のみ）＆既存ランダム（すべて / 動画のみ）が両方表示される
        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
        expect(find.text('最新順（すべて）'), findsOneWidget);
        expect(find.text('最新順（動画のみ）'), findsOneWidget);
        expect(find.text('ランダム選択（すべて）'), findsOneWidget);
        expect(find.text('ランダム選択（動画のみ）'), findsOneWidget);

        // 「最新順（すべて）」をタップすると LatestGalleryFeedPage が開く
        await tester.tap(find.text('最新順（すべて）'));
        await tester.pumpAndSettle();
        expect(find.byType(LatestGalleryFeedPage), findsOneWidget);
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();

        // Pinned / Favorites / Candidates / Unavailable のみに絞ってスワイプ確認
        for (final tab in GalleryTab.values) {
          if (tab.isAlwaysVisible) continue;
          final keep =
              tab == GalleryTab.candidates || tab == GalleryTab.unavailable;
          await vm.setGalleryTabVisible(tab, keep);
        }
        await tester.pumpAndSettle();

        // Pinned -> Favorites へスワイプ: 最新順メニューは表示される
        await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('お気に入り'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
        expect(find.text('最新順（すべて）'), findsOneWidget);
        expect(find.text('最新順（動画のみ）'), findsOneWidget);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // Favorites -> Candidates へスワイプ: 最新順メニューは非表示
        await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('候補'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
        expect(find.text('最新順（すべて）'), findsNothing);
        expect(find.text('最新順（動画のみ）'), findsNothing);
        expect(find.text('ランダム選択（すべて）'), findsOneWidget);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // Candidates -> Unavailable へスワイプ: 最新順メニューは非表示
        await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('取得不可'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
        expect(find.text('最新順（すべて）'), findsNothing);
        expect(find.text('最新順（動画のみ）'), findsNothing);
        expect(find.text('ランダム選択（すべて）'), findsOneWidget);
      },
    );
  });
}
