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
          fullText: '@pinned_fav: ok',
          createdAt: '2026-05-01 12:00:00 JST',
          mediaUrls: const ['https://example.com/1.jpg'],
          username: 'pinned_fav',
        ),
        TweetItem(
          id: '2',
          fullText: '@unpinned_fav: ok',
          createdAt: '2026-05-01 11:00:00 JST',
          mediaUrls: const ['https://example.com/2.jpg'],
          username: 'unpinned_fav',
        ),
        TweetItem(
          id: '3',
          fullText: '@pinned_non_fav: ok',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: const ['https://example.com/3.jpg'],
          username: 'pinned_non_fav',
        ),
        TweetItem(
          id: '4',
          fullText: '@dead_pinned_fav: dead',
          createdAt: '2026-05-01 09:00:00 JST',
          mediaUrls: const ['https://example.com/4.jpg'],
          username: 'dead_pinned_fav',
        ),
      ],
      userGists: const {
        'pinned_fav': 'g1',
        'unpinned_fav': 'g2',
        'pinned_non_fav': 'g3',
        'dead_pinned_fav': 'g4',
      },
      userGistEntries: const {
        'pinned_fav': UserGistEntry(gistId: 'g1'),
        'unpinned_fav': UserGistEntry(gistId: 'g2'),
        'pinned_non_fav': UserGistEntry(gistId: 'g3'),
        'dead_pinned_fav': UserGistEntry(gistId: 'g4', isUnavailable: true),
      },
    );
  }

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async {
    return [
      TweetItem(
        id: 'post_$username',
        fullText: '@$username: item',
        createdAt: '2026-05-01 12:00:00 JST',
        mediaUrls: ['https://example.com/$username.jpg'],
        username: username,
      ),
    ];
  }
}

class _StubGitHubService extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-05-01T00:00:00Z',
      };
}

Widget _wrapApp(GalleryViewModel vm) {
  return ChangeNotifierProvider<GalleryViewModel>.value(
    value: vm,
    child: const MaterialApp(
      locale: Locale('ja'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: GalleryPage(),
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

  testWidgets('ピン留めとお気に入りが2タブに分離され、各タブで専用ランダム選択ができる', (tester) async {
    SharedPreferences.setMockInitialValues({
      'last_gist_id': 'dummy_master',
      'favorite_users': ['pinned_fav', 'unpinned_fav', 'dead_pinned_fav'],
      'user_priorities': jsonEncode({
        'pinned_fav': 1700000000000,
        'pinned_non_fav': 1700000000000,
        'dead_pinned_fav': 1700000000000,
      }),
    });

    final vm = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(),
    );

    await tester.pumpWidget(_wrapApp(vm));
    await tester.pumpAndSettle();

    // 1. ピン留めタブ: pinned_fav のみ表示（未ピン留め・非お気に入り・取得不可は除外）
    expect(find.text('ピン留め'), findsOneWidget);
    expect(find.text('@pinned_fav'), findsOneWidget);
    expect(find.text('@unpinned_fav'), findsNothing);
    expect(find.text('@pinned_non_fav'), findsNothing);
    expect(find.text('@dead_pinned_fav'), findsNothing);

    // ピン留めタブからランダム選択すると pinned_fav のみが対象になること
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ランダム選択（すべて）'));
    await tester.pumpAndSettle();

    final pinnedRandom = tester.widget<RandomGallerySwipePage>(
      find.byType(RandomGallerySwipePage),
    );
    expect(pinnedRandom.usernames, ['pinned_fav']);
    expect(pinnedRandom.title, contains('ピン留め'));

    // 戻る
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    // 2. お気に入りタブへスワイプ: unpinned_fav のみ表示（ピン留め済み・取得不可は除外）
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();

    expect(find.text('お気に入り'), findsOneWidget);
    expect(find.text('@unpinned_fav'), findsOneWidget);
    expect(find.text('@pinned_fav'), findsNothing);
    expect(find.text('@pinned_non_fav'), findsNothing);
    expect(find.text('@dead_pinned_fav'), findsNothing);

    // お気に入りタブからランダム選択すると unpinned_fav のみが対象になること
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ランダム選択（すべて）'));
    await tester.pumpAndSettle();

    final unpinnedRandom = tester.widget<RandomGallerySwipePage>(
      find.byType(RandomGallerySwipePage),
    );
    expect(unpinnedRandom.usernames, ['unpinned_fav']);
    expect(unpinnedRandom.title, contains('お気に入り'));
  });
}
