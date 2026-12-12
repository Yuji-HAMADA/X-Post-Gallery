import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/screens/gallery/components/user_card.dart';
import 'package:x_post_gallery/screens/gallery/user_gallery_swipe_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

class _StubRepoForCounts extends GalleryRepository {
  final Map<String, List<TweetItem>> userTweets;
  final Map<String, UserGistEntry> entries;

  _StubRepoForCounts({required this.userTweets, required this.entries});

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    return GalleryData(
      userName: 'master',
      items: const [],
      userGists: {for (final e in entries.entries) e.key: e.value.gistId},
      userPriorities: const {},
      userGistEntries: entries,
    );
  }

  @override
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async {
    return List<TweetItem>.from(userTweets[username] ?? const []);
  }

  @override
  Future<Set<String>> loadFavoriteUsers() async => const {};
  @override
  Future<Map<String, int>> loadUserPriorities() async => const {};
  @override
  Future<bool> hasSavedUserPriorities() async => true;
}

class _StubGitHubForCounts extends GitHubService {
  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
    'exists': true,
    'updatedAt': '2026-12-08T00:00:00Z',
  };
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_counts');
  });

  group('Media & X post count model and UI tests', () {
    test('TweetItem.mediaCount counts images and videos accurately', () {
      const singlePhoto = TweetItem(
        id: '1',
        fullText: '',
        createdAt: '',
        mediaUrls: ['https://example.com/1.jpg'],
      );
      const fourPhotos = TweetItem(
        id: '2',
        fullText: '',
        createdAt: '',
        mediaUrls: [
          'https://example.com/a.jpg',
          'https://example.com/b.jpg',
          'https://example.com/c.jpg',
          'https://example.com/d.jpg',
        ],
      );
      const videoPost = TweetItem(
        id: '3',
        fullText: '',
        createdAt: '',
        mediaUrls: ['https://example.com/thumb.jpg'],
        videoUrls: ['https://example.com/video.mp4'],
      );
      const videoOnly = TweetItem(
        id: '4',
        fullText: '',
        createdAt: '',
        mediaUrls: [],
        videoUrls: ['https://example.com/v1.mp4', 'https://example.com/v2.mp4'],
      );

      expect(singlePhoto.mediaCount, 1);
      expect(fourPhotos.mediaCount, 4);
      expect(videoPost.mediaCount, 1);
      expect(videoOnly.mediaCount, 2);
    });

    test('UserGistEntry and buildMasterGistJson preserve media_count, post_count, x_media_count, full_fetched, full_classified', () {
      final entry = UserGistEntry.fromDynamic({
        'gist_id': 'g_alice',
        'priority_updated_at': 0,
        'media_count': 248,
        'post_count': 120,
        'x_media_count': 850,
        'full_fetched': true,
        'full_classified': false,
      });
      expect(entry.mediaCount, 248);
      expect(entry.postCount, 120);
      expect(entry.xMediaCount, 850);
      expect(entry.isFullFetched, isTrue);
      expect(entry.isFullClassified, isFalse);

      // 後方互換: full_classified のみ true の既存エントリも isFullFetched=true と判定されること
      final legacyClassifiedEntry = UserGistEntry.fromDynamic({
        'gist_id': 'g_bob',
        'priority_updated_at': 0,
        'full_classified': true,
      });
      expect(legacyClassifiedEntry.isFullFetched, isTrue);
      expect(legacyClassifiedEntry.isFullClassified, isTrue);

      final repo = GalleryRepository();
      final jsonStr = repo.buildMasterGistJson(
        const [],
        userName: 'master',
        userGists: {'alice': 'g_alice', 'bob': 'g_bob'},
        userGistEntries: {'alice': entry, 'bob': legacyClassifiedEntry},
      );
      final decoded = json.decode(jsonStr) as Map<String, dynamic>;
      final alice = decoded['user_gists']['alice'] as Map<String, dynamic>;
      expect(alice['media_count'], 248);
      expect(alice['post_count'], 120);
      expect(alice['x_media_count'], 850);
      expect(alice['full_fetched'], isTrue);
      expect(alice.containsKey('full_classified'), isFalse);

      final bob = decoded['user_gists']['bob'] as Map<String, dynamic>;
      expect(bob['full_fetched'], isTrue);
      expect(bob['full_classified'], isTrue);
    });

    testWidgets('UserCard shows bottom-right media count pill only when > 0', (tester) async {
      const thumb = TweetItem(
        id: '1',
        fullText: '',
        createdAt: '',
        mediaUrls: [],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 150,
                  height: 200,
                  child: UserCard(
                    username: 'with_count',
                    thumbItem: thumb,
                    isFavorite: false,
                    mediaCount: 248,
                    columnCount: 2,
                    onTap: () {},
                    onFavoriteTap: () {},
                  ),
                ),
                SizedBox(
                  width: 150,
                  height: 200,
                  child: UserCard(
                    username: 'no_count',
                    thumbItem: thumb,
                    isFavorite: false,
                    columnCount: 2,
                    onTap: () {},
                    onFavoriteTap: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byKey(const ValueKey('media_count_badge_with_count')), findsOneWidget);
      expect(find.text('248'), findsOneWidget);
      expect(find.byKey(const ValueKey('media_count_badge_no_count')), findsNothing);
    });

    testWidgets('UserGallerySwipePage displays media/post/X summary in AppBar and syncs local counts', (tester) async {
      final repo = _StubRepoForCounts(
        entries: {
          'alice': const UserGistEntry(
            gistId: 'g_alice',
            xMediaCount: 850,
          ),
        },
        userTweets: {
          'alice': const [
            TweetItem(
              id: '1',
              fullText: '',
              createdAt: '2026-12-08 09:00:00 JST',
              mediaUrls: [
                'https://example.com/1a.jpg',
                'https://example.com/1b.jpg',
                'https://example.com/1c.jpg',
              ],
              category: 'anime',
            ),
            TweetItem(
              id: '2',
              fullText: '',
              createdAt: '2026-12-07 09:00:00 JST',
              mediaUrls: ['https://example.com/2.jpg'],
              videoUrls: ['https://example.com/2.mp4'],
              category: 'real',
            ),
          ],
        },
      );
      final vm = GalleryViewModel(
        repository: repo,
        githubService: _StubGitHubForCounts(),
      );
      await vm.loadGallery('master_counts');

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
              userGistIds: ['g_alice'],
              initialIndex: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 3枚 + 動画1本 = 4件 / 2投稿 / X側850投稿
      expect(find.byKey(const ValueKey('account_media_summary')), findsOneWidget);
      expect(find.text('4件 (2 / 850投稿)'), findsOneWidget);
      // メモリ上の UserGistEntry にも反映されていること
      expect(vm.getUserGistEntry('alice')?.mediaCount, 4);
      expect(vm.getUserGistEntry('alice')?.postCount, 2);
    });
  });
}
