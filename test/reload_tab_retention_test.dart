import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

class _MockRepoForReload extends GalleryRepository {
  bool reloadCalled = false;

  @override
  Future<String?> getSavedGistId() async => 'dummy_master';

  @override
  Future<void> clearCache() async {
    reloadCalled = true;
  }

  @override
  Future<GalleryData> fetchGalleryData(String gistId, {String? remoteUpdatedAt}) async {
    return GalleryData(
      userName: 'test',
      items: [
        TweetItem(
          id: '1',
          fullText: '@user1: test 1',
          createdAt: '2026-11-15 00:00:00 JST',
          mediaUrls: ['https://example.com/1.jpg'],
        ),
        TweetItem(
          id: '2',
          fullText: '@cand1: test 2',
          createdAt: '2026-11-15 01:00:00 JST',
          mediaUrls: ['https://example.com/2.jpg'],
        ),
      ],
      userGists: {
        'user1': 'g1',
        'cand1': 'g2',
      },
      userPriorities: {},
      userGistEntries: {},
    );
  }

  @override
  Future<Set<String>> loadFavoriteUsers() async => {'user1'};

  @override
  Future<Map<String, int>> loadUserPriorities() async => {};
}

class _MockGitHubServiceForReload extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async {
    return {'exists': true, 'updatedAt': '2026-11-15T00:00:00Z'};
  }
}

void main() {
  setUpAll(() {
    SharedPreferences.setMockInitialValues({'saved_gist_id': 'dummy_master'});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=dummy_master');
  });

  testWidgets('Active tab is retained on reload', (tester) async {
    final repo = _MockRepoForReload();
    final github = _MockGitHubServiceForReload();
    final vm = GalleryViewModel(repository: repo, githubService: github);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: vm,
        child: const MaterialApp(
          locale: Locale('ja'),
          localizationsDelegates: [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: GalleryPage(),
        ),
      ),
    );

    // 初回ロード完了を待機
    await tester.pumpAndSettle();

    // 初期タブは「ピン留め」
    expect(find.text('ピン留め'), findsWidgets);

    final pageView = find.byType(PageView);
    expect(pageView, findsOneWidget);

    // 2番目のタブ「お気に入り」（Favorites）へスワイプ
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('お気に入り'), findsWidgets);

    // 3番目のタブ「その他」（Others）へスワイプ
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();

    // 「その他」タブになっていることを確認
    expect(find.text('その他'), findsWidgets);

    // 再読み込みボタンをタップ
    final reloadBtn = find.byTooltip('再読み込み');
    expect(reloadBtn, findsOneWidget);
    await tester.tap(reloadBtn);
    await tester.pump();
    await tester.pumpAndSettle();

    // リロード後も「その他」タブが維持されていること
    expect(find.text('その他'), findsWidgets);
    expect(repo.reloadCalled, isTrue);

    // 3番目のタブ「ユーザー」（Users）へスワイプ
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();

    // 「ユーザー」タブになっていることを確認
    expect(find.text('ユーザー'), findsWidgets);

    // 再読み込みボタンをタップ
    repo.reloadCalled = false;
    await tester.tap(reloadBtn);
    await tester.pump();

    // リロード完了
    await tester.pumpAndSettle();

    // リロード後も「ユーザー」タブが維持されていること（お気に入りに戻っていないこと）
    expect(find.text('ユーザー'), findsWidgets);
    expect(repo.reloadCalled, isTrue);

    // さらに「候補」（Candidate）タブへスワイプ
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('候補'), findsWidgets);

    // 再読み込み
    repo.reloadCalled = false;
    await tester.tap(reloadBtn);
    await tester.pump();
    await tester.pumpAndSettle();

    // リロード後も「候補」タブが維持されていること
    expect(find.text('候補'), findsWidgets);
    expect(repo.reloadCalled, isTrue);
  });

  testWidgets('Cyclic gallery tab navigation (Pinned <-> Favorites <-> Others <-> Users <-> Candidate <-> Unavailable <-> Pinned)', (tester) async {
    final repo = _MockRepoForReload();
    final github = _MockGitHubServiceForReload();
    final vm = GalleryViewModel(repository: repo, githubService: github);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: vm,
        child: const MaterialApp(
          locale: Locale('ja'),
          localizationsDelegates: [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: GalleryPage(),
        ),
      ),
    );

    await tester.pumpAndSettle();

    // 1. 初期状態: 「ピン留め」
    expect(find.text('ピン留め'), findsWidgets);

    final pageView = find.byType(PageView);
    expect(pageView, findsOneWidget);

    // 2. 「ピン留め」で右スワイプ -> 「取得不可」へサイクリック遷移
    await tester.fling(pageView, const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('取得不可'), findsWidgets);

    // 3. 「取得不可」でさらに右スワイプ -> 「候補」へ遷移
    await tester.fling(pageView, const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('候補'), findsWidgets);

    // 4. 「候補」でさらに右スワイプ -> 「ユーザー」へ遷移
    await tester.fling(pageView, const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('ユーザー'), findsWidgets);

    // 5. 「ユーザー」でさらに右スワイプ -> 「その他」へ遷移
    await tester.fling(pageView, const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('その他'), findsWidgets);

    // 6. 「その他」でさらに右スワイプ -> 「お気に入り」へ遷移
    await tester.fling(pageView, const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('お気に入り'), findsWidgets);

    // 7. 「お気に入り」でさらに右スワイプ -> 「ピン留め」へ遷移
    await tester.fling(pageView, const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('ピン留め'), findsWidgets);

    // 8. 「ピン留め」で左スワイプ（順方向）-> 「お気に入り」へ遷移
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('お気に入り'), findsWidgets);

    // 9. 「お気に入り」で左スワイプ -> 「その他」へ遷移
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('その他'), findsWidgets);

    // 10. 「その他」で左スワイプ -> 「ユーザー」へ遷移
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('ユーザー'), findsWidgets);

    // 11. 「ユーザー」で左スワイプ -> 「候補」へ遷移
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('候補'), findsWidgets);

    // 12. 「候補」で左スワイプ -> 「取得不可」へ遷移
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('取得不可'), findsWidgets);

    // 13. 「取得不可」で左スワイプ -> 「ピン留め」へサイクリック遷移
    await tester.fling(pageView, const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('ピン留め'), findsWidgets);
  });

  testWidgets('Favorites download action is in hamburger menu (not AppBar) on Pinned/Favorites and hidden on non-Favorites tabs', (tester) async {
    final repo = _MockRepoForReload();
    final github = _MockGitHubServiceForReload();
    final vm = GalleryViewModel(repository: repo, githubService: github);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: vm,
        child: const MaterialApp(
          locale: Locale('ja'),
          localizationsDelegates: [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: GalleryPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Pinned タブ: AppBar にアップロードのみあり、ダウンロードは無いこと
    expect(find.text('ピン留め'), findsWidgets);
    expect(find.byIcon(Icons.cloud_upload), findsOneWidget);
    expect(find.byIcon(Icons.cloud_download), findsNothing);

    // ハンバーガーメニュー内にダウンロードがあること
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.cloud_download), findsOneWidget);
    expect(find.text('Gistから読込'), findsOneWidget);

    // メニューを閉じて「お気に入り」タブへ移動してもアップロード＆ダウンロードが使えること
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('お気に入り'), findsWidgets);
    expect(find.byIcon(Icons.cloud_upload), findsOneWidget);

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.cloud_download), findsOneWidget);

    // メニューを閉じて「その他」タブへ移動するとダウンロード項目が非表示になること
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('その他'), findsWidgets);

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.cloud_download), findsNothing);
  });
}
