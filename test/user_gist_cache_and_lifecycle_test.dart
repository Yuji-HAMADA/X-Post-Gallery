import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/main.dart';
import 'package:x_post_gallery/models/data_source.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';

class _RecordingHttpClient extends http.BaseClient {
  int requestCount = 0;
  Completer<void>? gate;
  final Map<String, String> responsesByGistId;

  _RecordingHttpClient(this.responsesByGistId);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requestCount++;
    if (gate != null) {
      await gate!.future;
    }
    final url = request.url.toString();
    for (final entry in responsesByGistId.entries) {
      if (url.contains(entry.key)) {
        final bytes = utf8.encode(entry.value);
        return http.StreamedResponse(
          Stream<List<int>>.fromIterable([bytes]),
          200,
          contentLength: bytes.length,
        );
      }
    }
    return http.StreamedResponse(const Stream.empty(), 404);
  }
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    dotenv.loadFromString(envString: 'GITHUB_USERNAME=sampleuser');
  });

  group('GalleryRepository 子 Gist インメモリキャッシュ＆同時フェッチ合流', () {
    const sharedGistId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    final sharedBody = jsonEncode({
      'users': {
        'alice': {
          'tweets': [
            {
              'id_str': '101',
              'full_text': '@alice: post1',
              'created_at': '2026-12-19 10:00:00 JST',
              'media_urls': ['https://example.com/a1.jpg'],
            },
          ],
        },
        'bob': {
          'tweets': [
            {
              'id_str': '202',
              'full_text': '@bob: post2',
              'created_at': '2026-12-19 09:00:00 JST',
              'media_urls': ['https://example.com/b1.jpg'],
            },
          ],
        },
      },
    });

    test('共有子 Gist への並列フェッチが1回の通信に合流され、再取得もキャッシュヒットする', () async {
      SharedPreferences.setMockInitialValues({});
      var now = DateTime.utc(2026, 12, 19, 12, 0, 0);
      final client = _RecordingHttpClient({sharedGistId: sharedBody});
      final gate = Completer<void>();
      client.gate = gate;

      final repo = GalleryRepository(httpClient: client, clock: () => now);

      // 同一 gistId を持つ 2 アカウントを並列フェッチ
      final f1 = repo.fetchUserGist(sharedGistId, 'alice');
      final f2 = repo.fetchUserGist(sharedGistId, 'bob');
      await Future<void>.delayed(Duration.zero);
      expect(client.requestCount, 1);

      gate.complete();
      client.gate = null;
      final results = await Future.wait([f1, f2]);
      expect(results[0].map((e) => e.id).toList(), ['101']);
      expect(results[1].map((e) => e.id).toList(), ['202']);
      expect(client.requestCount, 1);

      // TTL 内（3分後）の再取得はキャッシュヒットで通信 0 回
      now = now.add(const Duration(minutes: 3));
      final cachedAlice = await repo.fetchUserGist(sharedGistId, 'alice');
      expect(cachedAlice.map((e) => e.id).toList(), ['101']);
      expect(client.requestCount, 1);

      // invalidateUserGistCache(gistId) 後は再フェッチされる
      repo.invalidateUserGistCache(sharedGistId);
      await repo.fetchUserGist(sharedGistId, 'alice');
      expect(client.requestCount, 2);

      // TTL 超過（6分後）は自動期限切れで再フェッチされる
      now = now.add(const Duration(minutes: 6));
      await repo.fetchUserGist(sharedGistId, 'bob');
      expect(client.requestCount, 3);

      // clearCache() / setSource() でも破棄される
      await repo.clearCache();
      await repo.fetchUserGist(sharedGistId, 'alice');
      expect(client.requestCount, 4);

      repo.setSource(DataSource.instagram);
      await repo.fetchUserGist(sharedGistId, 'alice');
      expect(client.requestCount, 5);
    });
  });

  group('ReViewGallery バックグラウンド画像キャッシュクリアの重複抑止', () {
    testWidgets('hidden → paused → hidden の連続発火でも1回だけクリアし、resumed 後に再有効化される', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final logs = <String>[];
      final origDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };

      try {
        await tester.pumpWidget(const ReViewGallery());
        await tester.pump();

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        await tester.pump();
        expect(
          logs.where((l) => l.contains('[Lifecycle]')).length,
          1,
        );

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(
          logs.where((l) => l.contains('[Lifecycle]')).length,
          2,
        );
      } finally {
        debugPrint = origDebugPrint;
      }
    });
  });
}
