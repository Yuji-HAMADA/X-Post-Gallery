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
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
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
          fullText: '@fav_user: ok',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: const ['https://example.com/1.jpg'],
          username: 'fav_user',
        ),
        TweetItem(
          id: '2',
          fullText: '@other_user: ok',
          createdAt: '2026-05-01 09:00:00 JST',
          mediaUrls: const ['https://example.com/2.jpg'],
          username: 'other_user',
        ),
        TweetItem(
          id: '3',
          fullText: '@dead_user: dead',
          createdAt: '2026-05-01 08:00:00 JST',
          mediaUrls: const ['https://example.com/3.jpg'],
          username: 'dead_user',
        ),
      ],
      userGists: const {
        'fav_user': 'g1',
        'other_user': 'g2',
        'dead_user': 'g3',
      },
      userGistEntries: const {
        'fav_user': UserGistEntry(gistId: 'g1'),
        'other_user': UserGistEntry(gistId: 'g2'),
        'dead_user': UserGistEntry(gistId: 'g3', isUnavailable: true),
      },
    );
  }
}

class _StubGitHubService extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-05-01T00:00:00Z',
      };
}

Widget _wrapApp(GalleryViewModel vm, {Locale locale = const Locale('ja')}) {
  return ChangeNotifierProvider<GalleryViewModel>.value(
    value: vm,
    child: MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('ja'), Locale('en')],
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: const GalleryPage(),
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

  group('Visible galleries ViewModel & Repository', () {
    test('Favorites cannot be hidden and other tabs persist in SharedPreferences', () async {
      SharedPreferences.setMockInitialValues({
        'gallery_hidden_tabs': ['favorites', 'unavailable'],
      });

      final repo = GalleryRepository();
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubService(),
      );

      await vm.loadHiddenGalleryTabs();
      expect(vm.isGalleryTabVisible(GalleryTab.favorites), isTrue);
      expect(vm.isGalleryTabVisible(GalleryTab.unavailable), isFalse);
      expect(
        vm.visibleGalleryTabs,
        const [
          GalleryTab.favorites,
          GalleryTab.others,
          GalleryTab.users,
          GalleryTab.candidates,
        ],
      );

      // Favorites を非表示にしようとしても無視される
      await vm.setGalleryTabVisible(GalleryTab.favorites, false);
      expect(vm.isGalleryTabVisible(GalleryTab.favorites), isTrue);

      // Others を非表示にして永続化を確認
      await vm.setGalleryTabVisible(GalleryTab.others, false);
      expect(vm.isGalleryTabVisible(GalleryTab.others), isFalse);

      final vm2 = GalleryViewModel(
        repository: GalleryRepository(),
        githubService: _StubGitHubService(),
      );
      await vm2.loadHiddenGalleryTabs();
      expect(
        vm2.visibleGalleryTabs,
        const [
          GalleryTab.favorites,
          GalleryTab.users,
          GalleryTab.candidates,
        ],
      );
    });
  });

  group('Visible galleries UI in GalleryPage', () {
    testWidgets(
      'ハンバーガーメニューから表示ギャラリーを切り替えられ、Favorites は選択不可で常に表示される',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'last_gist_id': 'dummy_master',
          'favorite_users': ['fav_user'],
        });

        final vm = GalleryViewModel(
          repository: _StubRepo(),
          githubService: _StubGitHubService(),
        );

        await tester.pumpWidget(_wrapApp(vm));
        await tester.pumpAndSettle();

        // 初期状態はお気に入り
        expect(find.text('お気に入り'), findsOneWidget);

        // 右スワイプすると取得不可へ循環する
        await tester.fling(find.byType(PageView), const Offset(500, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('取得不可'), findsOneWidget);

        // ハンバーガーメニューから「表示するギャラリー」を開く
        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
        await tester.tap(find.text('表示するギャラリー'));
        await tester.pumpAndSettle();

        // Favorites のチェックボックスは ON かつ無効 (onChanged == null)
        final favTile = tester.widget<CheckboxListTile>(
          find.byKey(const ValueKey('visible_tab_checkbox_favorites')),
        );
        expect(favTile.value, isTrue);
        expect(favTile.onChanged, isNull);
        expect(find.text('常に表示'), findsOneWidget);

        // 表示中の「取得不可」をオフにする → 現在タブが非表示になりお気に入りへ戻る
        await tester.tap(
          find.byKey(const ValueKey('visible_tab_checkbox_unavailable')),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('閉じる'));
        await tester.pumpAndSettle();

        expect(find.text('お気に入り'), findsOneWidget);

        // 右スワイプすると取得不可を飛ばして候補になる
        await tester.fling(find.byType(PageView), const Offset(500, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('候補'), findsOneWidget);
      },
    );

    testWidgets(
      'Favorites 以外をすべて非表示にすると Favorites 単体表示になり、再表示でスワイプ復帰する',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'last_gist_id': 'dummy_master',
          'favorite_users': ['fav_user'],
        });

        final vm = GalleryViewModel(
          repository: _StubRepo(),
          githubService: _StubGitHubService(),
        );

        await tester.pumpWidget(_wrapApp(vm));
        await tester.pumpAndSettle();

        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
        await tester.tap(find.text('表示するギャラリー'));
        await tester.pumpAndSettle();

        for (final key in ['others', 'users', 'candidates', 'unavailable']) {
          await tester.tap(find.byKey(ValueKey('visible_tab_checkbox_$key')));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('閉じる'));
        await tester.pumpAndSettle();

        // 単一タブ時は PageView を描画せず Favorites のみ表示
        expect(find.text('お気に入り'), findsOneWidget);
        expect(find.byType(PageView), findsNothing);

        // 取得不可だけ再表示すると Favorites ↔ 取得不可 の2タブでスワイプできる
        await tester.tap(find.byIcon(Icons.menu));
        await tester.pumpAndSettle();
        await tester.tap(find.text('表示するギャラリー'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('visible_tab_checkbox_unavailable')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('閉じる'));
        await tester.pumpAndSettle();

        expect(find.byType(PageView), findsOneWidget);
        await tester.fling(find.byType(PageView), const Offset(-500, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('取得不可'), findsOneWidget);
      },
    );
  });
}
