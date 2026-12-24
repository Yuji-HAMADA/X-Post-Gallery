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
          fullText: '@sample_user: multi image',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: const [
            'https://example.com/1a.jpg',
            'https://example.com/1b.jpg',
          ],
          username: 'sample_user',
        ),
      ],
      userGists: const {'sample_user': 'child_1'},
      userGistEntries: const {
        'sample_user': UserGistEntry(gistId: 'child_1'),
      },
    );
  }

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async =>
      [];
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

  test('GalleryViewModel persists and restores randomViewMode (default vertical)', () async {
    final vm = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(),
    );
    expect(vm.randomViewMode, GalleryRepository.randomViewModeVertical);
    expect(vm.isRandomVerticalScroll, isTrue);

    await vm.setRandomViewMode(GalleryRepository.randomViewModeHorizontal);
    expect(vm.isRandomVerticalScroll, isFalse);

    final vm2 = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(),
    );
    await vm2.loadRandomViewMode();
    expect(vm2.randomViewMode, GalleryRepository.randomViewModeHorizontal);
    expect(vm2.isRandomVerticalScroll, isFalse);
  });

  testWidgets('GalleryPage & UserGallerySwipePage hamburger menus can switch randomViewMode', (tester) async {
    final vm = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('master_1');
    expect(vm.isRandomVerticalScroll, isTrue);

    // メイン画面ハンバーガーメニューから横スワイプへ切替
    await tester.pumpWidget(_wrapApp(const GalleryPage(), vm));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    final viewModeFinder = find.text('ランダム表示形式');
    expect(viewModeFinder, findsOneWidget);

    await tester.ensureVisible(viewModeFinder);
    await tester.pumpAndSettle();
    await tester.tap(viewModeFinder);
    await tester.pumpAndSettle();
    expect(find.text('横スワイプ（従来）'), findsOneWidget);
    expect(find.text('縦スクロール（1列）'), findsOneWidget);

    await tester.tap(find.text('横スワイプ（従来）'));
    await tester.pumpAndSettle();
    expect(vm.isRandomVerticalScroll, isFalse);

    // アカウント画面ハンバーガーメニューから縦スクロールへ戻す
    await tester.pumpWidget(
      _wrapApp(
        const UserGallerySwipePage(
          usernames: ['sample_user'],
          userGistIds: ['child_1'],
          initialIndex: 0,
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ランダム表示形式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('縦スクロール（1列）'));
    await tester.pumpAndSettle();
    expect(vm.isRandomVerticalScroll, isTrue);
  });

  testWidgets('RandomGallerySwipePage renders 1-column vertical scroll with horizontal multi-image swipe and AppBar toggle', (tester) async {
    final vm = GalleryViewModel(
      repository: _StubRepo(),
      githubService: _StubGitHubService(),
    );
    await vm.loadGallery('master_1');
    await vm.setRandomViewMode(GalleryRepository.randomViewModeVertical);

    final preloaded = [
      TweetItem(
        id: '101',
        fullText: '@sample_user: multi image post',
        createdAt: '2026-05-01 10:00:00 JST',
        mediaUrls: const [
          'https://example.com/101a.jpg',
          'https://example.com/101b.jpg',
        ],
        username: 'sample_user',
      ),
      TweetItem(
        id: '102',
        fullText: '@sample_user: single image post',
        createdAt: '2026-05-02 10:00:00 JST',
        mediaUrls: const ['https://example.com/102.jpg'],
        username: 'sample_user',
      ),
    ];

    await tester.pumpWidget(
      _wrapApp(
        RandomGallerySwipePage(
          usernames: const ['sample_user'],
          title: 'Favorites',
          preloadedItems: preloaded,
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();

    // 縦スクロールモードでは extendBodyBehindAppBar=true・タイトル非表示・ListView + 1列 TweetGridItem が表示されること
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(scaffold.extendBodyBehindAppBar, isTrue);
    expect(find.text('Favorites'), findsNothing);
    expect(find.byType(ListView), findsOneWidget);
    expect(find.byType(DetailImageItem), findsNothing);
    expect(find.byType(TweetGridItem), findsWidgets);
    expect(find.text('@sample_user'), findsWidgets);

    // 複数画像ポストは 1列表示と同様に横スワイプ用 PageView を持ち、インジケータは下部配置であること
    final gridItem =
        tester.widgetList<TweetGridItem>(find.byType(TweetGridItem)).first;
    expect(gridItem.columnCount, 1);
    expect(gridItem.alwaysAllowHorizontalSwipe, isTrue);
    expect(gridItem.pageIndicatorAtBottom, isTrue);

    // 縦スクロール画面のハンバーガーメニューから横スワイプ表示へ切り替えられること
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ランダム表示形式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('横スワイプ（従来）'));
    await tester.pumpAndSettle();
    expect(vm.isRandomVerticalScroll, isFalse);
    expect(find.byType(DetailImageItem), findsOneWidget);

    // 再度 AppBar アイコンで縦スクロール表示へ戻せること
    await tester.tap(find.byIcon(Icons.view_day_outlined));
    await tester.pumpAndSettle();
    expect(vm.isRandomVerticalScroll, isTrue);
    expect(find.byType(ListView), findsOneWidget);
  });
}
