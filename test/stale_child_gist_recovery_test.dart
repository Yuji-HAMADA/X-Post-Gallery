import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/screens/gallery/user_gallery_swipe_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

class _MigrationStubRepo extends GalleryRepository {
  Map<String, UserGistEntry> currentMasterEntries;
  final Map<String, Map<String, List<TweetItem>>> childGistTweets;
  final List<String> fetchedGistIds = [];

  _MigrationStubRepo({
    required this.currentMasterEntries,
    required this.childGistTweets,
  });

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    return GalleryData(
      userName: 'master',
      items: const [],
      userGists: {
        for (final e in currentMasterEntries.entries) e.key: e.value.gistId,
      },
      userPriorities: const {},
      userGistEntries: Map<String, UserGistEntry>.from(currentMasterEntries),
    );
  }

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async {
    fetchedGistIds.add(gistId);
    final users = childGistTweets[gistId];
    if (users == null) return [];
    return List<TweetItem>.from(users[username] ?? const []);
  }

  @override
  Future<Set<String>> loadFavoriteUsers() async => const {};
  @override
  Future<Map<String, int>> loadUserPriorities() async => const {};
  @override
  Future<bool> hasSavedUserPriorities() async => true;
}

class _StubGitHub extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
    'exists': true,
    'updatedAt': '2026-12-10T09:00:00Z',
  };
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_migration');
  });

  group('Stale child Gist recovery after shared->dedicated migration', () {
    test('fetchUserItems re-resolves gistId from Master Gist and retries when old Gist returns empty', () async {
      const migratedTweets = [
        TweetItem(
          id: '200',
          fullText: 'new post',
          createdAt: '2026-12-10 18:01:00 JST',
          mediaUrls: ['https://example.com/200a.jpg', 'https://example.com/200b.jpg'],
        ),
        TweetItem(
          id: '100',
          fullText: 'old post',
          createdAt: '2026-12-09 18:01:00 JST',
          mediaUrls: ['https://example.com/100.jpg'],
        ),
      ];

      final repo = _MigrationStubRepo(
        currentMasterEntries: {
          'alice': const UserGistEntry(
            gistId: 'g_old_shared',
            mediaCount: 2,
            postCount: 1,
          ),
        },
        childGistTweets: {
          // 移行後の旧共有Gistには alice がもう存在しない
          'g_old_shared': {},
          // 新単独Gistには全ツイートが存在する
          'g_new_dedicated': {'alice': migratedTweets},
        },
      );

      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHub(),
      );
      // 移行前の Master Gist を読み込み済み（アプリ内に g_old_shared がキャッシュされている状態）
      await vm.loadGallery('master_migration');
      expect(vm.getGistIdForUser('alice'), 'g_old_shared');

      // リモートの Master Gist が新単独Gistへ更新された状態を模擬
      repo.currentMasterEntries = {
        'alice': const UserGistEntry(
          gistId: 'g_new_dedicated',
          mediaCount: 3,
          postCount: 2,
        ),
      };

      final items = await vm.fetchUserItems('alice');

      expect(items.length, 2);
      expect(items.first.id, '200');
      expect(repo.fetchedGistIds, ['g_old_shared', 'g_new_dedicated']);
      // メモリ上の gistId とメタ情報も新Gistに自動修復されていること
      expect(vm.getGistIdForUser('alice'), 'g_new_dedicated');
      expect(vm.getUserGistEntry('alice')?.postCount, 2);
      expect(vm.getUserGistEntry('alice')?.mediaCount, 3);
    });

    testWidgets('UserGallerySwipePage recovers migrated user posts and shows accurate counts', (tester) async {
      const migratedTweets = [
        TweetItem(
          id: '200',
          fullText: 'new post',
          createdAt: '2026-12-10 18:01:00 JST',
          mediaUrls: ['https://example.com/200a.jpg', 'https://example.com/200b.jpg'],
        ),
        TweetItem(
          id: '100',
          fullText: 'old post',
          createdAt: '2026-12-09 18:01:00 JST',
          mediaUrls: ['https://example.com/100.jpg'],
        ),
      ];

      final repo = _MigrationStubRepo(
        currentMasterEntries: {
          'alice': const UserGistEntry(
            gistId: 'g_old_shared',
            mediaCount: 1,
            postCount: 1,
          ),
        },
        childGistTweets: {
          'g_old_shared': {},
          'g_new_dedicated': {'alice': migratedTweets},
        },
      );
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHub(),
      );
      await vm.loadGallery('master_migration');

      // 画面遷移直前にリモートで移行が発生したケース
      repo.currentMasterEntries = {
        'alice': const UserGistEntry(
          gistId: 'g_new_dedicated',
          mediaCount: 3,
          postCount: 2,
        ),
      };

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
              usernames: ['alice'],
              userGistIds: ['g_old_shared'],
              initialIndex: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('3件 (2投稿)'), findsOneWidget);
      expect(vm.getGistIdForUser('alice'), 'g_new_dedicated');
      expect(vm.getUserGistEntry('alice')?.postCount, 2);
    });

    testWidgets('UserGallerySwipePage does not overwrite cached postCount to 0 when fetch returns empty', (tester) async {
      final repo = _MigrationStubRepo(
        currentMasterEntries: {
          'alice': const UserGistEntry(
            gistId: 'g_old_shared',
            mediaCount: 140,
            postCount: 120,
          ),
        },
        childGistTweets: {
          'g_old_shared': {},
        },
      );
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHub(),
      );
      await vm.loadGallery('master_migration');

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
              usernames: ['alice'],
              userGistIds: ['g_old_shared'],
              initialIndex: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 一時的な空取得でキャッシュ済みの投稿数・メディア数が 0 に上書きされないこと
      expect(vm.getUserGistEntry('alice')?.postCount, 120);
      expect(vm.getUserGistEntry('alice')?.mediaCount, 140);
    });
  });
}
