import 'dart:convert';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

class MockGitHubServiceForPin extends GitHubService {
  final Map<String, Map<String, String>> gistStorage = {};

  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-12-01T00:00:00Z',
      };

  @override
  Future<String?> fetchGistContent(String gistId, String filename) async {
    return gistStorage[gistId]?[filename];
  }

  @override
  Future<bool> updateGistFile({
    required String gistId,
    required String filename,
    required String content,
  }) async {
    gistStorage.putIfAbsent(gistId, () => {})[filename] = content;
    return true;
  }

  @override
  Future<String?> createGist({
    required String filename,
    required String content,
    String description = 'PostGallery Data',
  }) async {
    const newId = 'created_fav_gist';
    gistStorage.putIfAbsent(newId, () => {})[filename] = content;
    return newId;
  }
}

class MockGalleryRepositoryForPin extends GalleryRepository {
  Map<String, int> masterPriorities = {};

  @override
  Future<String?> getSavedGistId() async => 'master_gist_test';

  @override
  Future<void> clearCache() async {}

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
          username: 'UserA',
        ),
        TweetItem(
          id: '2',
          fullText: 'p2',
          createdAt: '2026-05-01 09:00:00 JST',
          mediaUrls: const ['https://example.com/2.jpg'],
          username: 'UserB',
        ),
      ],
      userGists: const {'UserA': 'g1', 'UserB': 'g2'},
      userPriorities: Map<String, int>.from(masterPriorities),
      userGistEntries: {
        'UserA': UserGistEntry(
          gistId: 'g1',
          priorityUpdatedAt: masterPriorities['UserA'] ?? 0,
        ),
        'UserB': UserGistEntry(
          gistId: 'g2',
          priorityUpdatedAt: masterPriorities['UserB'] ?? 0,
        ),
      },
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_123');
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('GalleryViewModel Pin Toggle Tests', () {
    test('isPinned returns true only when priority > 0', () {
      final vm = GalleryViewModel(
        repository: MockGalleryRepositoryForPin(),
        githubService: MockGitHubServiceForPin(),
      );

      expect(vm.isPinned('user1'), isFalse);
    });

    test('togglePin toggles locally in SharedPreferences without writing Master Gist', () async {
      final repo = MockGalleryRepositoryForPin();
      final gh = MockGitHubServiceForPin();
      final vm = GalleryViewModel(
        repository: repo,
        githubService: gh,
      );

      // 初期状態
      expect(vm.isPinned('userA'), isFalse);
      expect(vm.userPriorities['userA'], isNull);

      // 1回目のタップ: ピン留め（最上位へ）
      final res1 = await vm.togglePin('userA');
      expect(res1, isTrue);
      expect(vm.isPinned('userA'), isTrue);
      expect(vm.userPriorities['userA'], greaterThan(0));
      // マスターGistへの書き込みは発生しないこと
      expect(gh.gistStorage, isEmpty);

      // SharedPreferences に保存されていることを確認
      final savedPriorities = await repo.loadUserPriorities();
      expect(savedPriorities['userA'], equals(vm.userPriorities['userA']));

      // 2回目のタップ: ピン留め解除（デフォルト位置へ）
      final res2 = await vm.togglePin('userA');
      expect(res2, isTrue);
      expect(vm.isPinned('userA'), isFalse);
      expect(vm.userPriorities['userA'], equals(0));
      expect(gh.gistStorage, isEmpty);

      // SharedPreferences の値も 0 に更新されていることを確認
      final unpinnedPriorities = await repo.loadUserPriorities();
      expect(unpinnedPriorities['userA'], equals(0));
    });

    test('isPinned and togglePin handle case-insensitivity correctly', () async {
      final repo = MockGalleryRepositoryForPin();
      final vm = GalleryViewModel(
        repository: repo,
        githubService: MockGitHubServiceForPin(),
      );

      await vm.registerUser('AliceInWonderland');
      expect(vm.isPinned('AliceInWonderland'), isFalse);
      expect(vm.isPinned('aliceinwonderland'), isFalse);

      // 小文字でピン留め
      await vm.togglePin('aliceinwonderland');
      expect(vm.isPinned('AliceInWonderland'), isTrue);
      expect(vm.isPinned('aliceinwonderland'), isTrue);
      expect(vm.isPinned('ALICEINWONDERLAND'), isTrue);
    });

    test('registerUser initializes priority to 0 (unpinned by default)', () async {
      final vm = GalleryViewModel(
        repository: MockGalleryRepositoryForPin(),
        githubService: MockGitHubServiceForPin(),
      );

      await vm.registerUser('new_user', gistId: 'child_gist');
      expect(vm.userGists['new_user'], equals('child_gist'));
      expect(vm.isPinned('new_user'), isFalse);
      expect(vm.userPriorities['new_user'], equals(0));
    });

    test('loadGallery migrates Master Gist pins once when local is unset, then prefers local', () async {
      final repo = MockGalleryRepositoryForPin()
        ..masterPriorities = {'UserA': 123456, 'UserB': 0};
      final gh = MockGitHubServiceForPin();
      final vm = GalleryViewModel(repository: repo, githubService: gh);

      // 初回: ローカル未保存なのでマスターGistの UserA が自動移行される
      await vm.loadGallery('master_gist_test');
      expect(vm.isPinned('UserA'), isTrue);
      expect(vm.isPinned('UserB'), isFalse);
      expect(await repo.hasSavedUserPriorities(), isTrue);

      // ローカルで UserA を解除、UserB をピン留め
      await vm.togglePin('UserA');
      await vm.togglePin('UserB');
      expect(vm.isPinned('UserA'), isFalse);
      expect(vm.isPinned('UserB'), isTrue);

      // 再読込してもマスターGistの古い値 (UserA=123456) で上書きされないこと
      await vm.loadGallery('master_gist_test');
      expect(vm.isPinned('UserA'), isFalse);
      expect(vm.isPinned('UserB'), isTrue);
    });

    test('saveFavoritesToGist and loadFavoritesFromGist sync pinned_users without touching auto-unfavorited pins', () async {
      SharedPreferences.setMockInitialValues({
        'favorites_gist_id': 'fav_gist_1',
        'favorite_users': ['UserA', 'UserB'],
      });
      final repo = MockGalleryRepositoryForPin();
      final gh = MockGitHubServiceForPin();
      gh.gistStorage['fav_gist_1'] = {
        'favorites.json': jsonEncode({
          'favorite_users': ['UserA'],
          'auto_unfavorited_users': ['UserB'],
        }),
      };

      final vm = GalleryViewModel(repository: repo, githubService: gh);
      await vm.loadGallery('master_gist_test');
      await vm.togglePin('UserB');

      // 保存: UserB は auto_unfavorited のため favorite_users からは除外されるが、pinned_users には保持される
      final savedId = await vm.saveFavoritesToGist();
      expect(savedId, 'fav_gist_1');
      final savedJson = jsonDecode(
        gh.gistStorage['fav_gist_1']!['favorites.json']!,
      ) as Map<String, dynamic>;
      expect(savedJson['favorite_users'], ['UserA']);
      expect(savedJson['pinned_users'], ['UserB']);

      // 別端末想定でローカルを初期化してから Load
      SharedPreferences.setMockInitialValues({});
      final vm2 = GalleryViewModel(repository: repo, githubService: gh);
      await vm2.loadGallery('master_gist_test');
      expect(vm2.isPinned('UserB'), isFalse);

      final loaded = await vm2.loadFavoritesFromGist('fav_gist_1');
      expect(loaded, isTrue);
      expect(vm2.favoriteUsers, {'UserA'});
      expect(vm2.isPinned('UserB'), isTrue);
      expect(vm2.isPinned('UserA'), isFalse);

      // 旧フォーマット（pinned_users キーなし）を読み込んでも既存ローカルピン留めを壊さないこと
      gh.gistStorage['fav_gist_legacy'] = {
        'favorites.json': jsonEncode({'favorite_users': ['UserA']}),
      };
      final legacyLoaded = await vm2.loadFavoritesFromGist('fav_gist_legacy');
      expect(legacyLoaded, isTrue);
      expect(vm2.isPinned('UserB'), isTrue);
    });
  });
}
