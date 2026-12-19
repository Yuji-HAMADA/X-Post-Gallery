import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../l10n/app_localizations.dart';
import '../models/data_source.dart';
import '../models/gallery_tab.dart';
import '../models/random_date_filter.dart';
import '../models/tweet_item.dart';
import '../models/user_gist_entry.dart';
import '../utils/date_helper.dart';
import '../utils/env_helper.dart';
import '../utils/url_security.dart';

const String _externalGithubUsername = String.fromEnvironment('GITHUB_USERNAME');

class GalleryData {
  final String userName;
  final List<TweetItem> items;
  final Map<String, String> userGists; // username -> gist_id
  final Map<String, int> userPriorities; // username -> priority_updated_at
  final Map<String, UserGistEntry> userGistEntries; // username -> UserGistEntry

  const GalleryData({
    required this.userName,
    required this.items,
    this.userGists = const {},
    this.userPriorities = const {},
    this.userGistEntries = const {},
  });
}

class GalleryRepository {
  static const int _maxUserGistCacheEntries = 60;
  static const Duration _userGistCacheTtl = Duration(minutes: 5);

  final http.Client? _httpClient;
  final DateTime Function() _clock;
  final Map<String, ({String body, DateTime fetchedAt})> _userGistRawCache = {};
  final Map<String, Future<String>> _inFlightUserGistFetches = {};

  GalleryRepository({
    http.Client? httpClient,
    DateTime Function()? clock,
  }) : _httpClient = httpClient,
       _clock = clock ?? DateTime.now;

  static const String _keyDataSource = 'selected_data_source';
  static const String _keyGistId = 'last_gist_id';
  static const String _keyAdminAuth = 'admin_authenticated';
  static const String _keyScrollIndex = 'grid_last_index';
  static const String _keyCachedData = 'cached_gist_data';
  static const String _keyCachedUpdatedAt = 'cached_updated_at';
  static const String _keyFavoriteUsers = 'favorite_users';
  static const String _keyManuallyAddedFavorites = 'manually_added_favorites';
  static const String _keyFollowingUsers = 'following_users';
  static const String _keyFavoritesGistId = 'favorites_gist_id';
  static const String _keyUserPriorities = 'user_priorities';
  static const String _keyGridColumnCount = 'gallery_grid_column_count';
  static const String _keyMainGridColumnCount =
      'gallery_main_grid_column_count';
  static const String _keyAccountGridColumnCount =
      'gallery_account_grid_column_count';
  static const int defaultGridColumnCount = 2;
  static const String _keyRowHeightMode = 'gallery_row_height_mode';
  static const String defaultRowHeightMode = 'tallest';
  static const String _keyRandomViewMode = 'gallery_random_view_mode';
  static const String randomViewModeHorizontal = 'horizontal';
  static const String randomViewModeVertical = 'vertical';
  static const String defaultRandomViewMode = randomViewModeVertical;
  static const String _keyRandomDateFilter = 'gallery_random_date_filter';
  static const String _keyHiddenGalleryTabs = 'gallery_hidden_tabs';
  static const String _keyShownDefaultHiddenTabs =
      'gallery_shown_default_hidden_tabs';
  static const String _keyAllowMobileWithoutPrompt =
      'gallery_allow_mobile_without_prompt';

  /// [JA] 現在のデータ取得元（X と Instagram でキャッシュ・Gist ID・お気に入りを完全分離）
  DataSource _source = DataSource.x;
  DataSource get source => _source;
  void setSource(DataSource newSource) {
    if (_source != newSource) {
      _source = newSource;
      lastGistFilename = null;
      invalidateUserGistCache();
    }
  }

  /// [JA] 子 Gist のインメモリキャッシュを破棄する（gistId 省略時は全件クリア）
  /// [EN] Invalidates the in-memory child Gist cache (clears all when gistId is omitted)
  void invalidateUserGistCache([String? gistId]) {
    if (gistId == null) {
      _userGistRawCache.clear();
    } else {
      _userGistRawCache.remove(gistId.trim());
    }
  }

  String _scopedKey(String baseKey) => '${_source.storagePrefix}$baseKey';

  /// 最後にヒットした Gist ファイル名を記憶（削除時の上書きに使用）
  String? lastGistFilename;

  String get owner => resolveEnv(_externalGithubUsername, 'GITHUB_USERNAME');

  String _gistRawBaseUrl(String gistId) {
    final trimmedId = gistId.trim();
    if (!UrlSecurity.isValidGistId(trimmedId)) {
      throw Exception(AppLocalizations.current.invalidGistIdError);
    }
    if (UrlSecurity.isValidGithubUsername(owner)) {
      return 'https://gist.githubusercontent.com/${owner.trim()}/$trimmedId/raw/';
    }
    return 'https://gist.githubusercontent.com/raw/$trimmedId/';
  }

  /// data.json → gallary_data.json フォールバック付きで Gist raw を取得
  Future<http.Response> _fetchGistRaw(String gistId) async {
    final baseUrl = _gistRawBaseUrl(gistId);
    final t = _clock().millisecondsSinceEpoch;
    Future<http.Response> getUri(Uri uri) =>
        _httpClient != null ? _httpClient.get(uri) : http.get(uri);
    var response = await getUri(Uri.parse('${baseUrl}data.json?t=$t'));
    if (response.statusCode == 404) {
      response = await getUri(Uri.parse('${baseUrl}gallary_data.json?t=$t'));
    }
    return response;
  }

  /// [JA] 子 Gist raw JSON をインメモリキャッシュ＋同時リクエスト合流付きで取得する
  /// [EN] Fetches child Gist raw JSON with bounded LRU in-memory cache and in-flight dedup
  Future<String> _fetchUserGistBodyCached(
    String gistId, {
    required String Function(String) errorMessageBuilder,
  }) async {
    final key = gistId.trim();
    final now = _clock();
    final cached = _userGistRawCache[key];
    if (cached != null) {
      if (now.difference(cached.fetchedAt) <= _userGistCacheTtl) {
        // LRU 順を最新へ更新
        _userGistRawCache.remove(key);
        _userGistRawCache[key] = cached;
        return cached.body;
      }
      _userGistRawCache.remove(key);
    }

    final existingFuture = _inFlightUserGistFetches[key];
    if (existingFuture != null) {
      return existingFuture;
    }

    final future = () async {
      final response = await _fetchGistRaw(key);
      if (response.statusCode != 200) {
        throw Exception(errorMessageBuilder(key));
      }
      final body = utf8.decode(response.bodyBytes);
      _userGistRawCache.remove(key);
      _userGistRawCache[key] = (body: body, fetchedAt: _clock());
      while (_userGistRawCache.length > _maxUserGistCacheEntries) {
        _userGistRawCache.remove(_userGistRawCache.keys.first);
      }
      return body;
    }();

    _inFlightUserGistFetches[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightUserGistFetches[key], future)) {
        _inFlightUserGistFetches.remove(key);
      }
    }
  }

  /// Gist からギャラリーデータを取得（キャッシュ対応）
  Future<GalleryData> fetchGalleryData(
    String gistId, {
    String? remoteUpdatedAt,
  }) async {
    gistId = gistId.trim(); // 余分な空白を除去

    // キャッシュチェック: remoteUpdatedAt が提供されていて保存済みと一致すれば使う
    // Web版は localStorage のサイズ制限があるためキャッシュをスキップ
    if (!kIsWeb && remoteUpdatedAt != null && remoteUpdatedAt.isNotEmpty) {
      final cachedAt = await getCachedUpdatedAt();
      if (cachedAt == remoteUpdatedAt) {
        final cached = await getCachedData();
        if (cached != null) {
          debugPrint("Using cached data (updated_at: $remoteUpdatedAt)");
          return _parseGalleryData(cached);
        }
      }
    }

    final response = await _fetchGistRaw(gistId);

    if (response.statusCode == 200) {
      // レスポンスURLからファイル名を判別
      final filename =
          response.request?.url.pathSegments.last.split('?').first ??
          'data.json';
      lastGistFilename = filename;
      final jsonStr = utf8.decode(response.bodyBytes);
      // キャッシュ保存（Web版はスキップ、保存失敗しても続行）
      if (!kIsWeb && remoteUpdatedAt != null && remoteUpdatedAt.isNotEmpty) {
        try {
          await saveCache(jsonStr, remoteUpdatedAt);
          debugPrint("Cache saved: updatedAt=$remoteUpdatedAt");
        } catch (e) {
          debugPrint("Cache save failed: $e");
        }
      }
      return _parseGalleryData(jsonStr);
    } else {
      throw Exception(AppLocalizations.current.invalidGistIdError);
    }
  }

  /// Master Gist の JSON 文字列を GalleryData にパースする
  GalleryData parseGalleryDataJson(String jsonStr) => _parseGalleryData(jsonStr);

  GalleryData _parseGalleryData(String jsonStr) {
    final data = json.decode(jsonStr);
    final tweets = (data['tweets'] as List? ?? [])
        .map((e) => TweetItem.fromJson(e as Map<String, dynamic>))
        .where((item) => item.mediaUrls.isNotEmpty)
        .toList();
    final userGistsRaw = data['user_gists'] as Map<String, dynamic>? ?? {};
    final Map<String, String> userGists = {};
    final Map<String, int> userPriorities = {};
    final Map<String, UserGistEntry> userGistEntries = {};
    for (final entry in userGistsRaw.entries) {
      final userEntry = UserGistEntry.fromDynamic(entry.value);
      userGists[entry.key] = userEntry.gistId;
      userPriorities[entry.key] = userEntry.priorityUpdatedAt;
      userGistEntries[entry.key] = userEntry;
    }
    return GalleryData(
      userName: data['user_screen_name'] ?? '',
      items: tweets,
      userGists: userGists,
      userPriorities: userPriorities,
      userGistEntries: userGistEntries,
    );
  }

  /// ユーザー別GistのJSON文字列から対象ユーザーのツイート一覧をパースする
  List<TweetItem> parseUserGistJson(String jsonStr, String username) {
    final data = json.decode(jsonStr);

    // 1. 標準の子Gist形式 (users -> username -> tweets)
    final users = data['users'] as Map<String, dynamic>?;
    if (users != null) {
      Map<String, dynamic>? userData;
      if (users.containsKey(username)) {
        userData = users[username] as Map<String, dynamic>?;
      } else {
        final targetLower = username.toLowerCase();
        for (final entry in users.entries) {
          if (entry.key.toLowerCase() == targetLower) {
            userData = entry.value as Map<String, dynamic>?;
            break;
          }
        }
      }

      if (userData != null) {
        final tweets = (userData['tweets'] as List? ?? [])
            .map((e) => TweetItem.fromJson(e as Map<String, dynamic>))
            .where((item) => item.mediaUrls.isNotEmpty)
            .toList();
        tweets.sort(compareTweetsByNewest);
        return tweets;
      }
    }

    // 2. フォールバック: 直下に 'tweets' がある形式
    if (data is Map<String, dynamic> && data.containsKey('tweets')) {
      final tweets = (data['tweets'] as List? ?? [])
          .map((e) => TweetItem.fromJson(e as Map<String, dynamic>))
          .where((item) => item.mediaUrls.isNotEmpty)
          .toList();
      tweets.sort(compareTweetsByNewest);
      return tweets;
    }

    debugPrint('[fetchUserGist] ERROR: User $username not found in Gist JSON');
    return [];
  }

  /// ユーザー別Gistからツイートを取得（階層構造: users -> username -> tweets）
  Future<List<TweetItem>> fetchUserGist(String gistId, String username) async {
    final key = gistId.trim();
    final isCached = _userGistRawCache.containsKey(key);
    if (!isCached && !_inFlightUserGistFetches.containsKey(key)) {
      debugPrint('[fetchUserGist] START: username=$username, gistId=$key');
    }
    final body = await _fetchUserGistBodyCached(
      key,
      errorMessageBuilder: (id) =>
          AppLocalizations.current.failedToLoadUserGallery(id),
    );
    return parseUserGistJson(body, username);
  }

  /// Gist内の全ユーザーのツイートを結合して返す（キーワード検索用）
  Future<List<TweetItem>> fetchAllGistTweets(String gistId) async {
    final body = await _fetchUserGistBodyCached(
      gistId,
      errorMessageBuilder: (id) =>
          AppLocalizations.current.failedToLoadGist(id),
    );

    final data = json.decode(body);
    final List<TweetItem> allTweets = [];

    // multi-user形式: users -> username -> tweets を全結合
    final users = data['users'] as Map<String, dynamic>?;
    if (users != null) {
      for (final userData in users.values) {
        final tweets =
            (userData as Map<String, dynamic>)['tweets'] as List? ?? [];
        allTweets.addAll(
          tweets
              .map((e) => TweetItem.fromJson(e as Map<String, dynamic>))
              .where((item) => item.mediaUrls.isNotEmpty),
        );
      }
    }

    // フォールバック: 直下の tweets
    if (allTweets.isEmpty &&
        data is Map<String, dynamic> &&
        data.containsKey('tweets')) {
      allTweets.addAll(
        (data['tweets'] as List? ?? [])
            .map((e) => TweetItem.fromJson(e as Map<String, dynamic>))
            .where((item) => item.mediaUrls.isNotEmpty),
      );
    }

    return allTweets;
  }

  /// マスターGist用のJSON文字列を構築
  String buildMasterGistJson(
    List<TweetItem> items, {
    String userName = '',
    Map<String, String> userGists = const {},
    Map<String, int> userPriorities = const {},
    Map<String, UserGistEntry> userGistEntries = const {},
  }) {
    // スキーマ統一: user_gists の各アカウントデータに必ず priority_updated_at を持たせる
    final lowerPriorityMap = {
      for (final e in userPriorities.entries) e.key.toLowerCase(): e.value,
    };
    final lowerEntryMap = {
      for (final e in userGistEntries.entries) e.key.toLowerCase(): e.value,
    };
    final Map<String, dynamic> formattedUserGists = {};
    for (final entry in userGists.entries) {
      final existingEntry = userGistEntries[entry.key] ??
          lowerEntryMap[entry.key.toLowerCase()];
      final priority = userPriorities[entry.key] ??
          lowerPriorityMap[entry.key.toLowerCase()] ??
          existingEntry?.priorityUpdatedAt ??
          0;
      final isCandidate = existingEntry?.isCandidate ?? false;
      final isUnavailable = existingEntry?.isUnavailable ?? false;
      final hasVideo = existingEntry?.hasVideo ?? false;
      final lastMediaUpdatedAt = existingEntry?.lastMediaUpdatedAt ?? 0;
      final categories = existingEntry?.categories ?? const <String>[];
      final categoryThumbs =
          existingEntry?.categoryThumbs ?? const <String, String>{};
      formattedUserGists[entry.key] = UserGistEntry(
        gistId: entry.value,
        priorityUpdatedAt: priority,
        isCandidate: isCandidate,
        isUnavailable: isUnavailable,
        hasVideo: hasVideo,
        lastMediaUpdatedAt: lastMediaUpdatedAt,
        categories: categories,
        categoryThumbs: categoryThumbs,
        mediaCount: existingEntry?.mediaCount,
        postCount: existingEntry?.postCount,
        xMediaCount: existingEntry?.xMediaCount,
        isFullFetched: existingEntry?.isFullFetched ?? false,
        isFullClassified: existingEntry?.isFullClassified ?? false,
      ).toJson();
    }

    return json.encode({
      'user_screen_name': userName,
      if (formattedUserGists.isNotEmpty) 'user_gists': formattedUserGists,
      'tweets': items.map((item) => item.toMasterJson()).toList(),
    });
  }

  /// 既存のバッチGist JSON文字列をベースに、対象ユーザーのツイートを更新した全体JSONを構築する
  String buildUserBatchGistJsonFromRaw(
    String rawJsonContent,
    String username,
    List<TweetItem> remainingItems, {
    Set<String> deletedIds = const {},
  }) {
    final data = json.decode(rawJsonContent) as Map<String, dynamic>;
    final users = (data['users'] as Map<String, dynamic>?) ?? {};

    // 大文字小文字の揺れで重複キーができないよう既存キーを解決
    String targetKey = username;
    if (!users.containsKey(username)) {
      final targetLower = username.toLowerCase();
      for (final existingKey in users.keys) {
        if (existingKey.toLowerCase() == targetLower) {
          targetKey = existingKey;
          break;
        }
      }
    }

    if (remainingItems.isEmpty) {
      users.remove(targetKey);
    } else {
      users[targetKey] = {
        'tweets': remainingItems.map((item) => item.toJson()).toList(),
      };
    }
    data['users'] = users;

    // deleted_ids に追加（重複排除）
    if (deletedIds.isNotEmpty) {
      final existingDeleted = ((data['deleted_ids'] as List?) ?? [])
          .cast<String>()
          .toSet();
      existingDeleted.addAll(deletedIds);
      data['deleted_ids'] = existingDeleted.toList();
    }

    return json.encode(data);
  }

  /// バッチGist内の対象ユーザーのツイートを更新した全体JSONを返す
  Future<String> buildUserBatchGistJson(
    String gistId,
    String username,
    List<TweetItem> remainingItems, {
    Set<String> deletedIds = const {},
  }) async {
    final response = await _fetchGistRaw(gistId);
    if (response.statusCode != 200) {
      throw Exception(AppLocalizations.current.failedToFetchBatchGist(gistId));
    }
    return buildUserBatchGistJsonFromRaw(
      utf8.decode(response.bodyBytes),
      username,
      remainingItems,
      deletedIds: deletedIds,
    );
  }

  // --- SharedPreferences ヘルパー ---

  Future<DataSource> loadSelectedDataSource() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return DataSourceX.fromKey(prefs.getString(_keyDataSource));
    } catch (_) {
      return DataSource.x;
    }
  }

  Future<void> saveSelectedDataSource(DataSource source) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyDataSource, source.key);
    } catch (_) {}
  }

  Future<String?> getSavedGistId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_scopedKey(_keyGistId));
  }

  Future<void> saveGistId(String gistId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_scopedKey(_keyGistId), gistId.trim());
  }

  /// Refresh / Append 共通の管理者認証状態（一度通ったら以降は不要）
  Future<bool> isAdminAuthenticated() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_keyAdminAuth) ?? false;
  }

  Future<void> setAdminAuthenticated(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyAdminAuth, value);
  }

  Future<String?> getCachedData() async {
    if (kIsWeb) return null;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_scopedKey(_keyCachedData));
  }

  Future<String?> getCachedUpdatedAt() async {
    if (kIsWeb) return null;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_scopedKey(_keyCachedUpdatedAt));
  }

  Future<void> saveCache(String jsonData, String updatedAt) async {
    if (kIsWeb) return; // Web版はlocalStorageのサイズ制限のためスキップ
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_scopedKey(_keyCachedData), jsonData);
    await prefs.setString(_scopedKey(_keyCachedUpdatedAt), updatedAt);
  }

  Future<void> clearCache() async {
    invalidateUserGistCache();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_scopedKey(_keyCachedData));
    await prefs.remove(_scopedKey(_keyCachedUpdatedAt));
  }

  Future<int?> getSavedScrollIndex() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_scopedKey(_keyScrollIndex));
  }

  Future<void> saveScrollIndex(int index) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_scopedKey(_keyScrollIndex), index);
  }

  /// 選択中プラットフォーム上にユーザーが存在するか確認（404なら不存在、それ以外は存在とみなす）
  Future<bool> checkUserExistsOnX(String username) async {
    try {
      final response = await http
          .get(Uri.parse(_source.profileUrl(username)))
          .timeout(const Duration(seconds: 8));
      return response.statusCode != 404;
    } catch (e) {
      debugPrint('${_source.displayName} user check error: $e');
      return true; // 確認失敗時は存在すると仮定して進める
    }
  }

  Future<Set<String>> loadFavoriteUsers() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_scopedKey(_keyFavoriteUsers)) ?? []).toSet();
  }

  Future<void> saveFavoriteUsers(Set<String> users) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_scopedKey(_keyFavoriteUsers), users.toList());
  }

  /// [JA] この端末で手動でお気に入り ON にしたユーザー（小文字正規化）を読み込む
  Future<Set<String>> loadManuallyAddedFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_scopedKey(_keyManuallyAddedFavorites)) ?? [])
        .map((u) => u.toLowerCase())
        .toSet();
  }

  /// [JA] この端末で手動でお気に入り ON にしたユーザー（小文字正規化）を保存する
  Future<void> saveManuallyAddedFavorites(Set<String> users) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _scopedKey(_keyManuallyAddedFavorites),
      users.map((u) => u.toLowerCase()).toSet().toList(),
    );
  }

  /// [JA] キャッシュ済みフォロー中ユーザー（小文字正規化）を読み込む
  /// [EN] Loads cached following usernames (lowercased) from SharedPreferences
  Future<Set<String>> loadFollowingUsers() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_scopedKey(_keyFollowingUsers)) ?? [])
        .map((u) => u.toLowerCase())
        .where((u) => u.isNotEmpty)
        .toSet();
  }

  /// [JA] フォロー中ユーザー（小文字正規化）をローカル SharedPreferences に保存する
  /// [EN] Saves following usernames (lowercased) to SharedPreferences
  Future<void> saveFollowingUsers(Set<String> users) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _scopedKey(_keyFollowingUsers),
      users.map((u) => u.toLowerCase()).where((u) => u.isNotEmpty).toSet().toList(),
    );
  }

  Future<String?> loadFavoritesGistId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_scopedKey(_keyFavoritesGistId));
  }

  Future<void> saveFavoritesGistId(String gistId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_scopedKey(_keyFavoritesGistId), gistId);
  }

  /// [JA] ローカル SharedPreferences にピン留め状態が既に保存されているか（初回移行判定用）
  Future<bool> hasSavedUserPriorities() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.containsKey(_scopedKey(_keyUserPriorities));
  }

  /// [JA] ローカル SharedPreferences からピン留め（優先度）マップを読み込む
  Future<Map<String, int>> loadUserPriorities() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonStr = prefs.getString(_scopedKey(_keyUserPriorities));
    if (jsonStr == null || jsonStr.isEmpty) return {};
    try {
      final decoded = json.decode(jsonStr) as Map<String, dynamic>;
      return decoded.map(
        (k, v) => MapEntry(
          k,
          v is num ? v.toInt() : (int.tryParse(v.toString()) ?? 0),
        ),
      );
    } catch (e) {
      debugPrint('Error loading user priorities from SharedPreferences: $e');
      return {};
    }
  }

  /// [JA] ピン留め（優先度）マップをローカル SharedPreferences に保存する
  Future<void> saveUserPriorities(Map<String, int> priorities) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _scopedKey(_keyUserPriorities),
      json.encode(priorities),
    );
  }

  /// [JA] SharedPreferences から安全に設定値を読み込む共通ヘルパー
  /// [EN] Shared helper to safely read a preference with fallback
  Future<T> _readPrefs<T>(
    T defaultValue,
    String label,
    T? Function(SharedPreferences prefs) reader,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final value = reader(prefs);
      if (value != null) return value;
    } catch (e) {
      if (!e.toString().contains('Binding has not yet been initialized')) {
        debugPrint('Error loading $label from SharedPreferences: $e');
      }
    }
    return defaultValue;
  }

  /// [JA] SharedPreferences へ安全に設定値を書き込む共通ヘルパー
  /// [EN] Shared helper to safely write a preference
  Future<void> _writePrefs(
    String label,
    Future<void> Function(SharedPreferences prefs) writer,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await writer(prefs);
    } catch (e) {
      if (!e.toString().contains('Binding has not yet been initialized')) {
        debugPrint('Error saving $label to SharedPreferences: $e');
      }
    }
  }

  Future<int> _loadColumnCount(String key, {String? fallbackKey}) => _readPrefs(
    defaultGridColumnCount,
    'column count ($key)',
    (prefs) {
      final count = prefs.getInt(key) ??
          (fallbackKey != null ? prefs.getInt(fallbackKey) : null);
      return (count != null && count >= 1 && count <= 3) ? count : null;
    },
  );

  Future<void> _saveColumnCount(String key, int count, {String? mirrorKey}) =>
      _writePrefs('column count ($key)', (prefs) async {
        await prefs.setInt(key, count);
        if (mirrorKey != null) {
          await prefs.setInt(mirrorKey, count);
        }
      });

  /// [JA] メインギャラリー（Favorite, Users, Candidate）のグリッド列数を読み込む（1, 2, 3 のいずれか。デフォルト2）
  Future<int> loadMainGridColumnCount() => _loadColumnCount(
      _keyMainGridColumnCount,
      fallbackKey: _keyGridColumnCount);

  /// [JA] メインギャラリーのグリッド列数をローカル SharedPreferences に保存する
  Future<void> saveMainGridColumnCount(int count) => _saveColumnCount(
      _keyMainGridColumnCount, count,
      mirrorKey: _keyGridColumnCount);

  /// [JA] アカウントギャラリーのグリッド列数を読み込む（1, 2, 3 のいずれか。デフォルト2）
  Future<int> loadAccountGridColumnCount() =>
      _loadColumnCount(_keyAccountGridColumnCount);

  /// [JA] アカウントギャラリーのグリッド列数をローカル SharedPreferences に保存する
  Future<void> saveAccountGridColumnCount(int count) =>
      _saveColumnCount(_keyAccountGridColumnCount, count);

  /// [JA] 既存互換用
  Future<int> loadGridColumnCount() => loadMainGridColumnCount();
  Future<void> saveGridColumnCount(int count) => saveMainGridColumnCount(count);

  /// [JA] 行の高さ基準（'shortest' または 'tallest'）を読み込む
  Future<String> loadRowHeightMode() => _readPrefs(
    defaultRowHeightMode,
    'row height mode',
    (prefs) {
      final mode = prefs.getString(_keyRowHeightMode);
      return (mode == 'shortest' || mode == 'tallest') ? mode : null;
    },
  );

  /// [JA] 行の高さ基準をローカル SharedPreferences に保存する
  Future<void> saveRowHeightMode(String mode) =>
      _writePrefs('row height mode', (prefs) => prefs.setString(_keyRowHeightMode, mode));

  /// [JA] ランダム表示形式（'horizontal' または 'vertical'）を読み込む
  Future<String> loadRandomViewMode() => _readPrefs(
    defaultRandomViewMode,
    'random view mode',
    (prefs) {
      final mode = prefs.getString(_keyRandomViewMode);
      return (mode == randomViewModeHorizontal || mode == randomViewModeVertical)
          ? mode
          : null;
    },
  );

  /// [JA] ランダム表示形式をローカル SharedPreferences に保存する
  Future<void> saveRandomViewMode(String mode) => _writePrefs(
    'random view mode',
    (prefs) => prefs.setString(_keyRandomViewMode, mode),
  );

  /// [JA] ランダム表示の期間フィルタ条件を読み込む
  Future<RandomDateFilter> loadRandomDateFilter() => _readPrefs(
    const RandomDateFilter.all(),
    'random date filter',
    (prefs) {
      final raw = prefs.getString(_keyRandomDateFilter);
      if (raw == null || raw.isEmpty) return null;
      final decoded = json.decode(raw);
      return decoded is Map<String, dynamic>
          ? RandomDateFilter.fromJson(decoded)
          : null;
    },
  );

  /// [JA] ランダム表示の期間フィルタ条件をローカル SharedPreferences に保存する
  Future<void> saveRandomDateFilter(RandomDateFilter filter) => _writePrefs(
    'random date filter',
    (prefs) => prefs.setString(_keyRandomDateFilter, json.encode(filter.toJson())),
  );

  /// [JA] 非表示に設定されているギャラリータブ一覧を読み込む
  ///      - Pinned / Favorites は常に表示
  ///      - 初期非表示タブ（分類ギャラリー 3 種）は明示的に表示ONにされない限り非表示
  /// [EN] Loads hidden gallery tabs from SharedPreferences
  Future<Set<GalleryTab>> loadHiddenGalleryTabs() => _readPrefs(
    GalleryTab.defaultHiddenTabs,
    'hidden gallery tabs',
    (prefs) {
      final hiddenKeys = prefs.getStringList(_keyHiddenGalleryTabs);
      final shownDefaultHiddenKeys = prefs.getStringList(
        _keyShownDefaultHiddenTabs,
      );
      if (hiddenKeys == null && shownDefaultHiddenKeys == null) return null;

      final result = GalleryTab.defaultHiddenTabs;
      if (hiddenKeys != null) {
        for (final key in hiddenKeys) {
          final tab = GalleryTab.fromKey(key);
          if (tab != null && !tab.isAlwaysVisible) {
            result.add(tab);
          }
        }
      }
      if (shownDefaultHiddenKeys != null) {
        for (final key in shownDefaultHiddenKeys) {
          final tab = GalleryTab.fromKey(key);
          if (tab != null && tab.isDefaultHidden) {
            result.remove(tab);
          }
        }
      }
      return result;
    },
  );

  /// [JA] 非表示ギャラリータブ一覧をローカル SharedPreferences に保存する
  /// [EN] Saves hidden gallery tabs to SharedPreferences
  Future<void> saveHiddenGalleryTabs(Set<GalleryTab> hiddenTabs) => _writePrefs(
    'hidden gallery tabs',
    (prefs) async {
      final hiddenDefaultVisibleKeys = hiddenTabs
          .where((tab) => !tab.isAlwaysVisible && !tab.isDefaultHidden)
          .map((tab) => tab.key)
          .toList();
      final shownDefaultHiddenKeys = GalleryTab.defaultHiddenTabs
          .where((tab) => !hiddenTabs.contains(tab))
          .map((tab) => tab.key)
          .toList();
      await prefs.setStringList(_keyHiddenGalleryTabs, hiddenDefaultVisibleKeys);
      await prefs.setStringList(
        _keyShownDefaultHiddenTabs,
        shownDefaultHiddenKeys,
      );
    },
  );

  /// [JA] モバイル通信時に確認ポップアップなしで接続する設定を読み込む（デフォルト: false）
  /// [EN] Loads whether to connect on mobile data without prompt (default: false)
  Future<bool> loadAllowMobileWithoutPrompt() => _readPrefs(
    false,
    'allow mobile without prompt',
    (prefs) => prefs.getBool(_keyAllowMobileWithoutPrompt),
  );

  /// [JA] モバイル通信時に確認ポップアップなしで接続する設定を保存する
  /// [EN] Saves whether to connect on mobile data without prompt
  Future<void> saveAllowMobileWithoutPrompt(bool allow) => _writePrefs(
    'allow mobile without prompt',
    (prefs) => prefs.setBool(_keyAllowMobileWithoutPrompt, allow),
  );
}
