import 'dart:async';
import 'dart:convert';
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
import 'package:x_post_gallery/screens/gallery/random_gallery_swipe_page.dart';
import 'package:x_post_gallery/screens/gallery/user_gallery_swipe_page.dart';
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
  final Map<String, List<TweetItem>> userItemsMap;

  _StubRepo({this.userItemsMap = const {}});

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    return GalleryData(
      userName: 'tester',
      items: [
        const TweetItem(
          id: 'm1',
          fullText: '@real_user: portrait',
          createdAt: '2026-05-03 10:00:00 JST',
          mediaUrls: ['https://example.com/real_default.jpg'],
          username: 'real_user',
        ),
        const TweetItem(
          id: 'm2',
          fullText: '@anime_user: art',
          createdAt: '2026-05-02 10:00:00 JST',
          mediaUrls: ['https://example.com/anime_default.jpg'],
          username: 'anime_user',
        ),
        const TweetItem(
          id: 'm3',
          fullText: '@dead_real_user: gone',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: ['https://example.com/dead.jpg'],
          username: 'dead_real_user',
        ),
      ],
      userGists: const {
        'real_user': 'g_real',
        'anime_user': 'g_anime',
        'dead_real_user': 'g_dead',
      },
      userGistEntries: const {
        'real_user': UserGistEntry(
          gistId: 'g_real',
          priorityUpdatedAt: 1000,
          categories: ['real', 'other'],
          categoryThumbs: {
            'real': 'https://example.com/real_thumb.jpg',
            'other': 'https://example.com/other_thumb.jpg',
          },
        ),
        'anime_user': UserGistEntry(
          gistId: 'g_anime',
          priorityUpdatedAt: 900,
          categories: ['anime'],
          categoryThumbs: {'anime': 'https://example.com/anime_thumb.jpg'},
        ),
        'dead_real_user': UserGistEntry(
          gistId: 'g_dead',
          isUnavailable: true,
          categories: ['real'],
        ),
      },
    );
  }

  @override
  Future<List<TweetItem>> fetchUserGist(
    String gistId,
    String username,
  ) async {
    return List<TweetItem>.from(userItemsMap[username] ?? const []);
  }
}

class _StubGitHubService extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-05-03T00:00:00Z',
      };
}

Widget _wrapApp(GalleryViewModel vm, Widget home) {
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

  group('Model serialization for media categories', () {
    test('TweetItem parses and serializes cat field', () {
      final item = TweetItem.fromJson({
        'id_str': '100',
        'full_text': 'hello',
        'created_at': '2026-05-01 10:00:00 JST',
        'media_urls': ['https://example.com/a.jpg'],
        'cat': 'anime',
      });
      expect(item.category, 'anime');
      expect(item.toJson()['cat'], 'anime');

      final uncategorized = TweetItem.fromJson({
        'id_str': '101',
        'full_text': 'plain',
        'created_at': '2026-05-01 10:00:00 JST',
        'media_urls': ['https://example.com/b.jpg'],
      });
      expect(uncategorized.category, isNull);
      expect(uncategorized.toJson().containsKey('cat'), isFalse);
    });

    test('UserGistEntry parses and serializes cats and cat_thumbs', () {
      final entry = UserGistEntry.fromDynamic({
        'gist_id': 'g1',
        'priority_updated_at': 123,
        'cats': ['real', 'other'],
        'cat_thumbs': {
          'real': 'https://example.com/r.jpg',
          'other': 'https://example.com/o.jpg',
        },
      });
      expect(entry.categories, ['real', 'other']);
      expect(entry.categoryThumbs['real'], 'https://example.com/r.jpg');
      expect(entry.categoryThumbs['other'], 'https://example.com/o.jpg');

      final json = entry.toJson();
      expect(json['cats'], ['real', 'other']);
      expect(json['cat_thumbs'], {
        'real': 'https://example.com/r.jpg',
        'other': 'https://example.com/o.jpg',
      });
    });

    test('GalleryRepository.buildMasterGistJson preserves cats and cat_thumbs', () {
      final repo = GalleryRepository();
      final raw = repo.buildMasterGistJson(
        const [
          TweetItem(
            id: '1',
            fullText: '@alice: hi',
            createdAt: '2026-05-01 10:00:00 JST',
            mediaUrls: ['https://example.com/r.jpg'],
            username: 'alice',
          ),
        ],
        userName: 'x_master',
        userGists: const {'alice': 'g1'},
        userPriorities: const {'alice': 1000},
        userGistEntries: const {
          'alice': UserGistEntry(
            gistId: 'g1',
            priorityUpdatedAt: 1000,
            categories: ['real', 'other'],
            categoryThumbs: {
              'real': 'https://example.com/r.jpg',
              'other': 'https://example.com/o.jpg',
            },
          ),
        },
      );
      final decoded = json.decode(raw) as Map<String, dynamic>;
      final userGists = decoded['user_gists'] as Map<String, dynamic>;
      final alice = UserGistEntry.fromDynamic(userGists['alice']);
      expect(alice.categories, ['real', 'other']);
      expect(alice.categoryThumbs, {
        'real': 'https://example.com/r.jpg',
        'other': 'https://example.com/o.jpg',
      });
    });
  });

  group('Default-hidden category tabs persistence', () {
    test('3 category tabs are hidden by default on fresh install and on existing-user upgrade', () async {
      // Fresh install
      SharedPreferences.setMockInitialValues({});
      final vmFresh = GalleryViewModel(
        repository: GalleryRepository(),
        githubService: _StubGitHubService(),
      );
      await vmFresh.loadHiddenGalleryTabs();
      expect(vmFresh.isGalleryTabVisible(GalleryTab.catReal), isFalse);
      expect(vmFresh.isGalleryTabVisible(GalleryTab.catAnime), isFalse);
      expect(vmFresh.isGalleryTabVisible(GalleryTab.catOther), isFalse);

      // Existing user who previously hid only 'unavailable'
      SharedPreferences.setMockInitialValues({
        'gallery_hidden_tabs': ['unavailable'],
      });
      final vmUpgrade = GalleryViewModel(
        repository: GalleryRepository(),
        githubService: _StubGitHubService(),
      );
      await vmUpgrade.loadHiddenGalleryTabs();
      expect(vmUpgrade.isGalleryTabVisible(GalleryTab.unavailable), isFalse);
      expect(vmUpgrade.isGalleryTabVisible(GalleryTab.catReal), isFalse);
      expect(vmUpgrade.isGalleryTabVisible(GalleryTab.catAnime), isFalse);
      expect(vmUpgrade.isGalleryTabVisible(GalleryTab.catOther), isFalse);

      // Explicitly enabling catReal persists across reload
      await vmUpgrade.setGalleryTabVisible(GalleryTab.catReal, true);
      expect(vmUpgrade.isGalleryTabVisible(GalleryTab.catReal), isTrue);

      final vmReloaded = GalleryViewModel(
        repository: GalleryRepository(),
        githubService: _StubGitHubService(),
      );
      await vmReloaded.loadHiddenGalleryTabs();
      expect(vmReloaded.isGalleryTabVisible(GalleryTab.catReal), isTrue);
      expect(vmReloaded.isGalleryTabVisible(GalleryTab.catAnime), isFalse);
      expect(vmReloaded.isGalleryTabVisible(GalleryTab.unavailable), isFalse);
    });
  });

  group('Category gallery UI & scoped filtering', () {
    testWidgets('Category tab lists matching non-unavailable accounts and filters posts on open', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        'gallery_hidden_tabs': ['others', 'users', 'candidates', 'unavailable'],
        'gallery_shown_default_hidden_tabs': ['cat_real'],
      });

      final repo = _StubRepo(
        userItemsMap: {
          'real_user': const [
            TweetItem(
              id: 'p_real',
              fullText: 'real post',
              createdAt: '2026-05-03 10:00:00 JST',
              mediaUrls: ['https://example.com/r1.jpg'],
              username: 'real_user',
              category: 'real',
            ),
            TweetItem(
              id: 'p_other',
              fullText: 'food post',
              createdAt: '2026-05-02 10:00:00 JST',
              mediaUrls: ['https://example.com/o1.jpg'],
              username: 'real_user',
              category: 'other',
            ),
          ],
        },
      );
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubService(),
      );
      await vm.loadHiddenGalleryTabs();
      await vm.loadGallery('dummy_master');
      await vm.setRandomViewMode(GalleryRepository.randomViewModeHorizontal);

      await tester.pumpWidget(_wrapApp(vm, const GalleryPage()));
      await tester.pumpAndSettle();

      // Swipe from Pinned -> Favorites -> Real People
      await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
      await tester.pumpAndSettle();
      await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
      await tester.pumpAndSettle();

      expect(find.text('実写人物'), findsOneWidget);
      expect(find.text('@real_user'), findsOneWidget);
      expect(find.text('@anime_user'), findsNothing);
      expect(find.text('@dead_real_user'), findsNothing);

      // Tap @real_user -> opens UserGallerySwipePage with categoryFilter == 'real'
      await tester.tap(find.text('@real_user'));
      await tester.pumpAndSettle();

      final userPage = tester.widget<UserGallerySwipePage>(
        find.byType(UserGallerySwipePage),
      );
      expect(userPage.categoryFilter, 'real');
      // 1件のみ表示される（p_other は除外されている）
      final grid = tester.widget<TweetGridView>(find.byType(TweetGridView));
      expect(grid.items.map((e) => e.id).toList(), ['p_real']);
      expect(grid.isFilteredSubset, isTrue);
    });

    testWidgets('RandomGallerySwipePage respects categoryFilter', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final repo = _StubRepo(
        userItemsMap: {
          'real_user': const [
            TweetItem(
              id: 'p_real',
              fullText: 'real_only_caption',
              createdAt: '2026-05-03 10:00:00 JST',
              mediaUrls: ['https://example.com/r1.jpg'],
              username: 'real_user',
              category: 'real',
            ),
            TweetItem(
              id: 'p_other',
              fullText: 'other_only_caption',
              createdAt: '2026-05-02 10:00:00 JST',
              mediaUrls: ['https://example.com/o1.jpg'],
              username: 'real_user',
              category: 'other',
            ),
          ],
        },
      );
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubService(),
      );
      await vm.loadGallery('dummy_master');
      await vm.setRandomViewMode(GalleryRepository.randomViewModeHorizontal);

      await tester.pumpWidget(
        _wrapApp(
          vm,
          const RandomGallerySwipePage(
            usernames: ['real_user'],
            title: 'ランダム選択（すべて） (その他(画像))',
            categoryFilter: 'other',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('other_only_caption'), findsOneWidget);
      expect(find.textContaining('real_only_caption'), findsNothing);
    });

    testWidgets('Select all in UserGallerySwipePage with categoryFilter only selects visible category items', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final repo = _StubRepo(
        userItemsMap: {
          'real_user': const [
            TweetItem(
              id: 'p_real_1',
              fullText: 'real post',
              createdAt: '2026-05-03 10:00:00 JST',
              mediaUrls: ['https://example.com/r1.jpg'],
              username: 'real_user',
              category: 'real',
            ),
            TweetItem(
              id: 'p_other_1',
              fullText: 'food 1',
              createdAt: '2026-05-02 10:00:00 JST',
              mediaUrls: ['https://example.com/o1.jpg'],
              username: 'real_user',
              category: 'other',
            ),
            TweetItem(
              id: 'p_other_2',
              fullText: 'food 2',
              createdAt: '2026-05-01 10:00:00 JST',
              mediaUrls: ['https://example.com/o2.jpg'],
              username: 'real_user',
              category: 'other',
            ),
          ],
        },
      );
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubService(),
      );
      await vm.loadGallery('dummy_master');
      await vm.setRandomViewMode(GalleryRepository.randomViewModeHorizontal);

      await tester.pumpWidget(
        _wrapApp(
          vm,
          const UserGallerySwipePage(
            usernames: ['real_user'],
            userGistIds: ['g_real'],
            initialIndex: 0,
            categoryFilter: 'other',
          ),
        ),
      );
      await tester.pumpAndSettle();

      // ハンバーガーメニューから「すべて選択」をタップ
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pumpAndSettle();
      await tester.tap(find.text('すべて選択'));
      await tester.pumpAndSettle();

      // other カテゴリの 2 件のみが選択され、real 投稿は選択されない
      expect(vm.selectedIds, {'p_other_1', 'p_other_2'});
      expect(vm.selectedIds.contains('p_real_1'), isFalse);
      // 選択モードの AppBar に削除ボタンと全選択ボタンが表示される
      expect(find.byIcon(Icons.delete), findsOneWidget);
      expect(find.byIcon(Icons.select_all), findsOneWidget);
    });
  });
}
