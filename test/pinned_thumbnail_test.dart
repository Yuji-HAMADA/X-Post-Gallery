import 'dart:convert';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/models/tweet_item.dart';
import 'package:x_post_gallery/models/user_gist_entry.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/utils/date_helper.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';

class _StubRepo extends GalleryRepository {
  final GalleryData initialMaster;
  _StubRepo(this.initialMaster);

  @override
  Future<String?> getSavedGistId() async => 'master_1';

  @override
  Future<void> clearCache() async {}

  @override
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async => initialMaster;
}

class _StubGitHubService extends GitHubService {
  _StubGitHubService() : super(token: 'fake_token');

  final Map<String, Map<String, String>> storage = {};

  @override
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async => {
        'exists': true,
        'updatedAt': '2026-12-01T00:00:00Z',
      };

  @override
  Future<String?> fetchGistContent(String gistId, String filename) async =>
      storage[gistId]?[filename];

  @override
  Future<bool> updateGistFile({
    required String gistId,
    required String filename,
    required String content,
  }) async {
    storage.putIfAbsent(gistId, () => {})[filename] = content;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'saved_gist_id': 'master_1'});
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=master_1');
  });

  test('TweetItem serializes and deserializes isPinned and master created_at', () {
    final item = TweetItem.fromJson({
      'id_str': '1500000000000000001',
      'username': 'sample_user',
      'created_at': '2026-05-20 18:00:00 JST',
      'media_urls': ['https://pbs.twimg.com/media/pinned.jpg'],
      'is_pinned': true,
    });
    expect(item.isPinned, isTrue);
    expect(item.toJson()['is_pinned'], isTrue);
    final masterJson = item.toMasterJson();
    expect(masterJson['is_pinned'], isTrue);
    expect(masterJson['created_at'], '2026-05-20 18:00:00 JST');
  });

  test('compareTweetsByNewest keeps pinned-thumbnail account sorted by newest createdAt', () {
    final pinnedOlderIdNewerPost = TweetItem(
      id: '1500000000000000001',
      fullText: '',
      createdAt: '2026-05-25 12:00:00 JST',
      mediaUrls: const ['https://pbs.twimg.com/media/pinned.jpg'],
      username: 'user_a',
      isPinned: true,
    );
    final normalOlderPost = TweetItem(
      id: '1900000000000000002',
      fullText: '',
      createdAt: '2026-05-01 12:00:00 JST',
      mediaUrls: const ['https://pbs.twimg.com/media/normal.jpg'],
      username: 'user_b',
    );
    expect(
      compareTweetsByNewest(pinnedOlderIdNewerPost, normalOlderPost),
      lessThan(0),
    );
  });

  test('deleteItemsFromUserGist keeps pinned thumbnail on non-pinned delete and falls back on pinned delete', () async {
    final pinnedItem = TweetItem(
      id: '1500000000000000001',
      fullText: '@sample_user: pinned',
      createdAt: '2023-01-01 10:00:00 JST',
      mediaUrls: const ['https://pbs.twimg.com/media/pinned.jpg'],
      username: 'sample_user',
      isPinned: true,
    );
    final newestItem = TweetItem(
      id: '1950000000000000003',
      fullText: '@sample_user: newest',
      createdAt: '2026-05-20 18:00:00 JST',
      mediaUrls: const ['https://pbs.twimg.com/media/newest.jpg'],
      username: 'sample_user',
    );
    final secondNewestItem = TweetItem(
      id: '1900000000000000002',
      fullText: '@sample_user: second',
      createdAt: '2026-05-10 18:00:00 JST',
      mediaUrls: const ['https://pbs.twimg.com/media/second.jpg'],
      username: 'sample_user',
    );

    final master = GalleryData(
      userName: 'tester',
      items: [
        pinnedItem.copyWith(createdAt: newestItem.createdAt),
      ],
      userGists: const {'sample_user': 'child_1'},
      userGistEntries: const {'sample_user': UserGistEntry(gistId: 'child_1')},
    );

    final gh = _StubGitHubService();
    gh.storage['child_1'] = {
      'data.json': jsonEncode({
        'users': {
          'sample_user': {
            'tweets': [
              newestItem.toJson(),
              secondNewestItem.toJson(),
              pinnedItem.toJson(),
            ],
          },
        },
      }),
    };

    final vm = GalleryViewModel(
      repository: _StubRepo(master),
      githubService: gh,
    );
    await vm.loadGallery('master_1');

    // 1. 非ピン留めの最新投稿を削除 -> サムネイルはピン留め維持、createdAt は次点の最新日時へ更新
    await vm.deleteItemsFromUserGist(
      gistId: 'child_1',
      username: 'sample_user',
      currentItems: [newestItem, secondNewestItem, pinnedItem],
      targetIds: {newestItem.id},
    );
    expect(vm.items.first.id, pinnedItem.id);
    expect(vm.items.first.isPinned, isTrue);
    expect(vm.items.first.createdAt, secondNewestItem.createdAt);

    // 2. ピン留め投稿そのものを削除 -> 残りの最新投稿へフォールバック
    await vm.deleteItemsFromUserGist(
      gistId: 'child_1',
      username: 'sample_user',
      currentItems: [secondNewestItem, pinnedItem],
      targetIds: {pinnedItem.id},
    );
    expect(vm.items.first.id, secondNewestItem.id);
    expect(vm.items.first.isPinned, isFalse);
    expect(vm.items.first.createdAt, secondNewestItem.createdAt);
  });
}
