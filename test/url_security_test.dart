import 'dart:convert';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/utils/url_security.dart';

void main() {
  setUpAll(() {
    dotenv.loadFromString(envString: 'MASTER_GIST_ID=dummy_master');
  });
  group('UrlSecurity', () {
    test('isSafeHttpUrl allows only http/https with non-empty host', () {
      expect(UrlSecurity.isSafeHttpUrl(Uri.tryParse('https://x.com/user')), isTrue);
      expect(UrlSecurity.isSafeHttpUrl(Uri.tryParse('http://example.com/a')), isTrue);
      expect(UrlSecurity.isSafeHttpUrl(Uri.tryParse('javascript:alert(1)')), isFalse);
      expect(UrlSecurity.isSafeHttpUrl(Uri.tryParse('file:///etc/passwd')), isFalse);
      expect(UrlSecurity.isSafeHttpUrl(Uri.tryParse('intent://scan/#Intent')), isFalse);
      expect(UrlSecurity.isSafeHttpUrl(Uri.tryParse('tel:09012345678')), isFalse);
      expect(UrlSecurity.isSafeHttpUrl(Uri.tryParse('https://')), isFalse);
      expect(UrlSecurity.isSafeHttpUrl(null), isFalse);
    });

    test('isTrustedGistRawUrl allows only https on gist.githubusercontent.com', () {
      expect(
        UrlSecurity.isTrustedGistRawUrl(
          Uri.tryParse('https://gist.githubusercontent.com/user/abc/raw/data.json'),
        ),
        isTrue,
      );
      expect(
        UrlSecurity.isTrustedGistRawUrl(
          Uri.tryParse('http://gist.githubusercontent.com/user/abc/raw/data.json'),
        ),
        isFalse,
      );
      expect(
        UrlSecurity.isTrustedGistRawUrl(
          Uri.tryParse('https://evil.example/gist.githubusercontent.com/raw'),
        ),
        isFalse,
      );
    });

    test('isValidGistId blocks path traversal and query/fragment characters', () {
      expect(UrlSecurity.isValidGistId('a1b2c3d4e5f60718293a'), isTrue);
      expect(UrlSecurity.isValidGistId('dummy_master-1'), isTrue);
      expect(UrlSecurity.isValidGistId('../user/repos'), isFalse);
      expect(UrlSecurity.isValidGistId('abc?foo=bar'), isFalse);
      expect(UrlSecurity.isValidGistId('abc#frag'), isFalse);
      expect(UrlSecurity.isValidGistId('abc/def'), isFalse);
      expect(UrlSecurity.isValidGistId('   '), isFalse);
    });
  });

  group('GitHubService security defenses', () {
    test('rejects invalid Gist IDs without sending HTTP requests', () async {
      var requestCount = 0;
      final client = MockClient((request) async {
        requestCount++;
        return http.Response('{}', 200);
      });
      final service = GitHubService(token: 'secret_tok', client: client);

      final meta = await service.fetchGistMetadata('../user');
      expect(meta['exists'], isFalse);

      final updated = await service.updateGistFile(
        gistId: 'abc/../../repos',
        filename: 'data.json',
        content: '{}',
      );
      expect(updated, isFalse);

      final content = await service.fetchGistContent('bad?x=1', 'data.json');
      expect(content, isNull);
      expect(requestCount, 0);
    });

    test('fetchGistContent fetches trusted raw_url without Authorization header', () async {
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        if (request.url.host == 'api.github.com') {
          return http.Response(
            jsonEncode({
              'files': {
                'data.json': {
                  'truncated': true,
                  'raw_url':
                      'https://gist.githubusercontent.com/tester/abcdef123456/raw/data.json',
                },
              },
            }),
            200,
          );
        }
        return http.Response('{"ok":true}', 200);
      });

      final service = GitHubService(token: 'secret_tok', client: client);
      final body = await service.fetchGistContent('abcdef123456', 'data.json');
      expect(body, '{"ok":true}');
      expect(requests.length, 2);
      expect(requests[0].headers['Authorization'], 'Bearer secret_tok');
      expect(requests[1].url.host, 'gist.githubusercontent.com');
      expect(requests[1].headers.containsKey('Authorization'), isFalse);
    });

    test('fetchGistContent rejects untrusted raw_url host', () async {
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode({
            'files': {
              'data.json': {
                'truncated': true,
                'raw_url': 'https://attacker.example/steal',
              },
            },
          }),
          200,
        );
      });

      final service = GitHubService(token: 'secret_tok', client: client);
      final body = await service.fetchGistContent('abcdef123456', 'data.json');
      expect(body, isNull);
      // GitHub API の 1 回のみ呼ばれ、外部ホストへはリクエストされないこと
      expect(requests.length, 1);
    });
  });
}
