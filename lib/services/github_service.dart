import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../l10n/app_localizations.dart';
import '../models/data_source.dart';
import '../utils/env_helper.dart';
import '../utils/url_security.dart';

// クラスの外で定義し、const をつけるのがポイント
const String _externalToken = String.fromEnvironment('GITHUB_TOKEN');
const String _externalGithubUsername = String.fromEnvironment(
  'GITHUB_USERNAME',
);
const String _externalFetchQueueGistId = String.fromEnvironment(
  'FETCH_QUEUE_GIST_ID',
);
const String _externalIgFetchQueueGistId = String.fromEnvironment(
  'IG_FETCH_QUEUE_GIST_ID',
);
const String _externalTiktokFetchQueueGistId = String.fromEnvironment(
  'TIKTOK_FETCH_QUEUE_GIST_ID',
);

/// fetch_queue.json の2スロットリングバッファの読み込み結果
class _QueueSlots {
  final Map<String, dynamic> slot0Data;
  final List<Map<String, dynamic>> slot0Users;
  final String? siblingGistId;
  final Map<String, dynamic>? slot1Data;
  final List<Map<String, dynamic>>? slot1Users;

  _QueueSlots({
    required this.slot0Data,
    required this.slot0Users,
    this.siblingGistId,
    this.slot1Data,
    this.slot1Users,
  });

  /// 書き込み先の Gist ID・データ・ユーザーリストを返す
  ({String gistId, Map<String, dynamic> data, List<Map<String, dynamic>> users})
  writeTarget(String primaryGistId) {
    final writeToSlot1 =
        siblingGistId != null &&
        siblingGistId!.isNotEmpty;
    return (
      gistId: writeToSlot1 ? siblingGistId! : primaryGistId,
      data: writeToSlot1 ? (slot1Data ?? slot0Data) : slot0Data,
      users: writeToSlot1 ? (slot1Users ?? slot0Users) : slot0Users,
    );
  }
}

class GitHubService {
  final http.Client _client;

  // Webビルド時のトークンを優先し、無ければ dotenv から取得
  final String token;
  final String owner;

  /// キューGist ID（X用 / Instagram用 / TikTok用）
  final String fetchQueueGistId;
  final String igFetchQueueGistId;
  final String tiktokFetchQueueGistId;

  DataSource _source = DataSource.x;
  DataSource get source => _source;
  void setSource(DataSource newSource) {
    _source = newSource;
  }

  /// 選択中プラットフォームのキューGist ID
  String get activeFetchQueueGistId {
    switch (_source) {
      case DataSource.x:
        return fetchQueueGistId;
      case DataSource.instagram:
        return igFetchQueueGistId;
      case DataSource.tiktok:
        return tiktokFetchQueueGistId;
    }
  }

  String _lastErrorMessage = '';

  /// 直近のAPI呼び出しで発生したエラーメッセージ（UI表示用）
  String get lastErrorMessage => _lastErrorMessage;

  GitHubService({
    http.Client? client,
    String? token,
    String? owner,
    String? fetchQueueGistId,
    String? igFetchQueueGistId,
    String? tiktokFetchQueueGistId,
  })  : _client = client ?? http.Client(),
        token = token ?? resolveEnv(_externalToken, 'GITHUB_TOKEN'),
        owner = owner ?? resolveEnv(_externalGithubUsername, 'GITHUB_USERNAME'),
        fetchQueueGistId = fetchQueueGistId ??
            resolveEnv(_externalFetchQueueGistId, 'FETCH_QUEUE_GIST_ID'),
        igFetchQueueGistId = igFetchQueueGistId ??
            resolveEnv(_externalIgFetchQueueGistId, 'IG_FETCH_QUEUE_GIST_ID'),
        tiktokFetchQueueGistId = tiktokFetchQueueGistId ??
            resolveEnv(
              _externalTiktokFetchQueueGistId,
              'TIKTOK_FETCH_QUEUE_GIST_ID',
            );

  // ヘッダーをゲッターで定義して、毎回新しいマップを返すようにする
  Map<String, String> get _headers => {
    'Authorization': 'Bearer $token',
    'Accept': 'application/vnd.github.v3+json',
  };

  /// Gist のメタデータ（存在確認 + updated_at）を取得する
  Future<Map<String, dynamic>> fetchGistMetadata(String gistId) async {
    final trimmedId = gistId.trim();
    if (!UrlSecurity.isValidGistId(trimmedId)) {
      return {'exists': false, 'updatedAt': null};
    }
    final url = Uri.parse('https://api.github.com/gists/$trimmedId');
    final response = await _client.get(url, headers: _headers);
    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      return {'exists': true, 'updatedAt': data['updated_at'] as String?};
    }
    return {'exists': false, 'updatedAt': null};
  }

  /// Gist IDが実際に存在するか検証する
  Future<bool> validateGistExists(String gistId) async {
    final meta = await fetchGistMetadata(gistId);
    return meta['exists'] as bool;
  }

  /// Gist ファイルの内容を更新する
  Future<bool> updateGistFile({
    required String gistId,
    required String filename,
    required String content,
  }) async {
    final trimmedId = gistId.trim();
    if (!UrlSecurity.isValidGistId(trimmedId)) {
      _lastErrorMessage = AppLocalizations.current.invalidGistIdError;
      return false;
    }
    if (kDebugMode) {
      debugPrint('GitHubService: updateGistFile filename=$filename');
    }
    final url = Uri.parse('https://api.github.com/gists/$trimmedId');
    try {
      final response = await _client.patch(
        url,
        headers: _headers,
        body: jsonEncode({
          'files': {
            filename: {'content': content},
          },
        }),
      );
      if (kDebugMode) {
        debugPrint('GitHubService: updateGistFile response status=${response.statusCode}');
      }
      if (response.statusCode == 200) {
        _lastErrorMessage = '';
        return true;
      }
      _lastErrorMessage = _parseApiError(response);
      if (kDebugMode) {
        debugPrint(
          'GitHubService: updateGistFile failed: status=${response.statusCode}, '
          'error=$_lastErrorMessage',
        );
      }
      return false;
    } catch (e) {
      _lastErrorMessage = AppLocalizations.current.networkError(e.toString());
      if (kDebugMode) {
        debugPrint('GitHubService: updateGistFile exception: $e');
      }
      return false;
    }
  }

  /// お気に入り用の新規 Gist を作成してIDを返す（secret）
  Future<String?> createGist({
    required String filename,
    required String content,
    required String description,
  }) async {
    final url = Uri.parse('https://api.github.com/gists');
    try {
      final response = await _client.post(
        url,
        headers: _headers,
        body: jsonEncode({
          'description': description,
          'public': false,
          'files': {
            filename: {'content': content},
          },
        }),
      );
      if (response.statusCode == 201) {
        _lastErrorMessage = '';
        return (jsonDecode(response.body) as Map<String, dynamic>)['id']
            as String?;
      }
      _lastErrorMessage = _parseApiError(response);
      if (kDebugMode) {
        debugPrint(
          'GitHubService: createGist failed: status=${response.statusCode}, '
          'error=$_lastErrorMessage',
        );
      }
      return null;
    } catch (e) {
      _lastErrorMessage = AppLocalizations.current.networkError(e.toString());
      if (kDebugMode) {
        debugPrint('GitHubService: createGist exception: $e');
      }
      return null;
    }
  }

  /// Gist から指定ファイルのテキスト内容を取得する
  Future<String?> fetchGistContent(String gistId, String filename) async {
    final trimmedId = gistId.trim();
    if (!UrlSecurity.isValidGistId(trimmedId)) return null;
    final url = Uri.parse('https://api.github.com/gists/$trimmedId');
    final response = await _client.get(url, headers: _headers);
    if (response.statusCode != 200) return null;
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    final files = body['files'] as Map<String, dynamic>?;
    final fileObj = files?[filename] as Map<String, dynamic>?;
    
    if (fileObj == null) return null;

    final isTruncated = fileObj['truncated'] as bool? ?? false;
    final rawUrl = fileObj['raw_url'] as String?;

    if (isTruncated && rawUrl != null) {
      // truncated されている場合は信頼済み raw_url のみから認証ヘッダなしで取得する
      final rawUri = Uri.tryParse(rawUrl);
      if (!UrlSecurity.isTrustedGistRawUrl(rawUri)) return null;
      final rawResponse = await _client.get(rawUri!);
      if (rawResponse.statusCode == 200) {
        return utf8.decode(rawResponse.bodyBytes);
      }
      return null;
    }

    return fileObj['content'] as String?;
  }

  /// APIレスポンスのエラー解析（システム設定言語に合わせて切り替え）
  String _parseApiError(
    http.Response response, {
    String? defaultMsg,
    AppLocalizations? localizations,
  }) {
    final l10n = localizations ?? AppLocalizations.current;
    String? apiMessage;
    try {
      final json = jsonDecode(response.body);
      if (json is Map<String, dynamic> && json['message'] is String) {
        apiMessage = json['message'] as String;
      }
    } catch (_) {}

    final remaining = response.headers['x-ratelimit-remaining'];
    final resetHeader = response.headers['x-ratelimit-reset'];
    final retryAfterHeader = response.headers['retry-after'];
    final resource = response.headers['x-ratelimit-resource'];

    final isRateLimit = response.statusCode == 429 ||
        remaining == '0' ||
        (apiMessage != null && apiMessage.toLowerCase().contains('rate limit'));

    if (isRateLimit) {
      String timeInfo = '';
      if (resetHeader != null) {
        final resetEpoch = int.tryParse(resetHeader);
        if (resetEpoch != null) {
          final resetTime = DateTime.fromMillisecondsSinceEpoch(
            resetEpoch * 1000,
            isUtc: false,
          ).toLocal();
          final now = DateTime.now();
          final diff = resetTime.difference(now);
          final minutes = diff.inMinutes;
          final timeStr =
              '${resetTime.hour.toString().padLeft(2, '0')}:${resetTime.minute.toString().padLeft(2, '0')}';
          timeInfo = l10n.rateLimitResetTime(timeStr, minutes > 0 ? minutes : null);
        }
      } else if (retryAfterHeader != null) {
        final retrySeconds = int.tryParse(retryAfterHeader);
        if (retrySeconds != null) {
          final mins = (retrySeconds / 60).ceil();
          timeInfo = l10n.rateLimitRetryAfter(mins);
        }
      }

      final resourceName = resource != null && resource.isNotEmpty ? ' ($resource)' : '';
      return '${l10n.rateLimitExceeded}$resourceName$timeInfo';
    }

    if (response.statusCode == 401) {
      return l10n.githubAuthFailed;
    }

    if (response.statusCode == 403) {
      return l10n.githubAccessDenied(apiMessage);
    }

    if (response.statusCode == 404) {
      return l10n.gistNotFound;
    }

    final fallback = defaultMsg ?? l10n.saveFailed;
    if (apiMessage != null && apiMessage.isNotEmpty) {
      return '$fallback: $apiMessage';
    }

    return fallback;
  }

  /// 2スロットリングバッファの読み込み
  Future<_QueueSlots?> _loadQueueSlots() async {
    final queueGistId = activeFetchQueueGistId;
    if (queueGistId.isEmpty) {
      debugPrint('FETCH_QUEUE_GIST_ID is not set for ${_source.displayName}');
      return null;
    }

    final slot0Content = await fetchGistContent(
      queueGistId,
      'fetch_queue.json',
    );
    if (slot0Content == null) return null;
    final slot0Data = jsonDecode(slot0Content) as Map<String, dynamic>;
    final slot0Users = (slot0Data['users'] as List)
        .cast<Map<String, dynamic>>();

    final siblingGistId = slot0Data['sibling_gist_id'] as String?;
    Map<String, dynamic>? slot1Data;
    List<Map<String, dynamic>>? slot1Users;
    if (siblingGistId != null && siblingGistId.isNotEmpty) {
      final slot1Content = await fetchGistContent(
        siblingGistId,
        'fetch_queue.json',
      );
      if (slot1Content != null) {
        slot1Data = jsonDecode(slot1Content) as Map<String, dynamic>;
        slot1Users = (slot1Data['users'] as List).cast<Map<String, dynamic>>();
      }
    }

    return _QueueSlots(
      slot0Data: slot0Data,
      slot0Users: slot0Users,
      siblingGistId: siblingGistId,
      slot1Data: slot1Data,
      slot1Users: slot1Users,
    );
  }

  /// 対象スロット内の未処理エントリで重複チェック（action も区別）
  bool _isDuplicateInTarget(
    List<Map<String, dynamic>> users,
    String username, {
    String? action,
  }) {
    final lower = username.toLowerCase();
    final targetAction = action ?? '';
    return users.any(
      (u) =>
          u['user'] != null &&
          (u['user'] as String).toLowerCase() == lower &&
          ((u['action'] as String?) ?? '') == targetAction &&
          u['done'] != true,
    );
  }

  /// fetch_queue.json にユーザーを追加する（2スロットリングバッファ対応）
  Future<bool> addUserToFetchQueue(
    String username, {
    int? count,
    bool stopOnExisting = true,
    bool fromScratch = false,
    bool fetchAll = false,
  }) async {
    debugPrint('GitHubService: addUserToFetchQueue username=$username');
    final slots = await _loadQueueSlots();
    if (slots == null) {
      debugPrint('GitHubService: addUserToFetchQueue FAILED to load slots');
      return false;
    }

    final target = slots.writeTarget(activeFetchQueueGistId);

    if (_isDuplicateInTarget(target.users, username)) {
      debugPrint('GitHubService: addUserToFetchQueue DUPLICATE found for $username in target slot');
      return true;
    }

    final newEntry = <String, dynamic>{
      'user': username,
      'stop_on_existing': (fromScratch || fetchAll) ? false : stopOnExisting,
      'from_scratch': fetchAll ? false : fromScratch,
    };
    if (fetchAll) {
      newEntry['fetch_all'] = true;
      newEntry['count'] = 0;
    } else if (count != null) {
      newEntry['count'] = count;
    }
    target.users.add(newEntry);
    target.data['users'] = target.users;

    debugPrint('GitHubService: addUserToFetchQueue writing to gistId=${target.gistId}');
    return updateGistFile(
      gistId: target.gistId,
      filename: 'fetch_queue.json',
      content: jsonEncode(target.data),
    );
  }

  /// 期限切れ署名付きメディア URL 更新ジョブを fetch_queue.json へ一括追加する
  Future<bool> addUsersToRefreshQueue(List<String> usernames) async {
    final cleaned = <String>[];
    final seen = <String>{};
    for (final raw in usernames) {
      final u = raw.trim();
      if (u.isEmpty) continue;
      final lower = u.toLowerCase();
      if (seen.add(lower)) {
        cleaned.add(u);
      }
    }
    if (cleaned.isEmpty) return false;

    debugPrint(
      'GitHubService: addUsersToRefreshQueue count=${cleaned.length} source=${_source.displayName}',
    );
    final slots = await _loadQueueSlots();
    if (slots == null) {
      debugPrint('GitHubService: addUsersToRefreshQueue FAILED to load slots');
      return false;
    }

    final target = slots.writeTarget(activeFetchQueueGistId);
    var addedCount = 0;
    for (final username in cleaned) {
      if (_isDuplicateInTarget(target.users, username, action: 'refresh_urls')) {
        continue;
      }
      target.users.add(<String, dynamic>{
        'user': username,
        'action': 'refresh_urls',
      });
      addedCount++;
    }

    if (addedCount == 0) {
      debugPrint('GitHubService: addUsersToRefreshQueue all users already queued');
      return true;
    }

    target.data['users'] = target.users;
    debugPrint(
      'GitHubService: addUsersToRefreshQueue writing $addedCount entries to gistId=${target.gistId}',
    );
    return updateGistFile(
      gistId: target.gistId,
      filename: 'fetch_queue.json',
      content: jsonEncode(target.data),
    );
  }

  /// fetch_queue.json からユーザーを削除する（2スロットリングバッファ対応）
  Future<bool> removeUserFromFetchQueue(String username) async {
    debugPrint('GitHubService: removeUserFromFetchQueue username=$username');
    final slots = await _loadQueueSlots();
    if (slots == null) {
      debugPrint('GitHubService: removeUserFromFetchQueue FAILED to load slots');
      return false;
    }

    final targetLower = username.toLowerCase();

    // slot 0 から削除
    final initialCount0 = slots.slot0Users.length;
    slots.slot0Users.removeWhere((u) {
      final uName = (u['user'] as String?)?.toLowerCase();
      return uName == targetLower;
    });
    if (slots.slot0Users.length != initialCount0) {
      slots.slot0Data['users'] = slots.slot0Users;
      await updateGistFile(
        gistId: activeFetchQueueGistId,
        filename: 'fetch_queue.json',
        content: jsonEncode(slots.slot0Data),
      );
    }

    // slot 1 から削除
    if (slots.slot1Users != null &&
        slots.siblingGistId != null &&
        slots.siblingGistId!.isNotEmpty) {
      final initialCount1 = slots.slot1Users!.length;
      slots.slot1Users!.removeWhere((u) {
        final uName = (u['user'] as String?)?.toLowerCase();
        return uName == targetLower;
      });
      if (slots.slot1Users!.length != initialCount1) {
        slots.slot1Data!['users'] = slots.slot1Users;
        await updateGistFile(
          gistId: slots.siblingGistId!,
          filename: 'fetch_queue.json',
          content: jsonEncode(slots.slot1Data!),
        );
      }
    }

    return true;
  }
}
