import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/screens/detail/detail_image_item.dart';
import 'package:x_post_gallery/screens/gallery/components/tweet_grid_view.dart';
import 'package:x_post_gallery/screens/gallery/random_gallery_swipe_page.dart';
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

/// [JA] URL に "broken" を含む画像には HTTP 404、それ以外には正常な 1x1 PNG (200) を返すモック HTTP
/// [EN] Mock HTTP client returning 404 for URLs containing "broken" and a valid 1x1 PNG otherwise
class _SelectiveMockHttpClient extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _SelectiveMockHttpClientRequest(url);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _SelectiveMockHttpClientRequest(url);
}

class _SelectiveMockHttpClientRequest extends Fake
    implements HttpClientRequest {
  final Uri url;
  _SelectiveMockHttpClientRequest(this.url);

  @override
  final HttpHeaders headers = _MockHttpHeaders();

  @override
  Future<HttpClientResponse> close() async =>
      _SelectiveMockHttpClientResponse(isBroken: url.toString().contains('broken'));
}

class _MockHttpHeaders extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
}

class _SelectiveMockHttpClientResponse extends Fake
    implements HttpClientResponse {
  final bool isBroken;
  _SelectiveMockHttpClientResponse({required this.isBroken});

  @override
  int get statusCode => isBroken ? 404 : 200;

  @override
  int get contentLength => isBroken ? 0 : _transparentPng.length;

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
    final chunks = isBroken ? <List<int>>[] : <List<int>>[_transparentPng];
    return Stream<List<int>>.fromIterable(chunks).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

class _SelectiveTestHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _SelectiveMockHttpClient();
}

class _StubRepo extends GalleryRepository {
  final Map<String, List<TweetItem>> userItems;

  _StubRepo(this.userItems);

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    return GalleryData(
      userName: 'tester',
      items: [for (final list in userItems.values) list.first],
      userGists: {for (final u in userItems.keys) u: 'gist_$u'},
      userGistEntries: {
        for (final u in userItems.keys) u: UserGistEntry(gistId: 'gist_$u'),
      },
    );
  }

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async {
    return List<TweetItem>.from(userItems[username] ?? const []);
  }
}

class _StubGitHubService extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
    'exists': true,
    'updatedAt': '2026-05-01T00:00:00Z',
  };
}

Widget _wrapApp(Widget child, GalleryViewModel vm) {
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
      home: child,
    ),
  );
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = _SelectiveTestHttpOverrides();
    dotenv.loadFromString(envString: 'GITHUB_TOKEN=dummy_token\n');
  });

  tearDownAll(() {
    HttpOverrides.global = null;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  testWidgets('横スワイプランダム表示でリンク切れ投稿をスキップし有効画像のみ表示する', (tester) async {
    final posts = [
      const TweetItem(
        id: '101',
        fullText: '@alice: broken 1',
        createdAt: '2026-05-01 10:00:00 JST',
        mediaUrls: ['https://example.com/broken_101.jpg'],
        username: 'alice',
      ),
      const TweetItem(
        id: '102',
        fullText: '@alice: valid 1',
        createdAt: '2026-05-02 10:00:00 JST',
        mediaUrls: ['https://example.com/valid_102.jpg'],
        username: 'alice',
      ),
      const TweetItem(
        id: '103',
        fullText: '@alice: broken 2',
        createdAt: '2026-05-03 10:00:00 JST',
        mediaUrls: ['https://example.com/broken_103.jpg'],
        username: 'alice',
      ),
    ];

    final vm = GalleryViewModel(
      repository: _StubRepo({'alice': posts}),
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('dummy_master');
    await vm.setRandomViewMode(GalleryRepository.randomViewModeHorizontal);

    await tester.pumpWidget(
      _wrapApp(
        RandomGallerySwipePage(
          usernames: const ['alice'],
          title: '@alice',
          preloadedItems: posts,
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    final detailWidgets = tester
        .widgetList<DetailImageItem>(find.byType(DetailImageItem))
        .toList();
    expect(detailWidgets.length, 1);
    expect(detailWidgets.first.item.id, '102');
    expect(find.byIcon(Icons.broken_image), findsNothing);

    // さらにスワイプしてもリンク切れ投稿は追加されず終了する
    await tester.fling(find.byType(PageView), const Offset(-500, 0), 1000);
    await tester.pumpAndSettle();
    final afterSwipe = tester
        .widgetList<DetailImageItem>(find.byType(DetailImageItem))
        .toList();
    expect(afterSwipe.length, 1);
    expect(afterSwipe.first.item.id, '102');
  });

  testWidgets('縦スクロール複数アカウントランダム表示でリンク切れ投稿を除外し複数画像の一部切れも取り除く', (
    tester,
  ) async {
    final repo = _StubRepo({
      'alice': const [
        TweetItem(
          id: '201',
          fullText: '@alice: all broken',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: ['https://example.com/broken_201.jpg'],
          username: 'alice',
        ),
        TweetItem(
          id: '202',
          fullText: '@alice: partial broken multi',
          createdAt: '2026-05-02 10:00:00 JST',
          mediaUrls: [
            'https://example.com/broken_202a.jpg',
            'https://example.com/valid_202b.jpg',
          ],
          username: 'alice',
        ),
      ],
      'bob': const [
        TweetItem(
          id: '301',
          fullText: '@bob: valid single',
          createdAt: '2026-05-03 10:00:00 JST',
          mediaUrls: ['https://example.com/valid_301.jpg'],
          username: 'bob',
        ),
      ],
    });
    final vm = GalleryViewModel(
      repository: repo,
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('dummy_master');
    await vm.setRandomViewMode(GalleryRepository.randomViewModeVertical);

    await tester.pumpWidget(
      _wrapApp(
        const RandomGallerySwipePage(
          usernames: ['alice', 'bob'],
          title: 'Favorites',
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    final renderedItems = <String, TweetItem>{};
    void collectVisible() {
      for (final w in tester.widgetList<TweetGridItem>(
        find.byType(TweetGridItem),
      )) {
        final item = w.items[w.index];
        renderedItems[item.id] = item;
      }
    }

    collectVisible();
    await tester.drag(find.byType(ListView), const Offset(0, -1200));
    await tester.pumpAndSettle();
    collectVisible();

    final listView = tester.widget<ListView>(find.byType(ListView));
    final delegate = listView.childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.estimatedChildCount, 2);
    expect(renderedItems.keys.toSet(), {'202', '301'});
    expect(renderedItems.containsKey('201'), isFalse);
    // 202 はリンク切れの 1 枚目が除外され有効な 2 枚目のみ残ること
    expect(renderedItems['202']!.mediaUrls, [
      'https://example.com/valid_202b.jpg',
    ]);
    expect(find.byIcon(Icons.broken_image), findsNothing);
  });

  testWidgets('全投稿がリンク切れの場合は壊れた画像を表示せずエラー画面を表示する', (tester) async {
    final posts = const [
      TweetItem(
        id: '401',
        fullText: '@alice: broken only 1',
        createdAt: '2026-05-01 10:00:00 JST',
        mediaUrls: ['https://example.com/broken_401.jpg'],
        username: 'alice',
      ),
      TweetItem(
        id: '402',
        fullText: '@alice: broken only 2',
        createdAt: '2026-05-02 10:00:00 JST',
        mediaUrls: ['https://example.com/broken_402.jpg'],
        username: 'alice',
      ),
    ];

    final vm = GalleryViewModel(
      repository: _StubRepo({'alice': posts}),
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('dummy_master');
    await vm.setRandomViewMode(GalleryRepository.randomViewModeHorizontal);

    await tester.pumpWidget(
      _wrapApp(
        RandomGallerySwipePage(
          usernames: const ['alice'],
          title: '@alice',
          preloadedItems: posts,
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(DetailImageItem), findsNothing);
    expect(find.byIcon(Icons.broken_image), findsNothing);
    expect(find.textContaining('画像を読み込めませんでした'), findsOneWidget);
  });

  testWidgets('動画ポストのサムネイルがリンク切れ(404)の場合もランダム表示から自動除外される', (
    tester,
  ) async {
    final posts = const [
      TweetItem(
        id: '501',
        fullText: '@dead_video_user: broken video post',
        createdAt: '2026-11-17 16:58:33 JST',
        mediaUrls: [
          'https://pbs.twimg.com/amplify_video_thumb/broken_501/img/thumb.jpg',
        ],
        videoUrls: [
          'https://video.twimg.com/amplify_video/broken_501/vid/test.mp4',
        ],
        username: 'dead_video_user',
      ),
      TweetItem(
        id: '502',
        fullText: '@valid_user: valid image post',
        createdAt: '2026-11-18 10:00:00 JST',
        mediaUrls: ['https://example.com/valid_502.jpg'],
        username: 'valid_user',
      ),
    ];

    final vm = GalleryViewModel(
      repository: _StubRepo({
        'dead_video_user': [posts[0]],
        'valid_user': [posts[1]],
      }),
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('dummy_master');

    // 縦スクロールモードでリンク切れ動画ポストが除外され有効投稿のみ表示されること
    await vm.setRandomViewMode(GalleryRepository.randomViewModeVertical);
    await tester.pumpWidget(
      _wrapApp(
        const RandomGallerySwipePage(
          usernames: ['dead_video_user', 'valid_user'],
          title: 'Users',
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    final verticalIds = tester
        .widgetList<TweetGridItem>(find.byType(TweetGridItem))
        .map((w) => w.items[w.index].id)
        .toSet();
    expect(verticalIds, {'502'});
    expect(find.byIcon(Icons.broken_image), findsNothing);

    // 横スワイプモードでもリンク切れ動画ポストが除外され有効投稿のみ表示されること
    await vm.setRandomViewMode(GalleryRepository.randomViewModeHorizontal);
    await tester.pumpWidget(
      _wrapApp(
        RandomGallerySwipePage(
          usernames: const ['dead_video_user', 'valid_user'],
          title: 'Users',
          preloadedItems: posts,
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    final horizontalIds = tester
        .widgetList<DetailImageItem>(find.byType(DetailImageItem))
        .map((w) => w.item.id)
        .toSet();
    expect(horizontalIds, {'502'});
    expect(find.byIcon(Icons.broken_image), findsNothing);
    expect(find.byIcon(Icons.error_outline), findsNothing);
  });
}
