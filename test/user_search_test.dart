import 'dart:async';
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
import 'package:x_post_gallery/screens/gallery/components/user_card.dart';
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
import 'package:x_post_gallery/screens/gallery/user_gallery_swipe_page.dart';
import 'package:x_post_gallery/screens/gallery/user_search_results_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

const _transparentImage = <int>[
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
  int get contentLength => _transparentImage.length;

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
    return Stream<List<int>>.value(_transparentImage).listen(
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

class _FakeGitHubService extends GitHubService {
  _FakeGitHubService()
      : super(
          token: 'fake_token',
          owner: 'tester',
          fetchQueueGistId: '',
          igFetchQueueGistId: '',
          tiktokFetchQueueGistId: '',
        );

  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-11-29T06:00:00Z',
      };
}

class _FakeGalleryRepository extends GalleryRepository {
  final GalleryData initialMaster;
  final Map<String, List<TweetItem>> userItemsMap;

  _FakeGalleryRepository(this.initialMaster, this.userItemsMap);

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async =>
      initialMaster;

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async =>
      List<TweetItem>.from(userItemsMap[username] ?? const []);
}

Widget _wrapLocalized(Widget child, {GalleryViewModel? vm}) {
  final app = MaterialApp(
    locale: const Locale('ja'),
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: AppLocalizations.supportedLocales,
    home: child,
  );
  if (vm == null) return app;
  return ChangeNotifierProvider<GalleryViewModel>.value(value: vm, child: app);
}

void main() {
  setUpAll(() {
    HttpOverrides.global = _TestHttpOverrides();
    dotenv.loadFromString(
      envString: 'MASTER_GIST_ID=master_gist_1\nGITHUB_USERNAME=tester',
    );
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'saved_gist_id': 'master_gist_1',
    });
  });

  TweetItem makePost(String id, String username, String createdAt) => TweetItem(
        id: id,
        fullText: '@$username: post $id',
        createdAt: createdAt,
        mediaUrls: ['https://example.com/$id.jpg'],
        username: username,
      );

  Future<GalleryViewModel> createLoadedVm() async {
    final favPost = makePost('10', 'fav_aro_user', '2026-11-29 10:00:00 JST');
    final regPost = makePost('11', 'sample_aro_1', '2026-11-28 10:00:00 JST');
    final candPost = makePost('12', 'cand_aro', '2026-11-27 10:00:00 JST');
    final otherPost = makePost('13', 'unrelated', '2026-11-29 12:00:00 JST');

    final repo = _FakeGalleryRepository(
      GalleryData(
        userName: 'Master',
        items: [favPost, regPost, candPost, otherPost],
        userGists: const {
          'fav_aro_user': 'g1',
          'sample_aro_1': 'g2',
          'cand_aro': 'g3',
          'unrelated': 'g4',
        },
        userGistEntries: const {
          'fav_aro_user': UserGistEntry(gistId: 'g1'),
          'sample_aro_1': UserGistEntry(gistId: 'g2'),
          'cand_aro': UserGistEntry(gistId: 'g3', isCandidate: true),
          'unrelated': UserGistEntry(gistId: 'g4'),
        },
      ),
      {
        'fav_aro_user': [favPost],
        'sample_aro_1': [regPost],
        'cand_aro': [candPost],
        'unrelated': [otherPost],
      },
    );
    final vm = GalleryViewModel(
      repository: repo,
      githubService: _FakeGitHubService(),
    );
    await vm.loadGallery('master_gist_1');
    return vm;
  }

  group('findMatchingUserEntries', () {
    test('部分一致（大文字小文字・先頭@無視）で抽出し、完全一致 → 前方一致 → その他部分一致の順に並ぶ', () {
      final items = [
        makePost('1', 'sample_aro_1', '2026-11-29 10:00:00 JST'),
        makePost('2', 'Aro_Prefix', '2026-11-28 10:00:00 JST'),
        makePost('3', 'aro', '2026-11-27 10:00:00 JST'),
        makePost('4', 'other_user', '2026-11-29 12:00:00 JST'),
      ];

      final res = findMatchingUserEntries(
        query: ' @ARO ',
        usernames: const ['sample_aro_1', 'Aro_Prefix', 'aro', 'other_user'],
        items: items,
      );

      expect(res.map((e) => e.key).toList(), ['aro', 'Aro_Prefix', 'sample_aro_1']);
    });

    test('2文字未満のクエリは空リストを返す', () {
      final res = findMatchingUserEntries(
        query: 'a',
        usernames: const ['alpha', 'beta'],
        items: const [],
      );
      expect(res, isEmpty);
    });
  });

  group('Realtime AppBar User Search', () {
    testWidgets('メイン画面 AppBar の検索アイコンから開き、2文字以上でリアルタイム絞り込み・タップ遷移できる', (
      tester,
    ) async {
      final vm = await createLoadedVm();

      await tester.pumpWidget(_wrapLocalized(const GalleryPage(), vm: vm));
      await tester.pumpAndSettle();

      // メイン画面 AppBar の検索アイコンをタップ
      final searchIcon = find.byIcon(Icons.search);
      expect(searchIcon, findsOneWidget);
      await tester.tap(searchIcon);
      await tester.pumpAndSettle();

      expect(find.byType(UserSearchResultsPage), findsOneWidget);

      // 1文字のみ入力: まだ検索せずガイド表示
      await tester.enterText(find.byType(TextField), 'a');
      await tester.pumpAndSettle();
      expect(find.text('2文字以上入力してください'), findsOneWidget);
      expect(find.byType(UserCard), findsNothing);

      // 3文字（aro）入力: リアルタイムに全ギャラリー横断で3件ヒット
      await tester.enterText(find.byType(TextField), 'aro');
      await tester.pumpAndSettle();
      expect(find.byType(UserCard), findsNWidgets(3));
      expect(find.text('@sample_aro_1'), findsOneWidget);
      expect(find.text('@fav_aro_user'), findsOneWidget);
      expect(find.text('@cand_aro'), findsOneWidget);
      expect(find.text('@unrelated'), findsNothing);
      expect(find.byIcon(Icons.person_add_alt_1), findsOneWidget);

      // さらに絞り込み（sample_aro_1）: 1件に絞り込まれ、完全一致のため新規追加ボタンは非表示
      await tester.enterText(find.byType(TextField), 'sample_aro_1');
      await tester.pumpAndSettle();
      expect(find.byType(UserCard), findsOneWidget);
      expect(find.text('@sample_aro_1'), findsOneWidget);
      expect(find.byIcon(Icons.person_add_alt_1), findsNothing);

      // カードタップで UserGallerySwipePage へ遷移
      await tester.tap(find.text('@sample_aro_1'));
      await tester.pumpAndSettle();
      expect(find.byType(UserGallerySwipePage), findsOneWidget);
    });

    testWidgets('0件ヒット時は新規追加ボタンが表示され、クリアボタンで入力を初期化できる', (tester) async {
      final vm = await createLoadedVm();

      await tester.pumpWidget(
        _wrapLocalized(const UserSearchResultsPage(), vm: vm),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'zzz_new');
      await tester.pumpAndSettle();
      expect(find.text('ユーザーが見つかりません'), findsOneWidget);
      expect(find.text('@zzz_new を新規追加'), findsOneWidget);

      // クリアボタンで初期状態に戻る
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.text('2文字以上入力してください'), findsOneWidget);
    });

    testWidgets('TikTok では検索画面の新規ユーザー追加ボタンが無効化（トーンダウン）される', (tester) async {
      final vm = await createLoadedVm();
      await vm.switchSource(DataSource.tiktok);

      await tester.pumpWidget(
        _wrapLocalized(const UserSearchResultsPage(), vm: vm),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'zzz_new');
      await tester.pumpAndSettle();

      // AppBar の新規追加アイコンボタンが無効であること
      final appBarAddBtn = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.person_add_alt_1),
      );
      expect(appBarAddBtn.onPressed, isNull);

      // 0件時の新規追加ボタンも無効であること
      final bodyAddBtn = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text('@zzz_new を新規追加'),
          matching: find.bySubtype<ButtonStyleButton>(),
        ),
      );
      expect(bodyAddBtn.onPressed, isNull);
    });
  });
}
