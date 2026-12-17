import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/models/account_badge_filter.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/screens/gallery/components/user_card.dart';
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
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

class _StubRepo extends GalleryRepository {
  final GalleryData data;
  final Map<String, List<TweetItem>> userItems;

  _StubRepo({required this.data, required this.userItems});

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async => data;

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async =>
      List<TweetItem>.from(userItems[username] ?? const []);
}

class _StubGitHubService extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
    'exists': true,
    'updatedAt': '2026-05-01T00:00:00Z',
  };
}

TweetItem _tweet(String id, String username, {String createdAt = '2026-05-01 10:00:00 JST'}) {
  return TweetItem(
    id: id,
    fullText: '@$username: post $id',
    createdAt: createdAt,
    mediaUrls: ['https://example.com/$id.jpg'],
    username: username,
  );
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
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = _TestHttpOverrides();
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=dummy_master');
  });

  tearDownAll(() {
    HttpOverrides.global = null;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('AccountBadgeFilter.matches', () {
    test('classifies green, orange, none, and legacy full_classified entries', () {
      const greenEntry = UserGistEntry(
        gistId: 'g1',
        isFullFetched: true,
        isFullClassified: true,
      );
      const legacyGreenEntry = UserGistEntry(
        gistId: 'g2',
        isFullFetched: false,
        isFullClassified: true,
      );
      const orangeEntry = UserGistEntry(
        gistId: 'g3',
        isFullFetched: true,
        isFullClassified: false,
      );
      const plainEntry = UserGistEntry(
        gistId: 'g4',
        isFullFetched: false,
        isFullClassified: false,
      );

      for (final e in [greenEntry, legacyGreenEntry, orangeEntry, plainEntry, null]) {
        expect(AccountBadgeFilter.all.matches(e), isTrue);
      }

      expect(AccountBadgeFilter.green.matches(greenEntry), isTrue);
      expect(AccountBadgeFilter.green.matches(legacyGreenEntry), isTrue);
      expect(AccountBadgeFilter.green.matches(orangeEntry), isFalse);
      expect(AccountBadgeFilter.green.matches(plainEntry), isFalse);
      expect(AccountBadgeFilter.green.matches(null), isFalse);

      expect(AccountBadgeFilter.orange.matches(greenEntry), isFalse);
      expect(AccountBadgeFilter.orange.matches(legacyGreenEntry), isFalse);
      expect(AccountBadgeFilter.orange.matches(orangeEntry), isTrue);
      expect(AccountBadgeFilter.orange.matches(plainEntry), isFalse);
      expect(AccountBadgeFilter.orange.matches(null), isFalse);

      expect(AccountBadgeFilter.none.matches(greenEntry), isFalse);
      expect(AccountBadgeFilter.none.matches(legacyGreenEntry), isFalse);
      expect(AccountBadgeFilter.none.matches(orangeEntry), isFalse);
      expect(AccountBadgeFilter.none.matches(plainEntry), isTrue);
      expect(AccountBadgeFilter.none.matches(null), isTrue);
    });
  });

  group('GalleryPage badge filter dropdown', () {
    Future<GalleryViewModel> createViewModel() async {
      final items = [
        _tweet('1', 'green_user', createdAt: '2026-05-04 10:00:00 JST'),
        _tweet('2', 'orange_user', createdAt: '2026-05-03 10:00:00 JST'),
        _tweet('3', 'plain_user', createdAt: '2026-05-02 10:00:00 JST'),
        _tweet('4', 'cand_user', createdAt: '2026-05-01 10:00:00 JST'),
      ];
      final data = GalleryData(
        userName: 'master',
        items: items,
        userGists: const {
          'green_user': 'g_green',
          'orange_user': 'g_orange',
          'plain_user': 'g_plain',
          'cand_user': 'g_cand',
        },
        userGistEntries: const {
          'green_user': UserGistEntry(
            gistId: 'g_green',
            priorityUpdatedAt: 100,
            isFullFetched: true,
            isFullClassified: true,
          ),
          'orange_user': UserGistEntry(
            gistId: 'g_orange',
            priorityUpdatedAt: 90,
            isFullFetched: true,
            isFullClassified: false,
          ),
          'plain_user': UserGistEntry(
            gistId: 'g_plain',
            priorityUpdatedAt: 80,
            isFullFetched: false,
            isFullClassified: false,
          ),
          'cand_user': UserGistEntry(
            gistId: 'g_cand',
            priorityUpdatedAt: 0,
            isCandidate: true,
          ),
        },
      );
      final repo = _StubRepo(
        data: data,
        userItems: {
          'green_user': [items[0]],
          'orange_user': [items[1]],
          'plain_user': [items[2]],
          'cand_user': [items[3]],
        },
      );
      SharedPreferences.setMockInitialValues({
        'last_gist_id': 'dummy_master',
        'favorite_users': ['green_user', 'orange_user', 'plain_user'],
        'user_priorities': '{"green_user":100,"orange_user":90,"plain_user":80}',
      });
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubService(),
      );
      return vm;
    }

    Set<String> visibleCardUsernames(WidgetTester tester) {
      return tester
          .widgetList<UserCard>(find.byType(UserCard))
          .map((c) => c.username)
          .toSet();
    }

    testWidgets('filters cards by green / orange / none, preserves across tabs, syncs Random Gallery, and hides on Candidates', (
      tester,
    ) async {
      final vm = await createViewModel();

      await tester.pumpWidget(_wrapApp(vm, const GalleryPage()));
      await tester.pumpAndSettle();

      // 初期状態（ピン留めタブ / すべて）: 3ユーザー表示
      expect(find.text('ピン留め'), findsOneWidget);
      expect(find.byKey(const ValueKey('badge_filter_menu_button')), findsOneWidget);
      expect(
        visibleCardUsernames(tester),
        {'green_user', 'orange_user', 'plain_user'},
      );

      // グリーンバッジで絞り込み
      await tester.tap(find.byKey(const ValueKey('badge_filter_menu_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('badge_filter_option_green')));
      await tester.pumpAndSettle();
      expect(visibleCardUsernames(tester), {'green_user'});

      // オレンジバッジで絞り込み
      await tester.tap(find.byKey(const ValueKey('badge_filter_menu_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('badge_filter_option_orange')));
      await tester.pumpAndSettle();
      expect(visibleCardUsernames(tester), {'orange_user'});

      // ピン留め -> お気に入り -> その他 -> ユーザー タブへスワイプしてもオレンジフィルターが維持されること
      for (int i = 0; i < 3; i++) {
        await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
        await tester.pumpAndSettle();
      }
      expect(find.text('ユーザー'), findsOneWidget);
      expect(find.byKey(const ValueKey('badge_filter_menu_button')), findsOneWidget);
      expect(visibleCardUsernames(tester), {'orange_user'});

      // Random Gallery もオレンジフィルターのアカウントのみ対象になること
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pumpAndSettle();
      await tester.tap(find.text('ランダム選択（すべて）'));
      await tester.pumpAndSettle();
      final randomPage = tester.widget<RandomGallerySwipePage>(
        find.byType(RandomGallerySwipePage),
      );
      expect(randomPage.usernames, ['orange_user']);

      // Random Gallery から戻る
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();

      // バッジなしで絞り込み
      await tester.tap(find.byKey(const ValueKey('badge_filter_menu_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('badge_filter_option_none')));
      await tester.pumpAndSettle();
      expect(visibleCardUsernames(tester), {'plain_user'});

      // 候補 (Candidates) タブへスワイプ: ドロップダウン非表示かつフィルター適用されず候補が表示されること
      await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('候補'), findsOneWidget);
      expect(find.byKey(const ValueKey('badge_filter_menu_button')), findsNothing);
      expect(visibleCardUsernames(tester), {'cand_user'});

      // ユーザー タブへ戻るとバッジなしフィルターが維持されていること
      await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('ユーザー'), findsOneWidget);
      expect(find.byKey(const ValueKey('badge_filter_menu_button')), findsOneWidget);
      expect(visibleCardUsernames(tester), {'plain_user'});
    });
  });
}
