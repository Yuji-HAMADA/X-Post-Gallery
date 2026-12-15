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
import 'package:x_post_gallery/screens/gallery/user_gallery_swipe_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

class MockGalleryRepoForSwipe extends GalleryRepository {
  final GalleryData? masterData;

  MockGalleryRepoForSwipe({this.masterData});

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async =>
      masterData ??
      GalleryData(
        userName: 'Master',
        items: const [],
        userGists: const {},
      );

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async => [];
}

class MockGitHubServiceForSwipe extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-12-14T00:00:00Z',
      };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_123');
  });

  testWidgets('UserGallerySwipePage has hamburger menu with fetch and delete user options', (tester) async {
    final vm = GalleryViewModel(
      repository: MockGalleryRepoForSwipe(),
      githubService: MockGitHubServiceForSwipe(),
    );

    await tester.pumpWidget(
      ChangeNotifierProvider<GalleryViewModel>.value(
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
          home: UserGallerySwipePage(
            usernames: ['test_user'],
            userGistIds: ['test_gist'],
            initialIndex: 0,
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    // ハンバーガーメニューアイコンが存在すること
    final menuButton = find.byIcon(Icons.menu);
    expect(menuButton, findsOneWidget);

    // AppBar上に直接 add や close アイコンがないこと
    expect(find.byIcon(Icons.add), findsNothing);
    expect(find.byIcon(Icons.close), findsNothing);

    // ハンバーガーメニューをタップして開く
    await tester.tap(menuButton);
    await tester.pumpAndSettle();

    // メニュー項目として画像取得(Icons.add)、列数(Icons.grid_view)、ユーザー削除(Icons.close)が表示されていること
    expect(find.byIcon(Icons.add), findsOneWidget);
    expect(find.byIcon(Icons.grid_view), findsOneWidget);
    expect(find.byIcon(Icons.close), findsOneWidget);
    expect(find.text('画像取得'), findsOneWidget);
    expect(find.text('列数'), findsOneWidget);
    expect(find.text('ユーザーを削除'), findsOneWidget);

    // 誤操作防止のためユーザー削除ボタンが最下部に配置されていること
    final deletePos = tester.getCenter(find.text('ユーザーを削除'));
    final colPos = tester.getCenter(find.text('列数'));
    final addPos = tester.getCenter(find.text('画像取得'));
    expect(addPos.dy < colPos.dy, isTrue);
    expect(colPos.dy < deletePos.dy, isTrue);

    // X では「画像取得」メニュー項目が有効であること
    final fetchMenuItem = tester.widget<PopupMenuItem<String>>(
      find.ancestor(
        of: find.text('画像取得'),
        matching: find.byType(PopupMenuItem<String>),
      ),
    );
    expect(fetchMenuItem.enabled, isTrue);
  });

  testWidgets('TikTok ではハンバーガーメニューの「画像取得」が無効化されトーンダウン表示される', (tester) async {
    final vm = GalleryViewModel(
      repository: MockGalleryRepoForSwipe(),
      githubService: MockGitHubServiceForSwipe(),
    );
    await vm.switchSource(DataSource.tiktok);

    await tester.pumpWidget(
      ChangeNotifierProvider<GalleryViewModel>.value(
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
          home: UserGallerySwipePage(
            usernames: ['tiktok_user'],
            userGistIds: ['tiktok_gist'],
            initialIndex: 0,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();

    final fetchTextFinder = find.text('画像取得');
    expect(fetchTextFinder, findsOneWidget);
    final fetchMenuItem = tester.widget<PopupMenuItem<String>>(
      find.ancestor(
        of: fetchTextFinder,
        matching: find.byType(PopupMenuItem<String>),
      ),
    );
    expect(fetchMenuItem.enabled, isFalse);

    final ctx = tester.element(fetchTextFinder);
    final disabledColor = Theme.of(ctx).disabledColor;
    final fetchIcon = tester.widget<Icon>(find.byIcon(Icons.add));
    final fetchText = tester.widget<Text>(fetchTextFinder);
    expect(fetchIcon.color, disabledColor);
    expect(fetchText.style?.color, disabledColor);
  });

  testWidgets(
    'AppBar に排他ピン/お気に入りボタンと全件取得済み(isFullFetched)バッジが表示され、短押し・長押し・メニューで切替できる',
    (tester) async {
      final repo = MockGalleryRepoForSwipe(
        masterData: GalleryData(
          userName: 'Master',
          items: const [],
          userGists: const {
            'verified_user': 'gist_v',
            'fetched_only_user': 'gist_f',
            'plain_user': 'gist_p',
          },
          userGistEntries: {
            'verified_user': UserGistEntry(
              gistId: 'gist_v',
              isFullFetched: true,
              isFullClassified: true,
            ),
            'fetched_only_user': UserGistEntry(
              gistId: 'gist_f',
              isFullFetched: true,
              isFullClassified: false,
            ),
            'plain_user': UserGistEntry(
              gistId: 'gist_p',
              isFullFetched: false,
            ),
          },
        ),
      );
      final vm = GalleryViewModel(
        repository: repo,
        githubService: MockGitHubServiceForSwipe(),
      );
      await vm.loadGallery('master_123');

      Future<void> pumpForUser(String user, String gist) async {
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
              home: UserGallerySwipePage(
                key: ValueKey(user),
                usernames: [user],
                userGistIds: [gist],
                initialIndex: 0,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // 1. 全件取得＋分類済みアカウント: 緑の verified バッジが排他ステータスボタンの左側に表示される
      await pumpForUser('verified_user', 'gist_v');
      final badgeFinder = find.byKey(
        const ValueKey('account_full_fetched_badge_verified_user'),
      );
      final statusFinder = find.byKey(
        const ValueKey('account_status_action_verified_user'),
      );
      expect(badgeFinder, findsOneWidget);
      expect(statusFinder, findsOneWidget);
      expect(
        tester.getCenter(badgeFinder).dx < tester.getCenter(statusFinder).dx,
        isTrue,
      );
      final badgeIcon = tester.widget<Icon>(
        find.descendant(of: badgeFinder, matching: find.byType(Icon)),
      );
      expect(badgeIcon.icon, Icons.verified);
      expect(badgeIcon.color, Colors.greenAccent);
      expect(find.byTooltip('全件取得・分類済み'), findsOneWidget);

      // isFullClassified=true のため Fetch Settings の ∞ アイコンはグレーアウト（無効）
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pumpAndSettle();
      await tester.tap(find.text('画像取得'));
      await tester.pumpAndSettle();
      final classifiedSeg = tester.widget<SegmentedButton<dynamic>>(
        find.byWidgetPredicate((w) => w is SegmentedButton),
      );
      expect(
        classifiedSeg.segments.last.enabled,
        isFalse,
      );
      await tester.tap(find.text('キャンセル'));
      await tester.pumpAndSettle();

      // 初期状態（非お気に入り）: favorite_border で、独立した push_pin_outlined ボタンは AppBar にない
      expect(find.byIcon(Icons.push_pin_outlined), findsNothing);
      Icon currentStatusIcon() => tester.widget<Icon>(
        find.descendant(of: statusFinder, matching: find.byType(Icon)),
      );
      expect(currentStatusIcon().icon, Icons.favorite_border);

      // 短押し -> お気に入りON (赤ハート)
      await tester.tap(statusFinder);
      await tester.pumpAndSettle();
      expect(vm.isFavorite('verified_user'), isTrue);
      expect(currentStatusIcon().icon, Icons.favorite);
      expect(currentStatusIcon().color, Colors.redAccent);

      // 長押し -> ピン留めON (琥珀ピン、排他表示でハートは消える)
      await tester.longPress(statusFinder);
      await tester.pumpAndSettle();
      expect(vm.isPinned('verified_user'), isTrue);
      expect(currentStatusIcon().icon, Icons.push_pin);
      expect(currentStatusIcon().color, Colors.amber);

      // ハンバーガーメニューからピン留め解除 -> お気に入り状態 (赤ハート) に戻る
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pumpAndSettle();
      expect(find.text('ピン留めを解除'), findsOneWidget);
      await tester.tap(find.text('ピン留めを解除'));
      await tester.pumpAndSettle();
      expect(vm.isPinned('verified_user'), isFalse);
      expect(vm.isFavorite('verified_user'), isTrue);
      expect(currentStatusIcon().icon, Icons.favorite);

      // 短押し -> お気に入り解除 (空ハート)
      await tester.tap(statusFinder);
      await tester.pumpAndSettle();
      expect(vm.isFavorite('verified_user'), isFalse);
      expect(currentStatusIcon().icon, Icons.favorite_border);

      // 非お気に入りから長押し -> 自動でお気に入り＋ピン留めON (琥珀ピン)
      await tester.longPress(statusFinder);
      await tester.pumpAndSettle();
      expect(vm.isFavorite('verified_user'), isTrue);
      expect(vm.isPinned('verified_user'), isTrue);
      expect(currentStatusIcon().icon, Icons.push_pin);

      // 2. 全件取得のみ（未分類）アカウント: オレンジの verified バッジ＆Fetch Settings の ∞ は有効
      await pumpForUser('fetched_only_user', 'gist_f');
      final fetchedBadgeFinder = find.byKey(
        const ValueKey('account_full_fetched_badge_fetched_only_user'),
      );
      expect(fetchedBadgeFinder, findsOneWidget);
      final fetchedBadgeIcon = tester.widget<Icon>(
        find.descendant(of: fetchedBadgeFinder, matching: find.byType(Icon)),
      );
      expect(fetchedBadgeIcon.icon, Icons.verified);
      expect(fetchedBadgeIcon.color, Colors.orangeAccent);
      expect(find.byTooltip('全件取得済み'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.menu));
      await tester.pumpAndSettle();
      await tester.tap(find.text('画像取得'));
      await tester.pumpAndSettle();
      final fetchedOnlySeg = tester.widget<SegmentedButton<dynamic>>(
        find.byWidgetPredicate((w) => w is SegmentedButton),
      );
      expect(
        fetchedOnlySeg.segments.last.enabled,
        isTrue,
      );
      await tester.tap(find.text('キャンセル'));
      await tester.pumpAndSettle();

      // 3. 未取得完了アカウント: verified バッジは非表示
      await pumpForUser('plain_user', 'gist_p');
      expect(
        find.byKey(const ValueKey('account_full_fetched_badge_plain_user')),
        findsNothing,
      );
      expect(find.byIcon(Icons.verified), findsNothing);
    },
  );
}
