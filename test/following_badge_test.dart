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
import 'package:x_post_gallery/models/data_source.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/screens/gallery/components/account_status_actions.dart';
import 'package:x_post_gallery/screens/gallery/components/user_card.dart';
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
  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    return const GalleryData(
      userName: 'tester',
      items: [
        TweetItem(
          id: '1',
          fullText: '@followed_user: hi',
          createdAt: '2026-05-02 10:00:00 JST',
          mediaUrls: ['https://example.com/1.jpg'],
          username: 'followed_user',
        ),
        TweetItem(
          id: '2',
          fullText: '@other_user: hi',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: ['https://example.com/2.jpg'],
          username: 'other_user',
        ),
      ],
      userGists: {
        'followed_user': 'g1',
        'other_user': 'g2',
      },
      userGistEntries: {
        'followed_user': UserGistEntry(gistId: 'g1'),
        'other_user': UserGistEntry(gistId: 'g2'),
      },
    );
  }
}

class _StubGitHubService extends GitHubService {
  final String? followingJson;

  _StubGitHubService({this.followingJson});

  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-05-02T00:00:00Z',
      };

  @override
  Future<String?> fetchGistContent(String gistId, String filename) async {
    if (filename == 'following.json') return followingJson;
    return null;
  }
}

void main() {
  setUpAll(() {
    HttpOverrides.global = _TestHttpOverrides();
  });

  tearDownAll(() {
    HttpOverrides.global = null;
  });

  test('GalleryViewModel syncs following.json from FAVORITE_GIST_ID and caches locally (X only)', () async {
    SharedPreferences.setMockInitialValues({});
    dotenv.loadFromString(
      envString: 'MASTER_GIST_ID=dummy_master\nFAVORITE_GIST_ID=dummy_fav',
    );

    final vm = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(
        followingJson: jsonEncode({
          'following_users': ['@Followed_User', 'AnotherOne'],
        }),
      ),
    );

    await vm.loadGallery('dummy_master');
    expect(vm.isFollowing('followed_user'), isTrue);
    expect(vm.isFollowing('FOLLOWED_USER'), isTrue);
    expect(vm.isFollowing('other_user'), isFalse);

    // 別ソース (Instagram) へ切り替えると X のフォロー中表示は無効になる
    await vm.switchSource(DataSource.instagram);
    expect(vm.isFollowing('followed_user'), isFalse);

    // ローカルキャッシュから復元できることを確認（オフライン/ファイル未取得時）
    final vmOffline = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(followingJson: null),
    );
    await vmOffline.loadGallery('dummy_master');
    expect(vmOffline.isFollowing('followed_user'), isTrue);
    expect(vmOffline.isFollowing('anotherone'), isTrue);
  });

  testWidgets('UserCardsGrid renders bottom-left following badge only for followed X accounts', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    dotenv.loadFromString(
      envString: 'MASTER_GIST_ID=dummy_master\nFAVORITE_GIST_ID=dummy_fav',
    );

    final vm = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(
        followingJson: jsonEncode({
          'following_users': ['followed_user'],
        }),
      ),
    );
    await vm.loadGallery('dummy_master');

    final entries = [
      const MapEntry('followed_user', [
        TweetItem(
          id: '1',
          fullText: '',
          createdAt: '2026-05-02 10:00:00 JST',
          mediaUrls: ['https://example.com/1.jpg'],
          username: 'followed_user',
        ),
      ]),
      const MapEntry('other_user', [
        TweetItem(
          id: '2',
          fullText: '',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: ['https://example.com/2.jpg'],
          username: 'other_user',
        ),
      ]),
    ];

    await tester.pumpWidget(
      ChangeNotifierProvider<GalleryViewModel>.value(
        value: vm,
        child: MaterialApp(
          home: Scaffold(
            body: UserCardsGrid(
              entries: entries,
              scrollController: ScrollController(),
              favoriteUsers: const {},
              userPriorities: const {},
              onUserTap: (_, _) {},
              onUserLongPress: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('following_badge_followed_user')), findsOneWidget);
    expect(find.byKey(const ValueKey('following_badge_other_user')), findsNothing);
    expect(find.byIcon(Icons.how_to_reg), findsOneWidget);
  });

  testWidgets(
    'AccountStatusActions renders following badge to the left of full-fetched badge for followed X accounts only',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      dotenv.loadFromString(
        envString: 'MASTER_GIST_ID=dummy_master\nFAVORITE_GIST_ID=dummy_fav',
      );

      final vm = GalleryViewModel(
        repository: _StubRepoWithFullFetched(),
        githubService: _StubGitHubService(
          followingJson: jsonEncode({
            'following_users': ['followed_user'],
          }),
        ),
      );
      await vm.loadGallery('dummy_master');

      Future<void> pumpAppBar(String username) async {
        await tester.pumpWidget(
          ChangeNotifierProvider<GalleryViewModel>.value(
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
              home: Scaffold(
                appBar: AppBar(
                  title: Text('@$username'),
                  actions: [
                    AccountStatusActions(vm: vm, username: username),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // 1. フォロー中かつ全件取得済み X アカウント: フォロー中アイコンが verified バッジの左に表示される
      await pumpAppBar('followed_user');
      final followingFinder = find.byKey(
        const ValueKey('account_following_badge_followed_user'),
      );
      final verifiedFinder = find.byKey(
        const ValueKey('account_full_fetched_badge_followed_user'),
      );
      expect(followingFinder, findsOneWidget);
      expect(verifiedFinder, findsOneWidget);
      expect(
        tester.getCenter(followingFinder).dx <
            tester.getCenter(verifiedFinder).dx,
        isTrue,
      );
      final followingIcon = tester.widget<Icon>(
        find.descendant(of: followingFinder, matching: find.byType(Icon)),
      );
      expect(followingIcon.icon, Icons.how_to_reg);
      expect(followingIcon.color, Colors.lightBlueAccent);
      expect(find.byTooltip('フォロー中'), findsOneWidget);

      // 2. 未フォロー X アカウント: フォロー中アイコンは非表示
      await pumpAppBar('other_user');
      expect(
        find.byKey(const ValueKey('account_following_badge_other_user')),
        findsNothing,
      );
      expect(find.byIcon(Icons.how_to_reg), findsNothing);

      // 3. Instagram ソース切替時はフォロー中アイコンを表示しない
      await vm.switchSource(DataSource.instagram);
      await pumpAppBar('followed_user');
      expect(
        find.byKey(const ValueKey('account_following_badge_followed_user')),
        findsNothing,
      );
    },
  );
}

class _StubRepoWithFullFetched extends _StubRepo {
  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    return GalleryData(
      userName: 'tester',
      items: const [],
      userGists: const {
        'followed_user': 'gist_1',
        'other_user': 'gist_2',
      },
      userGistEntries: {
        'followed_user': UserGistEntry(
          gistId: 'gist_1',
          isFullFetched: true,
        ),
        'other_user': UserGistEntry(
          gistId: 'gist_2',
          isFullFetched: true,
        ),
      },
    );
  }
}
