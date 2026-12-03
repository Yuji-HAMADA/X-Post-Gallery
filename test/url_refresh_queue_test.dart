import 'dart:convert';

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
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
import 'package:x_post_gallery/screens/gallery/user_gallery_swipe_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

class _MockRepo extends GalleryRepository {
  @override
  Future<bool> isAdminAuthenticated() async => true;

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async =>
      [];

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
          fullText: 'p1',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: const ['https://example.com/1.jpg'],
          username: 'fav_user_1',
        ),
        TweetItem(
          id: '2',
          fullText: 'p2',
          createdAt: '2026-05-01 09:00:00 JST',
          mediaUrls: const ['https://example.com/2.jpg'],
          username: 'other_user_1',
        ),
      ],
      userGists: const {
        'fav_user_1': 'g1',
        'other_user_1': 'g2',
      },
      userGistEntries: const {
        'fav_user_1': UserGistEntry(gistId: 'g1'),
        'other_user_1': UserGistEntry(gistId: 'g2'),
      },
    );
  }
}

class _FakeGitHubService extends GitHubService {
  final Map<String, String> gistFiles = {};
  final List<List<String>> recordedRefreshCalls = [];
  int updateCallCount = 0;

  @override
  String get activeFetchQueueGistId => 'slot0_gist';

  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-12-01T00:00:00Z',
      };

  @override
  Future<String?> fetchGistContent(String gistId, String filename) async {
    return gistFiles['$gistId/$filename'];
  }

  @override
  Future<bool> updateGistFile({
    required String gistId,
    required String filename,
    required String content,
  }) async {
    updateCallCount++;
    gistFiles['$gistId/$filename'] = content;
    return true;
  }

  @override
  Future<bool> addUsersToRefreshQueue(List<String> usernames) async {
    recordedRefreshCalls.add(List<String>.from(usernames));
    if (gistFiles.isNotEmpty) {
      return super.addUsersToRefreshQueue(usernames);
    }
    return true;
  }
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

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'tt_favorite_users': ['fav_user_1'],
      'tt_saved_gist_id': 'master_tiktok',
    });
    dotenv.loadFromString(
      envString:
          'MASTER_GIST_ID=master_x\nTIKTOK_MASTER_GIST_ID=master_tiktok\nIG_MASTER_GIST_ID=master_ig',
    );
  });

  test('DataSource.supportsUrlRefresh is true only for Instagram and TikTok', () {
    expect(DataSource.x.supportsUrlRefresh, isFalse);
    expect(DataSource.instagram.supportsUrlRefresh, isTrue);
    expect(DataSource.tiktok.supportsUrlRefresh, isTrue);
  });

  test('GitHubService.addUsersToRefreshQueue writes deduped refresh_urls entries to Slot 1', () async {
    final gh = _FakeGitHubService();
    gh.gistFiles['slot0_gist/fetch_queue.json'] = jsonEncode({
      'sibling_gist_id': 'slot1_gist',
      'users': [],
    });
    gh.gistFiles['slot1_gist/fetch_queue.json'] = jsonEncode({
      'users': [
        // 同ユーザーの通常フェッチジョブとは競合せず共存できる
        {'user': 'user_a', 'stop_on_existing': true, 'from_scratch': false},
        // 既存の未処理 refresh_urls は重複追加されない
        {'user': 'user_b', 'action': 'refresh_urls'},
      ],
    });

    final ok = await gh.addUsersToRefreshQueue([
      'user_a',
      'USER_A',
      'user_b',
      'user_c',
    ]);
    expect(ok, isTrue);
    expect(gh.updateCallCount, 1);

    final updated = jsonDecode(gh.gistFiles['slot1_gist/fetch_queue.json']!)
        as Map<String, dynamic>;
    final users = (updated['users'] as List).cast<Map<String, dynamic>>();
    expect(users.length, 4);
    expect(
      users.where((u) => u['action'] == 'refresh_urls').map((u) => u['user']),
      containsAllInOrder(['user_b', 'user_a', 'user_c']),
    );
  });

  testWidgets('UserGallerySwipePage: X では非表示、TikTok では URLを更新 を確認後にキュー登録する', (tester) async {
    final gh = _FakeGitHubService();
    final vm = GalleryViewModel(repository: _MockRepo(), githubService: gh);

    // X では「URLを更新」が表示されないこと
    await tester.pumpWidget(
      _wrapApp(
        const UserGallerySwipePage(
          usernames: ['user_x'],
          userGistIds: ['gx'],
          initialIndex: 0,
        ),
        vm,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.text('URLを更新'), findsNothing);

    // メニューを閉じて TikTok に切替
    Navigator.of(tester.element(find.text('画像取得'))).pop();
    await tester.pumpAndSettle();
    await vm.switchSource(DataSource.tiktok);
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.text('URLを更新'), findsOneWidget);

    await tester.tap(find.text('URLを更新'));
    await tester.pumpAndSettle();
    expect(find.text('URL更新を予約'), findsOneWidget);

    await tester.tap(find.text('実行'));
    await tester.pumpAndSettle();
    expect(gh.recordedRefreshCalls, [
      ['user_x'],
    ]);
  });

  testWidgets('GalleryPage メイン画面: TikTok の Favorites タブから URLを更新 をキュー登録できる', (tester) async {
    final gh = _FakeGitHubService();
    final vm = GalleryViewModel(repository: _MockRepo(), githubService: gh);
    await vm.switchSource(DataSource.tiktok);

    await tester.pumpWidget(_wrapApp(const GalleryPage(), vm));
    await tester.pumpAndSettle();

    // ピン留め(初期タブ) -> お気に入りタブへスワイプ
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('お気に入り'), findsWidgets);

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.text('URLを更新'), findsOneWidget);

    await tester.tap(find.text('URLを更新'));
    await tester.pumpAndSettle();
    expect(find.text('URL更新を予約'), findsOneWidget);

    await tester.tap(find.text('実行'));
    await tester.pumpAndSettle();
    expect(gh.recordedRefreshCalls, [
      ['fav_user_1'],
    ]);
  });
}
