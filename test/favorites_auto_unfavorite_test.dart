import 'dart:convert';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/models/data_source.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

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
          fullText: 'p1',
          createdAt: '2026-05-01 10:00:00 JST',
          mediaUrls: const ['https://example.com/1.jpg'],
          username: 'Alice',
        ),
        TweetItem(
          id: '2',
          fullText: 'p2',
          createdAt: '2026-05-01 09:00:00 JST',
          mediaUrls: const ['https://example.com/2.jpg'],
          username: 'StaleUser',
        ),
      ],
      userGists: const {'Alice': 'g1', 'StaleUser': 'g2', 'RefavUser': 'g3'},
      userGistEntries: const {
        'Alice': UserGistEntry(gistId: 'g1'),
        'StaleUser': UserGistEntry(gistId: 'g2'),
        'RefavUser': UserGistEntry(gistId: 'g3'),
      },
    );
  }
}

class _StubGitHubService extends GitHubService {
  final Map<String, String> files = {};

  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-12-01T00:00:00Z',
      };

  @override
  Future<String?> fetchGistContent(String gistId, String filename) async =>
      files['$gistId/$filename'];

  @override
  Future<bool> updateGistFile({
    required String gistId,
    required String filename,
    required String content,
  }) async {
    files['$gistId/$filename'] = content;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_1');
  });

  test('Upload excludes remote auto_unfavorited_users by default and syncs local state', () async {
    SharedPreferences.setMockInitialValues({
      'saved_gist_id': 'master_1',
      'favorites_gist_id': 'fav_gist_1',
      // アプリ側は Load 未実施のため StaleUser が残っている状態
      'favorite_users': ['Alice', 'StaleUser'],
    });

    final gh = _StubGitHubService();
    gh.files['fav_gist_1/favorites.json'] = jsonEncode({
      'favorite_users': ['Alice'],
      'auto_unfavorited_users': ['staleuser'],
    });

    final vm = GalleryViewModel(repository: _StubRepo(), githubService: gh);
    await vm.loadGallery('master_1');
    expect(vm.favoriteUsers, containsAll(['Alice', 'StaleUser']));

    final gistId = await vm.saveFavoritesToGist();
    expect(gistId, 'fav_gist_1');
    expect(vm.lastAutoUnfavoritedExcludedCount, 1);
    // ローカル状態からも同期解除されていること
    expect(vm.favoriteUsers, {'Alice'});

    // Gist 側で StaleUser が復活せず、auto_unfavorited_users も維持されていること
    final saved = jsonDecode(gh.files['fav_gist_1/favorites.json']!)
        as Map<String, dynamic>;
    expect(saved['favorite_users'], ['Alice']);
    expect(saved['auto_unfavorited_users'], ['staleuser']);
  });

  test('Manually re-favorited user overrides auto_unfavorited_users and removes it from exclusion list', () async {
    SharedPreferences.setMockInitialValues({
      'saved_gist_id': 'master_1',
      'favorites_gist_id': 'fav_gist_1',
      'favorite_users': ['Alice', 'StaleUser'],
    });

    final gh = _StubGitHubService();
    gh.files['fav_gist_1/favorites.json'] = jsonEncode({
      'favorite_users': ['Alice'],
      'auto_unfavorited_users': ['StaleUser', 'RefavUser'],
    });

    final vm = GalleryViewModel(repository: _StubRepo(), githubService: gh);
    await vm.loadGallery('master_1');

    // RefavUser を端末上で手動お気に入り ON（明示的な再登録）
    await vm.toggleFavorite('RefavUser');

    final gistId = await vm.saveFavoritesToGist();
    expect(gistId, 'fav_gist_1');
    // StaleUser のみ除外され、RefavUser は復活する
    expect(vm.lastAutoUnfavoritedExcludedCount, 1);
    expect(vm.favoriteUsers, {'Alice', 'RefavUser'});

    final saved = jsonDecode(gh.files['fav_gist_1/favorites.json']!)
        as Map<String, dynamic>;
    expect(saved['favorite_users'], containsAll(['Alice', 'RefavUser']));
    expect(saved['favorite_users'], isNot(contains('StaleUser')));
    // RefavUser は auto_unfavorited_users から外れ、StaleUser は複数端末保護のため残る
    expect(saved['auto_unfavorited_users'], ['StaleUser']);
  });

  test('saveFavoritesToGist uses platform FAVORITE_GIST_ID from env instead of creating an orphan Gist', () async {
    dotenv.loadFromString(
      envString: 'MASTER_GIST_ID=x_master\n'
          'FAVORITE_GIST_ID=x_fav_env\n'
          'IG_MASTER_GIST_ID=ig_master\n'
          'IG_FAVORITE_GIST_ID=ig_fav_env\n'
          'TIKTOK_MASTER_GIST_ID=tt_master\n'
          'TIKTOK_FAVORITE_GIST_ID=tt_fav_env\n',
    );
    SharedPreferences.setMockInitialValues({
      // 過去に誤作成された別 Gist ID が端末に残っていても .env の公式 ID を優先する
      'ig_favorites_gist_id': 'orphan_ig_fav',
      'ig_favorite_users': ['IgUserA'],
      'tiktok_favorite_users': ['TtUserA'],
    });

    final gh = _StubGitHubService();
    final vm = GalleryViewModel(repository: _StubRepo(), githubService: gh);

    await vm.switchSource(DataSource.instagram);
    expect(await vm.loadFavoritesGistId(), 'ig_fav_env');
    final savedIgId = await vm.saveFavoritesToGist();
    expect(savedIgId, 'ig_fav_env');
    expect(gh.files.containsKey('ig_fav_env/favorites.json'), isTrue);
    expect(gh.files.containsKey('orphan_ig_fav/favorites.json'), isFalse);

    await vm.switchSource(DataSource.tiktok);
    expect(await vm.loadFavoritesGistId(), 'tt_fav_env');
    final savedTtId = await vm.saveFavoritesToGist();
    expect(savedTtId, 'tt_fav_env');
    expect(gh.files.containsKey('tt_fav_env/favorites.json'), isTrue);
  });
}
