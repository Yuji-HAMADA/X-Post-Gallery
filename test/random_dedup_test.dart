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

TweetItem _makeItem(String id, String username) => TweetItem(
  id: id,
  fullText: '@$username: post $id',
  createdAt: '2026-05-01 10:00:00 JST',
  mediaUrls: ['https://example.com/$id.jpg'],
  username: username,
);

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
      userGists: {
        for (final u in userItems.keys) u: 'gist_$u',
      },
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

Widget _wrapApp(Widget home, GalleryViewModel vm) {
  return ChangeNotifierProvider<GalleryViewModel>.value(
    value: vm,
    child: MaterialApp(
      locale: const Locale('ja'),
      supportedLocales: const [Locale('ja'), Locale('en')],
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: home,
    ),
  );
}

void main() {
  setUpAll(() {
    HttpOverrides.global = _TestHttpOverrides();
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=dummy_master');
  });

  tearDownAll(() {
    HttpOverrides.global = null;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('横スワイプランダム表示で同一ポストを重複表示せず全件表示で停止する', (tester) async {
    final posts = [
      _makeItem('101', 'alice'),
      _makeItem('102', 'alice'),
      _makeItem('103', 'alice'),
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

    final seenIds = <String>[];
    for (int i = 0; i < 6; i++) {
      final detailWidgets = tester
          .widgetList<DetailImageItem>(find.byType(DetailImageItem))
          .toList();
      expect(detailWidgets.length, 1);
      final id = detailWidgets.first.item.id;
      if (seenIds.isEmpty || seenIds.last != id) {
        seenIds.add(id);
      }
      await tester.fling(find.byType(PageView), const Offset(-500, 0), 1000);
      await tester.pumpAndSettle();
    }

    // 3件すべてが1回ずつ表示され、重複やローディング無限ループが起きないこと
    expect(seenIds.length, 3);
    expect(seenIds.toSet(), {'101', '102', '103'});
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('縦スクロールランダム表示（事前ロード）で重複表示せず全件数で停止する', (tester) async {
    final posts = [
      _makeItem('201', 'alice'),
      _makeItem('202', 'alice'),
      _makeItem('203', 'alice'),
    ];
    final vm = GalleryViewModel(
      repository: _StubRepo({'alice': posts}),
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('dummy_master');
    await vm.setRandomViewMode(GalleryRepository.randomViewModeVertical);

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

    // 画面高さに収まる範囲をスクロールしても総数は3件のまま・重複なし
    final renderedIds = <String>{};
    for (final w in tester.widgetList<TweetGridItem>(find.byType(TweetGridItem))) {
      final id = w.items[w.index].id;
      expect(renderedIds.add(id), isTrue, reason: '重複ポスト $id を検出');
    }
    await tester.drag(find.byType(ListView), const Offset(0, -1500));
    await tester.pumpAndSettle();
    for (final w in tester.widgetList<TweetGridItem>(find.byType(TweetGridItem))) {
      renderedIds.add(w.items[w.index].id);
    }

    final listView = tester.widget<ListView>(find.byType(ListView));
    final delegate = listView.childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.estimatedChildCount, 3);
    expect(renderedIds, {'201', '202', '203'});
  });

  testWidgets('複数アカウントランダム表示で全アカウントの全投稿を重複なしで表示する', (tester) async {
    final repo = _StubRepo({
      'alice': [_makeItem('301', 'alice'), _makeItem('302', 'alice')],
      'bob': [_makeItem('401', 'bob'), _makeItem('402', 'bob')],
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

    final seenIds = <String>[];
    final seenSet = <String>{};
    void collectVisible() {
      for (final w in tester.widgetList<TweetGridItem>(find.byType(TweetGridItem))) {
        final id = w.items[w.index].id;
        if (seenSet.add(id)) {
          seenIds.add(id);
        }
      }
    }

    collectVisible();
    for (int i = 0; i < 4; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -1200));
      await tester.pumpAndSettle();
      collectVisible();
    }

    final listView = tester.widget<ListView>(find.byType(ListView));
    final delegate = listView.childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.estimatedChildCount, 4);
    expect(seenSet, {'301', '302', '401', '402'});
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });
}
