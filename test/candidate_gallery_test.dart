import 'dart:convert';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({'saved_gist_id': 'master_123'});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_123');
  });

  group('Candidate Gallery & UserGistEntry Tests', () {
    test('UserGistEntry parses is_candidate flag correctly', () {
      final entry1 = UserGistEntry.fromDynamic({
        'gist_id': 'gist123',
        'priority_updated_at': 1000,
        'is_candidate': true,
      });
      expect(entry1.gistId, 'gist123');
      expect(entry1.priorityUpdatedAt, 1000);
      expect(entry1.isCandidate, isTrue);

      final entry2 = UserGistEntry.fromDynamic({
        'gist_id': 'gist456',
        'priority_updated_at': 2000,
      });
      expect(entry2.isCandidate, isFalse);

      final entryLegacy = UserGistEntry.fromDynamic('gist789');
      expect(entryLegacy.gistId, 'gist789');
      expect(entryLegacy.isCandidate, isFalse);
    });

    test('UserGistEntry toJson includes is_candidate when true', () {
      const entryCandidate = UserGistEntry(
        gistId: 'gist123',
        priorityUpdatedAt: 1000,
        isCandidate: true,
      );
      final jsonCandidate = entryCandidate.toJson();
      expect(jsonCandidate['is_candidate'], isTrue);
      expect(jsonCandidate['gist_id'], 'gist123');

      const entryRegular = UserGistEntry(
        gistId: 'gist456',
        priorityUpdatedAt: 2000,
        isCandidate: false,
      );
      final jsonRegular = entryRegular.toJson();
      expect(jsonRegular.containsKey('is_candidate'), isFalse);
    });

    test('GalleryRepository buildMasterGistJson preserves isCandidate state', () {
      final repo = GalleryRepository();
      const entryCandidate = UserGistEntry(
        gistId: 'cand_gist',
        priorityUpdatedAt: 500,
        isCandidate: true,
      );
      const entryUser = UserGistEntry(
        gistId: 'user_gist',
        priorityUpdatedAt: 100,
        isCandidate: false,
      );

      final jsonStr = repo.buildMasterGistJson(
        [],
        userName: 'test_owner',
        userGists: {
          'candidate_user': 'cand_gist',
          'regular_user': 'user_gist',
        },
        userPriorities: {
          'candidate_user': 500,
          'regular_user': 100,
        },
        userGistEntries: {
          'candidate_user': entryCandidate,
          'regular_user': entryUser,
        },
      );

      expect(jsonStr.contains('"candidate_user"'), isTrue);
      expect(jsonStr.contains('"is_candidate":true'), isTrue);
    });

    test('Candidate user moves to favorite via toggleFavorite without immediate Gist PATCH, and flushes to master gist on saveFavoritesToGist', () async {
      final repo = _MockRepoForCandidateTest();
      final github = _MockGitHubServiceForCandidateTest();
      final vm = GalleryViewModel(repository: repo, githubService: github);

      await vm.loadGallery('master_123');

      // 初期状態: cand_user は candidate
      expect(vm.isCandidate('cand_user'), isTrue);
      expect(vm.isFavorite('cand_user'), isFalse);
      github.updatedFiles.clear();

      // cand_user をお気に入りに追加（ローカル反映のみで Gist 通信は行わない）
      await vm.toggleFavorite('cand_user');

      // お気に入りになり、candidate 属性が解除されていること
      expect(vm.isFavorite('cand_user'), isTrue);
      expect(vm.isCandidate('cand_user'), isFalse);
      // タップ時点では Master Gist へ通信しない（1秒待ち防止）
      expect(github.updatedFiles, isEmpty);

      // Upload (saveFavoritesToGist) 時に favorites.json と Master Gist が反映されること
      final uploadedId = await vm.saveFavoritesToGist();
      expect(uploadedId, 'fav_gist_123');
      expect(github.updatedFiles['favorites.json'], isNotNull);
      expect(github.updatedFiles['data.json'], isNotNull);
      expect(github.updatedFiles['data.json']!.contains('"cand_user"'), isTrue);
      expect(github.updatedFiles['data.json']!.contains('"is_candidate":true'), isFalse);

      // 2回目の Upload では Master Gist を重複更新しないこと
      github.updatedFiles.clear();
      await vm.saveFavoritesToGist();
      expect(github.updatedFiles.containsKey('favorites.json'), isTrue);
      expect(github.updatedFiles.containsKey('data.json'), isFalse);

      // お気に入りを解除しても、二度と candidate には戻らない
      github.updatedFiles.clear();
      await vm.toggleFavorite('cand_user');
      expect(vm.isFavorite('cand_user'), isFalse);
      expect(vm.isCandidate('cand_user'), isFalse);
      expect(github.updatedFiles, isEmpty);
    });

    test('Candidate user with case difference clears candidate flag permanently on favorite and unfavorite', () async {
      final repo = _MockRepoForCandidateTest();
      final github = _MockGitHubServiceForCandidateTest();
      final vm = GalleryViewModel(repository: repo, githubService: github);

      await vm.loadGallery('master_123');

      expect(vm.isCandidate('Cand_User'), isTrue);

      // 大文字混じりでトグル
      await vm.toggleFavorite('Cand_User');
      expect(vm.isFavorite('Cand_User'), isTrue);
      expect(vm.isCandidate('cand_user'), isFalse);
      expect(vm.isCandidate('Cand_User'), isFalse);

      // お気に入り解除
      await vm.toggleFavorite('Cand_User');
      expect(vm.isFavorite('Cand_User'), isFalse);
      expect(vm.isCandidate('cand_user'), isFalse);
      expect(vm.isCandidate('Cand_User'), isFalse);
    });

    test('cleanupCandidateFlagsForFavorites clears isCandidate for existing favorite users on load and updates Gist', () async {
      final repo = _MockRepoForCandidateTest(initialFavorites: {'cand_user'});
      final github = _MockGitHubServiceForCandidateTest();
      final vm = GalleryViewModel(repository: repo, githubService: github);

      // ロード実行
      await vm.loadGallery('master_123');

      // 既存でお気に入りになっている cand_user はロード時に自動的に candidate 属性が解除される
      expect(vm.isFavorite('cand_user'), isTrue);
      expect(vm.isCandidate('cand_user'), isFalse);

      // Gist 更新が呼び出されたことを確認
      expect(github.lastUpdatedContent, isNotNull);
      expect(github.lastUpdatedContent!.contains('"is_candidate":true'), isFalse);
    });

    test('_saveMasterGist re-fetches remote Master Gist and preserves concurrent crawler last_media_updated_at, cats, thumbnails, and new users', () async {
      final repo = _MockRepoForCandidateTest();
      final github = _MockGitHubServiceForCandidateTest();
      final vm = GalleryViewModel(repository: repo, githubService: github);

      // 1. アプリ起動時に古い Master Gist (12/06) を読み込み
      await vm.loadGallery('master_123');
      expect(vm.isCandidate('cand_user'), isTrue);

      // 2. アプリ起動後、バックグラウンドでクローラーと分類器がリモート Master Gist を更新:
      //    - reg_user の last_media_updated_at が 12/08 へ進み、新サムネイル & cats & x_media_count が付与
      //    - 新規ユーザー new_crawled_user が追加
      repo.remoteOverride = GalleryData(
        userName: 'test_owner',
        items: const [
          TweetItem(
            id: '2130053950674174428',
            username: 'reg_user',
            fullText: '',
            createdAt: '2026-12-08 06:36:50 JST',
            mediaUrls: ['https://example.com/fresh_1208.jpg'],
          ),
          TweetItem(
            id: '999',
            username: 'new_crawled_user',
            fullText: '',
            createdAt: '2026-12-08 07:00:00 JST',
            mediaUrls: ['https://example.com/new.jpg'],
          ),
        ],
        userGists: {
          'cand_user': 'gist_cand',
          'reg_user': 'gist_reg',
          'new_crawled_user': 'gist_new',
        },
        userPriorities: const {
          'cand_user': 0,
          'reg_user': 0,
          'new_crawled_user': 0,
        },
        userGistEntries: const {
          'cand_user': UserGistEntry(
            gistId: 'gist_cand',
            priorityUpdatedAt: 0,
            isCandidate: true,
            lastMediaUpdatedAt: 1796544555932,
          ),
          'reg_user': UserGistEntry(
            gistId: 'gist_reg',
            priorityUpdatedAt: 0,
            isCandidate: false,
            lastMediaUpdatedAt: 1796684013000, // 12/08 07:53 JST
            categories: ['real'],
            categoryThumbs: {'real': 'https://example.com/fresh_1208.jpg'},
            mediaCount: 828,
            postCount: 500,
            xMediaCount: 1200,
          ),
          'new_crawled_user': UserGistEntry(
            gistId: 'gist_new',
            priorityUpdatedAt: 0,
            isCandidate: true,
          ),
        },
      );

      // 3. アプリ側で cand_user をお気に入り → Upload 実行
      await vm.toggleFavorite('cand_user');
      github.updatedFiles.clear();
      await vm.saveFavoritesToGist();

      final savedJson = json.decode(github.updatedFiles['data.json']!) as Map<String, dynamic>;
      final savedUg = savedJson['user_gists'] as Map<String, dynamic>;

      // cand_user の is_candidate 解除は反映されていること
      expect(savedUg['cand_user']['is_candidate'], isNull);
      // クローラーが更新した reg_user の last_media_updated_at・cats・件数・新サムネイルが巻き戻らないこと
      expect(savedUg['reg_user']['last_media_updated_at'], 1796684013000);
      expect(savedUg['reg_user']['cats'], ['real']);
      expect(savedUg['reg_user']['media_count'], 828);
      expect(savedUg['reg_user']['x_media_count'], 1200);
      // 並列追加された new_crawled_user が消えないこと
      expect(savedUg.containsKey('new_crawled_user'), isTrue);
      final savedTweetIds = (savedJson['tweets'] as List)
          .map((t) => (t as Map<String, dynamic>)['id_str'])
          .toSet();
      expect(savedTweetIds, containsAll(['2130053950674174428', '999']));
    });
  });
}

class _MockRepoForCandidateTest extends GalleryRepository {
  final Set<String> _favs;
  GalleryData? remoteOverride;
  _MockRepoForCandidateTest({Set<String>? initialFavorites})
      : _favs = initialFavorites ?? {};

  @override
  Future<String?> getSavedGistId() async => 'master_123';

  @override
  Future<void> clearCache() async {}

  @override
  Future<GalleryData> fetchGalleryData(String gistId, {String? remoteUpdatedAt}) async {
    if (remoteOverride != null) return remoteOverride!;
    return GalleryData(
      userName: 'test_owner',
      items: [],
      userGists: {
        'cand_user': 'gist_cand',
        'reg_user': 'gist_reg',
      },
      userPriorities: {
        'cand_user': 0,
        'reg_user': 0,
      },
      userGistEntries: {
        'cand_user': const UserGistEntry(
          gistId: 'gist_cand',
          priorityUpdatedAt: 0,
          isCandidate: true,
        ),
        'reg_user': const UserGistEntry(
          gistId: 'gist_reg',
          priorityUpdatedAt: 0,
          isCandidate: false,
        ),
      },
    );
  }

  @override
  Future<Set<String>> loadFavoriteUsers() async => Set.from(_favs);

  @override
  Future<void> saveFavoriteUsers(Set<String> users) async {
    _favs.clear();
    _favs.addAll(users);
  }

  @override
  Future<String?> loadFavoritesGistId() async => 'fav_gist_123';

  @override
  Future<void> saveFavoritesGistId(String gistId) async {}

  @override
  Future<Map<String, int>> loadUserPriorities() async => {};
  @override
  Future<void> saveUserPriorities(Map<String, int> priorities) async {}
}

class _MockGitHubServiceForCandidateTest extends GitHubService {
  String? lastUpdatedContent;
  final Map<String, String> updatedFiles = {};

  @override
  Future<String?> fetchGistContent(String gistId, String filename) async {
    if (filename == 'favorites.json') {
      return '{"favorite_users":[]}';
    }
    return null;
  }

  @override
  Future<bool> updateGistFile({
    required String gistId,
    required String filename,
    required String content,
  }) async {
    lastUpdatedContent = content;
    updatedFiles[filename] = content;
    return true;
  }

  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async {
    return {'exists': true, 'updatedAt': '2026-11-18T00:00:00Z'};
  }
}
