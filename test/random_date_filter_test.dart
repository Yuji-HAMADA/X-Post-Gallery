import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/models/random_date_filter.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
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
  final List<String> fetchedUsers = [];
  final Map<String, List<TweetItem>> userItems;

  _StubRepo({this.userItems = const {}});

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    return GalleryData(
      userName: 'tester',
      items: [
        TweetItem(
          id: '1',
          fullText: '@recent_user: summer',
          createdAt: '2026-07-20 12:00:00 JST',
          mediaUrls: const ['https://example.com/recent.jpg'],
          username: 'recent_user',
        ),
        TweetItem(
          id: '2',
          fullText: '@old_user: ancient',
          createdAt: '2025-01-01 12:00:00 JST',
          mediaUrls: const ['https://example.com/old.jpg'],
          username: 'old_user',
        ),
      ],
      userGists: const {'recent_user': 'g_recent', 'old_user': 'g_old'},
      userGistEntries: const {
        'recent_user': UserGistEntry(gistId: 'g_recent'),
        'old_user': UserGistEntry(gistId: 'g_old'),
      },
    );
  }

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async {
    fetchedUsers.add(username);
    return userItems[username] ?? const [];
  }
}

class _StubGitHubService extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-12-01T00:00:00Z',
      };
}

Widget _wrapApp(Widget home, GalleryViewModel vm) {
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
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    HttpOverrides.global = _TestHttpOverrides();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'saved_gist_id': 'master_1'});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_1');
  });

  group('RandomDateFilter unit tests', () {
    test('all matches every tweet including Unknown createdAt', () {
      const filter = RandomDateFilter.all();
      final unknown = TweetItem(
        id: '1',
        fullText: '',
        createdAt: 'Unknown',
        mediaUrls: const ['https://example.com/a.jpg'],
      );
      expect(filter.isActive, isFalse);
      expect(filter.matchesTweet(unknown), isTrue);
    });

    test('recentDays filters by JST rolling window and excludes Unknown', () {
      // 2026-08-01 12:00:00 JST (= 2026-08-01 03:00:00 UTC)
      final nowUtc = DateTime.utc(2026, 8, 1, 3, 0, 0);
      final filter = RandomDateFilter.recentDays(14);

      final inside = TweetItem(
        id: '1',
        fullText: '',
        createdAt: '2026-07-20 10:00:00 JST',
        mediaUrls: const ['https://example.com/a.jpg'],
      );
      final outside = TweetItem(
        id: '2',
        fullText: '',
        createdAt: '2026-07-10 10:00:00 JST',
        mediaUrls: const ['https://example.com/b.jpg'],
      );
      final unknown = TweetItem(
        id: '3',
        fullText: '',
        createdAt: 'Unknown',
        mediaUrls: const ['https://example.com/c.jpg'],
      );

      expect(filter.matchesTweet(inside, nowUtc: nowUtc), isTrue);
      expect(filter.matchesTweet(outside, nowUtc: nowUtc), isFalse);
      expect(filter.matchesTweet(unknown, nowUtc: nowUtc), isFalse);
      expect(filter.mightAccountHaveMatchingPost(inside, nowUtc: nowUtc), isTrue);
      expect(
        filter.mightAccountHaveMatchingPost(outside, nowUtc: nowUtc),
        isFalse,
      );
    });

    test('customRange matches inclusive JST dates (7/16 - 8/2)', () {
      final filter = RandomDateFilter.customRange(
        DateTime(2026, 7, 16),
        DateTime(2026, 8, 2),
      );
      TweetItem mk(String createdAt) => TweetItem(
        id: createdAt,
        fullText: '',
        createdAt: createdAt,
        mediaUrls: const ['https://example.com/a.jpg'],
      );

      expect(filter.matchesTweet(mk('2026-07-15 23:59:59 JST')), isFalse);
      expect(filter.matchesTweet(mk('2026-07-16 00:00:00 JST')), isTrue);
      expect(filter.matchesTweet(mk('2026-08-02 23:59:59 JST')), isTrue);
      expect(filter.matchesTweet(mk('2026-08-03 00:00:00 JST')), isFalse);
      expect(filter.matchesTweet(mk('Unknown')), isFalse);
    });

    test('toJson / fromJson and ViewModel persistence round-trip custom days & range', () async {
      final vm = GalleryViewModel(
        repository: _StubRepo(),
        githubService: _StubGitHubService(),
      );
      final customDays = RandomDateFilter.recentDays(14);
      await vm.setRandomDateFilter(customDays);

      final vm2 = GalleryViewModel(
        repository: _StubRepo(),
        githubService: _StubGitHubService(),
      );
      await vm2.loadRandomDateFilter();
      expect(vm2.randomDateFilter, customDays);

      final customRange = RandomDateFilter.customRange(
        DateTime(2026, 7, 16),
        DateTime(2026, 8, 2),
      );
      await vm2.setRandomDateFilter(customRange);
      final vm3 = GalleryViewModel(
        repository: _StubRepo(),
        githubService: _StubGitHubService(),
      );
      await vm3.loadRandomDateFilter();
      expect(vm3.randomDateFilter, customRange);
    });
  });

  testWidgets('GalleryPage menu supports custom recent days input and displays active summary', (tester) async {
    final vm = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('master_1');

    await tester.pumpWidget(_wrapApp(const GalleryPage(), vm));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    final randomDateFinder = find.text('ランダム期間');
    await tester.ensureVisible(randomDateFinder);
    await tester.pumpAndSettle();
    await tester.tap(randomDateFinder);
    await tester.pumpAndSettle();

    await tester.tap(find.text('直近日数を指定...'));
    await tester.pumpAndSettle();
    expect(find.text('直近日数を指定'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '14');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(vm.randomDateFilter, RandomDateFilter.recentDays(14));

    // メニューを再度開くと設定中の期間が表示されること
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.text('ランダム期間 (直近14日)'), findsOneWidget);
  });

  testWidgets('RandomGallerySwipePage filters by customRange, pre-filters old accounts, and reloads when changed', (tester) async {
    final repo = _StubRepo(
      userItems: {
        'recent_user': [
          TweetItem(
            id: 'match_1',
            fullText: '@recent_user: in range',
            createdAt: '2026-07-20 12:00:00 JST',
            mediaUrls: const ['https://example.com/in.jpg'],
            username: 'recent_user',
          ),
          TweetItem(
            id: 'out_1',
            fullText: '@recent_user: out of range',
            createdAt: '2026-05-01 12:00:00 JST',
            mediaUrls: const ['https://example.com/out.jpg'],
            username: 'recent_user',
          ),
        ],
        'old_user': [
          TweetItem(
            id: 'old_1',
            fullText: '@old_user: very old',
            createdAt: '2025-01-01 12:00:00 JST',
            mediaUrls: const ['https://example.com/old.jpg'],
            username: 'old_user',
          ),
        ],
      },
    );
    final vm = GalleryViewModel(
      repository: repo,
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('master_1');
    await vm.setRandomDateFilter(
      RandomDateFilter.customRange(DateTime(2026, 7, 16), DateTime(2026, 8, 2)),
    );

    await tester.pumpWidget(
      _wrapApp(
        const RandomGallerySwipePage(
          usernames: ['recent_user', 'old_user'],
          title: 'Users',
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    // old_user はマスターGistの最新投稿日時が開始日より古いため子Gistフェッチ前に除外される
    expect(repo.fetchedUsers, isNot(contains('old_user')));
    expect(find.text('@recent_user'), findsWidgets);

    // 該当0件の期間へ変更すると案内メッセージと「期間を変更」ボタンが表示され、全期間へ戻すと再抽選される
    await vm.setRandomDateFilter(
      RandomDateFilter.customRange(DateTime(2024, 1, 1), DateTime(2024, 1, 2)),
    );
    await tester.pumpWidget(
      _wrapApp(
        const RandomGallerySwipePage(
          key: ValueKey('empty_range_test'),
          usernames: ['recent_user'],
          title: 'Users',
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('指定期間内の投稿が見つかりませんでした'), findsOneWidget);
    expect(find.text('期間を変更'), findsOneWidget);

    await tester.tap(find.text('期間を変更'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全期間'));
    await tester.pumpAndSettle();
    expect(vm.randomDateFilter, const RandomDateFilter.all());
    expect(find.text('@recent_user'), findsWidgets);
  });
}
