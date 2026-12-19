import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../l10n/app_localizations.dart';
import '../models/data_source.dart';
import '../models/gallery_tab.dart';
import '../models/random_date_filter.dart';
import '../models/tweet_item.dart';
import '../models/user_gist_entry.dart';
import '../services/gallery_repository.dart';
import '../services/github_service.dart';
import '../utils/date_helper.dart';
import '../utils/env_helper.dart';

enum GalleryStatus { initial, loading, authenticated, error }

const String _externalMasterGistId = String.fromEnvironment('MASTER_GIST_ID');
const String _externalFavoriteGistId = String.fromEnvironment(
  'FAVORITE_GIST_ID',
);
const String _externalIgMasterGistId = String.fromEnvironment(
  'IG_MASTER_GIST_ID',
);
const String _externalIgFavoriteGistId = String.fromEnvironment(
  'IG_FAVORITE_GIST_ID',
);
const String _externalTiktokMasterGistId = String.fromEnvironment(
  'TIKTOK_MASTER_GIST_ID',
);
const String _externalTiktokFavoriteGistId = String.fromEnvironment(
  'TIKTOK_FAVORITE_GIST_ID',
);

class GalleryViewModel extends ChangeNotifier {
  final GalleryRepository _repository;
  final GitHubService _githubService;

  GalleryViewModel({
    GalleryRepository? repository,
    GitHubService? githubService,
  }) : _repository = repository ?? GalleryRepository(),
       _githubService = githubService ?? GitHubService();

  // --- 状態 ---
  DataSource _currentSource = DataSource.x;
  DataSource get currentSource => _currentSource;

  GalleryStatus _status = GalleryStatus.initial;
  GalleryStatus get status => _status;

  int _mainGridColumnCount = GalleryRepository.defaultGridColumnCount;
  int get mainGridColumnCount => _mainGridColumnCount;

  int _accountGridColumnCount = GalleryRepository.defaultGridColumnCount;
  int get accountGridColumnCount => _accountGridColumnCount;

  /// 既存互換ゲッター（メインギャラリー列数）
  int get gridColumnCount => _mainGridColumnCount;

  String _rowHeightMode = GalleryRepository.defaultRowHeightMode;
  String get rowHeightMode => _rowHeightMode;

  String _randomViewMode = GalleryRepository.defaultRandomViewMode;
  String get randomViewMode => _randomViewMode;
  bool get isRandomVerticalScroll =>
      _randomViewMode == GalleryRepository.randomViewModeVertical;

  RandomDateFilter _randomDateFilter = const RandomDateFilter.all();
  RandomDateFilter get randomDateFilter => _randomDateFilter;

  Set<GalleryTab> _hiddenGalleryTabs = GalleryTab.defaultHiddenTabs;
  Set<GalleryTab> get hiddenGalleryTabs => Set.unmodifiable(_hiddenGalleryTabs);

  bool _allowMobileWithoutPrompt = false;
  bool get allowMobileWithoutPrompt => _allowMobileWithoutPrompt;

  /// [JA] 現在表示対象となっているギャラリータブ一覧（Favorites は常に先頭に含まれる）
  /// [EN] Ordered list of currently visible gallery tabs (Favorites is always included)
  List<GalleryTab> get visibleGalleryTabs => GalleryTab.values
      .where(isGalleryTabVisible)
      .toList(growable: false);

  /// [JA] 指定タブが表示対象かどうかを返す（Favorites は常に true）
  /// [EN] Returns whether the specified tab is visible (Favorites is always true)
  bool isGalleryTabVisible(GalleryTab tab) =>
      tab.isAlwaysVisible || !_hiddenGalleryTabs.contains(tab);

  Future<void> loadMainGridColumnCount() async {
    try {
      final count = await _repository.loadMainGridColumnCount();
      if (_mainGridColumnCount != count) {
        _mainGridColumnCount = count;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> setMainGridColumnCount(int count) async {
    if (_mainGridColumnCount == count) return;
    _mainGridColumnCount = count;
    notifyListeners();
    await _repository.saveMainGridColumnCount(count);
  }

  Future<void> loadAccountGridColumnCount() async {
    try {
      final count = await _repository.loadAccountGridColumnCount();
      if (_accountGridColumnCount != count) {
        _accountGridColumnCount = count;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> setAccountGridColumnCount(int count) async {
    if (_accountGridColumnCount == count) return;
    _accountGridColumnCount = count;
    notifyListeners();
    await _repository.saveAccountGridColumnCount(count);
  }

  /// 既存互換メソッド
  Future<void> loadGridColumnCount() => loadMainGridColumnCount();
  Future<void> setGridColumnCount(int count) => setMainGridColumnCount(count);

  Future<void> loadRowHeightMode() async {
    try {
      final mode = await _repository.loadRowHeightMode();
      if (_rowHeightMode != mode) {
        _rowHeightMode = mode;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> setRowHeightMode(String mode) async {
    if (_rowHeightMode == mode) return;
    _rowHeightMode = mode;
    notifyListeners();
    await _repository.saveRowHeightMode(mode);
  }

  Future<void> loadRandomViewMode() async {
    try {
      final mode = await _repository.loadRandomViewMode();
      if (_randomViewMode != mode) {
        _randomViewMode = mode;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> setRandomViewMode(String mode) async {
    if (_randomViewMode == mode) return;
    _randomViewMode = mode;
    notifyListeners();
    await _repository.saveRandomViewMode(mode);
  }

  Future<void> loadRandomDateFilter() async {
    try {
      final filter = await _repository.loadRandomDateFilter();
      if (_randomDateFilter != filter) {
        _randomDateFilter = filter;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> setRandomDateFilter(RandomDateFilter filter) async {
    if (_randomDateFilter == filter) return;
    _randomDateFilter = filter;
    notifyListeners();
    await _repository.saveRandomDateFilter(filter);
  }

  /// [JA] 非表示ギャラリータブ設定を SharedPreferences から読み込む
  /// [EN] Loads hidden gallery tab settings from SharedPreferences
  Future<void> loadHiddenGalleryTabs() async {
    try {
      final loaded = await _repository.loadHiddenGalleryTabs();
      if (!setEquals(_hiddenGalleryTabs, loaded)) {
        _hiddenGalleryTabs = loaded;
        notifyListeners();
      }
    } catch (_) {}
  }

  /// [JA] 指定ギャラリータブの表示/非表示を切り替えて永続化する（Favorites は変更不可）
  /// [EN] Sets visibility of a gallery tab and persists it (Favorites is immutable)
  Future<void> setGalleryTabVisible(GalleryTab tab, bool visible) async {
    if (tab.isAlwaysVisible) return;
    final next = Set<GalleryTab>.from(_hiddenGalleryTabs);
    if (visible) {
      next.remove(tab);
    } else {
      next.add(tab);
    }
    if (setEquals(_hiddenGalleryTabs, next)) return;
    _hiddenGalleryTabs = next;
    notifyListeners();
    await _repository.saveHiddenGalleryTabs(_hiddenGalleryTabs);
  }

  /// [JA] モバイル通信時の確認スキップ設定を SharedPreferences から読み込む
  /// [EN] Loads allow-mobile-without-prompt preference from SharedPreferences
  Future<void> loadAllowMobileWithoutPrompt() async {
    try {
      final allow = await _repository.loadAllowMobileWithoutPrompt();
      if (_allowMobileWithoutPrompt != allow) {
        _allowMobileWithoutPrompt = allow;
        notifyListeners();
      }
    } catch (_) {}
  }

  /// [JA] モバイル通信時の確認スキップ設定を切り替えて永続化する
  /// [EN] Updates and persists allow-mobile-without-prompt preference
  Future<void> setAllowMobileWithoutPrompt(bool allow) async {
    if (_allowMobileWithoutPrompt == allow) return;
    _allowMobileWithoutPrompt = allow;
    notifyListeners();
    await _repository.saveAllowMobileWithoutPrompt(allow);
  }

  List<TweetItem> _items = [];
  List<TweetItem> get items => _items;

  String _userName = '';
  String get userName => _userName;

  Map<String, String> _userGists = {};
  Map<String, String> get userGists => _userGists;

  Map<String, int> _userPriorities = {};
  Map<String, int> get userPriorities => _userPriorities;

  /// [JA] お気に入りタップで Candidate 属性をローカル解除したが Master Gist へ未反映のユーザー名集合（小文字）
  /// [EN] Lowercased usernames with local Candidate->Favorite promotions pending a batched Master Gist save
  Set<String> _pendingCandidatePromotions = {};

  /// [JA] 現在ピン留め中のアカウント一覧（favorites.json 同期用）
  /// [EN] List of currently pinned accounts (synced via favorites.json)
  List<String> get pinnedUsers => _userPriorities.entries
      .where((e) => e.value > 0)
      .map((e) => e.key)
      .toList();

  Map<String, int> _remapPrioritiesToCanonical(
    Map<String, int> raw,
    Iterable<String> canonicalKeys,
  ) {
    final canonicalByLower = <String, String>{
      for (final k in canonicalKeys) k.toLowerCase(): k,
    };
    final result = <String, int>{};
    for (final entry in raw.entries) {
      final canonical = canonicalByLower[entry.key.toLowerCase()] ?? entry.key;
      result[canonical] = entry.value;
    }
    return result;
  }

  MapEntry<String, V>? _findEntryIgnoreCase<V>(Map<String, V> map, String key) {
    if (map.containsKey(key)) {
      return MapEntry(key, map[key] as V);
    }
    final lower = key.toLowerCase();
    for (final entry in map.entries) {
      if (entry.key.toLowerCase() == lower) {
        return entry;
      }
    }
    return null;
  }

  Map<String, UserGistEntry> _userGistEntries = {};
  Map<String, UserGistEntry> get userGistEntries => _userGistEntries;

  /// [JA] 指定ユーザーの UserGistEntry を大文字・小文字を区別せず取得する
  /// [EN] Looks up a user's UserGistEntry case-insensitively
  UserGistEntry? getUserGistEntry(String username) =>
      _findEntryIgnoreCase(_userGistEntries, username)?.value;

  /// [JA] 子Gist読込・削除時にメモリ上の総メディア数・投稿数を最新化する（Gist書込なし）
  /// [EN] Updates cached media/post counts in memory when child Gist is loaded or edited
  void updateUserMediaCountsLocally(
    String username, {
    required int mediaCount,
    required int postCount,
  }) {
    final existing = _findEntryIgnoreCase(_userGistEntries, username);
    if (existing == null) return;
    if (existing.value.mediaCount == mediaCount &&
        existing.value.postCount == postCount) {
      return;
    }
    _userGistEntries = Map<String, UserGistEntry>.from(_userGistEntries)
      ..[existing.key] = existing.value.copyWith(
        mediaCount: mediaCount,
        postCount: postCount,
      );
    notifyListeners();
  }

  bool isCandidate(String username) =>
      _findEntryIgnoreCase(_userGistEntries, username)?.value.isCandidate ??
      false;

  bool isUnavailable(String username) =>
      _findEntryIgnoreCase(_userGistEntries, username)?.value.isUnavailable ??
      false;

  /// [JA] アカウントが指定画像カテゴリ ('real' / 'anime' / 'other') に該当するか返す
  /// [EN] Returns whether the account belongs to the specified media category
  bool hasMediaCategory(String username, String category) =>
      _findEntryIgnoreCase(_userGistEntries, username)
          ?.value
          .categories
          .contains(category) ??
      false;

  /// [JA] アカウントの指定カテゴリ用代表サムネイルURL（未設定時は null）
  /// [EN] Returns the representative thumbnail URL for the account's specified category, if any
  String? categoryThumbnailUrl(String username, String category) =>
      _findEntryIgnoreCase(_userGistEntries, username)
          ?.value
          .categoryThumbs[category];

  /// [JA] アカウントの取得不可 (is_unavailable) フラグを解除してマスターGistへ反映する
  /// [EN] Clears the is_unavailable flag for an account and persists to Master Gist
  Future<bool> clearUnavailable(String username) async {
    final existing = _findEntryIgnoreCase(_userGistEntries, username);
    if (existing == null || !existing.value.isUnavailable) {
      return false;
    }
    _userGistEntries = Map<String, UserGistEntry>.from(_userGistEntries)
      ..[existing.key] = existing.value.copyWith(isUnavailable: false);
    notifyListeners();
    return await _saveMasterGist(touchedUsers: {existing.key});
  }

  String _errorMessage = '';
  String get errorMessage => _errorMessage;

  // --- お気に入り ---
  Set<String> _favoriteUsers = {};
  Set<String> get favoriteUsers => _favoriteUsers;
  bool isFavorite(String username) => _favoriteUsers.contains(username);

  // --- X フォロー中アカウント（FAVORITE_GIST_ID の following.json から同期） ---
  Set<String> _followingUsers = {};
  Set<String> get followingUsers => Set.unmodifiable(_followingUsers);
  bool isFollowing(String username) =>
      _currentSource == DataSource.x &&
      _followingUsers.contains(username.toLowerCase());

  /// [JA] この端末で手動でお気に入り ON にしたユーザー（小文字正規化）。
  ///      [Auto-Unfavorite] 済みアカウントの再お気に入り登録を区別するために使用する。
  Set<String> _manuallyAddedFavorites = {};

  /// [JA] 直近の saveFavoritesToGist() で自動解除済みとして上書き除外・同期した件数
  int _lastAutoUnfavoritedExcludedCount = 0;
  int get lastAutoUnfavoritedExcludedCount => _lastAutoUnfavoritedExcludedCount;

  // --- 選択状態 ---
  final Set<String> _selectedIds = {};
  Set<String> get selectedIds => _selectedIds;
  bool get isSelectionMode => _selectedIds.isNotEmpty;
  int get selectedCount => _selectedIds.length;

  /// [JA] 同一セッション内で更新した子Gist ID（CDNキャッシュの巻き戻りを防ぐためAPI経由で最新を取得）
  final Set<String> _recentlyModifiedChildGists = {};

  // --- Helper ---
  String get defaultMasterGistId {
    switch (_currentSource) {
      case DataSource.x:
        return resolveEnv(_externalMasterGistId, 'MASTER_GIST_ID');
      case DataSource.instagram:
        return resolveEnv(_externalIgMasterGistId, 'IG_MASTER_GIST_ID');
      case DataSource.tiktok:
        return resolveEnv(_externalTiktokMasterGistId, 'TIKTOK_MASTER_GIST_ID');
    }
  }

  String get favoriteGistId {
    switch (_currentSource) {
      case DataSource.x:
        return resolveEnv(_externalFavoriteGistId, 'FAVORITE_GIST_ID');
      case DataSource.instagram:
        return resolveEnv(_externalIgFavoriteGistId, 'IG_FAVORITE_GIST_ID');
      case DataSource.tiktok:
        return resolveEnv(
          _externalTiktokFavoriteGistId,
          'TIKTOK_FAVORITE_GIST_ID',
        );
    }
  }

  void _applySource(DataSource source) {
    _currentSource = source;
    _repository.setSource(source);
    _githubService.setSource(source);
  }

  /// [JA] データ取得元（X / Instagram）を完全に独立した状態で切り替える
  /// 切替先の Gist ID が存在しロード完了した場合は true、未設定で入力ダイアログが必要な場合は false を返す
  Future<bool> switchSource(DataSource newSource) async {
    if (_currentSource == newSource && _status == GalleryStatus.authenticated) {
      return true;
    }

    _applySource(newSource);
    await _repository.saveSelectedDataSource(newSource);

    // 切替前のプラットフォーム状態をメモリ上から完全にクリア
    _items = [];
    _userName = '';
    _userGists = {};
    _userPriorities = {};
    _userGistEntries = {};
    _favoriteUsers = {};
    _manuallyAddedFavorites = {};
    _followingUsers = {};
    _lastAutoUnfavoritedExcludedCount = 0;
    _selectedIds.clear();
    _recentlyModifiedChildGists.clear();
    _errorMessage = '';

    final savedId = await _repository.getSavedGistId();
    final targetId = (savedId != null && savedId.isNotEmpty)
        ? savedId
        : defaultMasterGistId;

    if (targetId.isNotEmpty) {
      await loadGallery(targetId);
      return true;
    }

    _status = GalleryStatus.initial;
    notifyListeners();
    return false;
  }

  void _setError(String message) {
    _errorMessage = message;
    notifyListeners();
  }

  // --- アクション ---

  /// 初期ロード：URLパラメータ → SharedPreferences → null（ダイアログ必要）
  Future<bool> handleInitialLoad() async {
    await loadMainGridColumnCount();
    await loadAccountGridColumnCount();
    await loadRowHeightMode();
    await loadRandomViewMode();
    await loadRandomDateFilter();
    await loadHiddenGalleryTabs();
    await loadAllowMobileWithoutPrompt();

    // 0. 取得元プラットフォームの復元（URLパラメータ ?source=instagram 優先）
    final urlSource = Uri.base.queryParameters['source'];
    final initialSource = (urlSource != null && urlSource.isNotEmpty)
        ? DataSourceX.fromKey(urlSource)
        : await _repository.loadSelectedDataSource();
    _applySource(initialSource);

    // 1. URLパラメータ
    final String? urlId = Uri.base.queryParameters['id'];
    if (urlId != null && urlId.isNotEmpty) {
      debugPrint("URL parameter 'id' found: $urlId");
      await loadGallery(urlId);
      return true;
    }

    // 2. 保存済みID
    final savedId = await _repository.getSavedGistId();
    if (savedId != null && savedId.isNotEmpty) {
      debugPrint("Saved ID found in SharedPreferences: $savedId");
      await loadGallery(savedId);
      return true;
    }

    // 3. IDが見つからない → UIでダイアログ表示が必要
    return false;
  }

  /// 保存済み Gist ID でマスターギャラリーを再読み込み（キャッシュを強制破棄して最新取得）
  Future<void> reloadGallery() async {
    final savedId = await _repository.getSavedGistId();
    if (savedId == null || savedId.isEmpty) return;
    await _repository.clearCache();
    await loadGallery(savedId);
  }

  /// Gist IDでギャラリーデータをロード
  Future<void> loadGallery(String gistId) async {
    _status = GalleryStatus.loading;
    notifyListeners();

    try {
      // Web版は GitHub API (metadata) をスキップして直接 CDN fetch
      String? remoteUpdatedAt;
      if (!kIsWeb) {
        final meta = await _githubService.fetchGistMetadata(gistId);
        if (!(meta['exists'] as bool)) {
          throw Exception(AppLocalizations.current.invalidGistIdError);
        }
        remoteUpdatedAt = meta['updatedAt'] as String?;
      }

      final data = await _repository.fetchGalleryData(
        gistId,
        remoteUpdatedAt: remoteUpdatedAt,
      );
      await _repository.saveGistId(gistId);

      // MASTER_GIST_ID でロードした場合は管理者として自動認証
      if (gistId == defaultMasterGistId && defaultMasterGistId.isNotEmpty) {
        await _repository.setAdminAuthenticated(true);
      }

      _items = data.items;
      _userName = data.userName;
      _userGists = data.userGists;
      _userGistEntries = data.userGistEntries;
      _pendingCandidatePromotions = {};

      // ピン留めは SharedPreferences + favorites.json を正とする。
      // ローカル未保存の初回のみマスターGistの priority_updated_at > 0 を自動移行する。
      final hasLocalPins = await _repository.hasSavedUserPriorities();
      if (hasLocalPins) {
        final localPins = await _repository.loadUserPriorities();
        _userPriorities = _remapPrioritiesToCanonical(
          localPins,
          data.userGists.keys,
        );
      } else {
        _userPriorities = {
          for (final e in data.userPriorities.entries)
            if (e.value > 0) e.key: e.value,
        };
        await _repository.saveUserPriorities(_userPriorities);
      }

      _favoriteUsers = await _repository.loadFavoriteUsers();
      _manuallyAddedFavorites = await _repository.loadManuallyAddedFavorites();
      _followingUsers = _currentSource == DataSource.x
          ? await _repository.loadFollowingUsers()
          : {};
      _status = GalleryStatus.authenticated;
      _errorMessage = '';

      // 現在お気に入りになっているアカウントの candidate 属性を解除し、必要なら GIST を更新
      await cleanupCandidateFlagsForFavorites();
      if (_currentSource == DataSource.x) {
        await syncFollowingUsersFromGist();
      }
      if (_status == GalleryStatus.authenticated && _errorMessage.isNotEmpty) {
        _errorMessage = '';
      }
    } catch (e) {
      debugPrint("Load error: $e");
      _errorMessage = AppLocalizations.current.networkOrInvalidIdError;
      _status = GalleryStatus.error;
    }
    notifyListeners();
  }

  /// 大文字小文字を問わずユーザーのGist IDを取得
  String? getGistIdForUser(String username) {
    final id = _findEntryIgnoreCase(_userGists, username)?.value;
    return (id != null && id.isNotEmpty) ? id : null;
  }

  /// 大文字小文字を問わず登録されている正準アカウント名を取得
  String? getCanonicalUsername(String username) =>
      _findEntryIgnoreCase(_userGists, username)?.key;

  /// GitHub API 経由で子Gistの最新JSONを取得（CDNキャッシュ回避用、失敗時は null でフォールバック）
  Future<String?> _fetchFreshChildGistContent(String gistId) async {
    if (gistId.isEmpty || _githubService.token.isEmpty) return null;
    try {
      return await _githubService.fetchGistContent(gistId, 'data.json');
    } catch (e) {
      debugPrint('_fetchFreshChildGistContent fallback ($gistId): $e');
      return null;
    }
  }

  Future<GalleryData?>? _inFlightMasterRefresh;

  /// [JA] 最新の Master Gist データを取得する（同時呼び出しは1回に統合）
  /// [EN] Fetches latest Master Gist data, coalescing concurrent refresh calls
  Future<GalleryData?> _fetchLatestMasterData() async {
    final existing = _inFlightMasterRefresh;
    if (existing != null) return existing;

    final future = () async {
      try {
        var masterGistId = await _repository.getSavedGistId() ?? '';
        if (masterGistId.isEmpty) {
          masterGistId = defaultMasterGistId;
        }
        if (masterGistId.isEmpty) return null;

        final filename = _repository.lastGistFilename ?? 'data.json';
        String? apiJson;
        if (_githubService.token.isNotEmpty) {
          apiJson = await _githubService.fetchGistContent(
            masterGistId,
            filename,
          );
          if (apiJson == null && filename == 'data.json') {
            apiJson = await _githubService.fetchGistContent(
              masterGistId,
              'gallary_data.json',
            );
          }
        }
        if (apiJson != null && apiJson.isNotEmpty) {
          return _repository.parseGalleryDataJson(apiJson);
        }
        return await _repository.fetchGalleryData(masterGistId);
      } catch (e) {
        debugPrint('_fetchLatestMasterData failed: $e');
        return null;
      } finally {
        _inFlightMasterRefresh = null;
      }
    }();

    _inFlightMasterRefresh = future;
    return future;
  }

  /// [JA] 子Gistの自動移行等でキャッシュ済み gistId が古くなった場合、Master Gist から最新 gistId を再解決してメモリ上を更新する
  /// [EN] Re-resolves a user's gistId from Master Gist when the cached child Gist may be stale after migration
  Future<String?> _refreshUserGistIdFromMaster(String username) async {
    final refreshed = await _fetchLatestMasterData();
    if (refreshed == null) return null;

    final remoteEntryPair = _findEntryIgnoreCase(
      refreshed.userGistEntries,
      username,
    );
    if (remoteEntryPair == null || remoteEntryPair.value.gistId.isEmpty) {
      return null;
    }

    final existingKey =
        _findEntryIgnoreCase(_userGists, username)?.key ?? remoteEntryPair.key;
    final newGistId = remoteEntryPair.value.gistId;
    final oldGistId = _userGists[existingKey];
    if (oldGistId != newGistId) {
      _userGists = Map<String, String>.from(_userGists)
        ..[existingKey] = newGistId;
      _userGistEntries = Map<String, UserGistEntry>.from(_userGistEntries)
        ..[existingKey] = remoteEntryPair.value;
      notifyListeners();
    }
    return newGistId;
  }

  /// ユーザーの全ツイートを取得（Gist分割対応・移行時の自動再解決あり、大文字小文字不問、新しい順ソート）
  Future<List<TweetItem>> fetchUserItems(String username) async {
    final gistId = getGistIdForUser(username);
    final canonicalName = getCanonicalUsername(username) ?? username;
    List<TweetItem> items;
    if (gistId != null) {
      final freshJson = _recentlyModifiedChildGists.contains(gistId)
          ? await _fetchFreshChildGistContent(gistId)
          : null;
      if (freshJson != null && freshJson.isNotEmpty) {
        items = _repository.parseUserGistJson(freshJson, canonicalName);
      } else {
        items = await _repository.fetchUserGist(gistId, canonicalName);
      }

      // 共有Gist→単独Gistへの自動移行直後など、古い gistId を参照して0件になった場合は
      // Master Gist から最新の gistId を再取得し、変更があれば新Gistで自動リトライする
      if (items.isEmpty) {
        final refreshedGistId = await _refreshUserGistIdFromMaster(
          canonicalName,
        );
        if (refreshedGistId != null &&
            refreshedGistId.isNotEmpty &&
            refreshedGistId != gistId) {
          final retryFreshJson = await _fetchFreshChildGistContent(
            refreshedGistId,
          );
          if (retryFreshJson != null && retryFreshJson.isNotEmpty) {
            items = _repository.parseUserGistJson(
              retryFreshJson,
              canonicalName,
            );
          } else {
            items = await _repository.fetchUserGist(
              refreshedGistId,
              canonicalName,
            );
          }
        } else if (freshJson == null) {
          // 同一 Gist ID でも raw CDN 遅延で空になった場合に備え、API 経由で1回だけ再取得を試みる
          final apiFallbackJson = await _fetchFreshChildGistContent(gistId);
          if (apiFallbackJson != null && apiFallbackJson.isNotEmpty) {
            items = _repository.parseUserGistJson(
              apiFallbackJson,
              canonicalName,
            );
          }
        }
      }
    } else {
      // マスターデータからフィルタ（1件のみユーザー等）
      items = _items.where((item) {
        final extName = item.extractedUsername;
        return extName != null &&
            extName.toLowerCase() == username.toLowerCase();
      }).toList();
    }
    items.sort(compareTweetsByNewest);
    return items;
  }

  /// 管理者認証済みかどうか（Append 共通）
  Future<bool> isAdminAuthenticated() {
    return _repository.isAdminAuthenticated();
  }

  // --- Append アクション ---

  /// ユーザーをキューに追加する（ローカルクローラーが定期巡回して取得）
  Future<bool> queueUserForFetch(
    String username, {
    required int count,
    required bool stopOnExisting,
    bool fromScratch = false,
    bool fetchAll = false,
  }) async {
    return _githubService.addUserToFetchQueue(
      username,
      count: count,
      stopOnExisting: stopOnExisting,
      fromScratch: fromScratch,
      fetchAll: fetchAll,
    );
  }

  /// [JA] 期限切れ署名付きメディア URL の更新ジョブをフェッチキューへ登録する（Instagram / TikTok）
  /// [EN] Queues expired signed media URL refresh jobs for the given accounts
  Future<bool> queueUsersForUrlRefresh(List<String> usernames) async {
    if (!_currentSource.supportsUrlRefresh || usernames.isEmpty) {
      return false;
    }
    return _githubService.addUsersToRefreshQueue(usernames);
  }

  // --- 選択・削除アクション ---

  void toggleSelection(String id) {
    if (_selectedIds.contains(id)) {
      _selectedIds.remove(id);
    } else {
      _selectedIds.add(id);
    }
    notifyListeners();
  }

  void clearSelection() {
    _selectedIds.clear();
    notifyListeners();
  }

  /// [JA] 指定した投稿 ID 群を一括選択する
  /// [EN] Selects all specified post IDs at once
  void selectAll(Iterable<String> ids) {
    final validIds = ids.where((id) => id.isNotEmpty);
    if (validIds.isEmpty) return;
    _selectedIds.addAll(validIds);
    notifyListeners();
  }

  Future<bool> checkUserExistsOnX(String username) =>
      _repository.checkUserExistsOnX(username);

  // --- お気に入り Gist 保存・読込 ---

  /// お気に入りを Gist に保存する。保存済みGistがあれば更新、なければ新規作成。
  /// リモートの auto_unfavorited_users に含まれるアカウントはデフォルトで上書きせず除外し、
  /// アプリ側ローカル状態からも同期解除する（手動で再お気に入り ON したアカウントは復活を許可）。
  /// 成功時は Gist ID を返す。失敗時は null。
  Future<String?> saveFavoritesToGist() async {
    _lastAutoUnfavoritedExcludedCount = 0;
    String? gistId = await loadFavoritesGistId();

    if (gistId != null && gistId.isNotEmpty) {
      // リモート favorites.json の auto_unfavorited_users を事前確認
      final List<String> remoteAutoUnfavorited = [];
      try {
        final remoteContent = await _githubService.fetchGistContent(
          gistId,
          'favorites.json',
        );
        if (remoteContent != null && remoteContent.isNotEmpty) {
          final remoteJson = jsonDecode(remoteContent);
          if (remoteJson is Map<String, dynamic> &&
              remoteJson['auto_unfavorited_users'] is List) {
            for (final raw in remoteJson['auto_unfavorited_users'] as List) {
              final cleaned = raw.toString().trim().replaceFirst(
                RegExp(r'^@+'),
                '',
              );
              if (cleaned.isNotEmpty) {
                remoteAutoUnfavorited.add(cleaned);
              }
            }
          }
        }
      } catch (e) {
        debugPrint('saveFavoritesToGist: failed to read remote favorites: $e');
      }

      final remoteAutoLower = remoteAutoUnfavorited
          .map((u) => u.toLowerCase())
          .toSet();
      final manualLower = _manuallyAddedFavorites
          .map((u) => u.toLowerCase())
          .toSet();

      final Set<String> mergedFavorites = {};
      var excludedCount = 0;
      for (final user in _favoriteUsers) {
        final lower = user.toLowerCase();
        if (remoteAutoLower.contains(lower) && !manualLower.contains(lower)) {
          excludedCount++;
          continue;
        }
        mergedFavorites.add(user);
      }

      // 手動で再お気に入り ON にされたアカウントのみ auto_unfavorited_users から解除し、
      // それ以外は複数端末保護のため Gist 側に保持する
      final mergedLower = mergedFavorites.map((u) => u.toLowerCase()).toSet();
      final remainingAutoUnfavorited = remoteAutoUnfavorited
          .where((u) {
            final lower = u.toLowerCase();
            return !(manualLower.contains(lower) && mergedLower.contains(lower));
          })
          .toList();

      final payload = <String, dynamic>{
        'favorite_users': mergedFavorites.toList(),
        'pinned_users': pinnedUsers,
        if (remainingAutoUnfavorited.isNotEmpty)
          'auto_unfavorited_users': remainingAutoUnfavorited,
      };

      final success = await _githubService.updateGistFile(
        gistId: gistId,
        filename: 'favorites.json',
        content: jsonEncode(payload),
      );
      if (success) {
        await _repository.saveFavoritesGistId(gistId);
        if (excludedCount > 0) {
          _favoriteUsers = mergedFavorites;
          await _repository.saveFavoriteUsers(_favoriteUsers);
          _lastAutoUnfavoritedExcludedCount = excludedCount;
          notifyListeners();
        }
        if (_manuallyAddedFavorites.isNotEmpty) {
          _manuallyAddedFavorites = {};
          await _repository.saveManuallyAddedFavorites(const {});
        }
        await _flushPendingCandidateMasterUpdate();
        _errorMessage = '';
        return gistId;
      }
    } else {
      final content = jsonEncode({
        'favorite_users': _favoriteUsers.toList(),
        'pinned_users': pinnedUsers,
      });
      gistId = await _githubService.createGist(
        filename: 'favorites.json',
        content: content,
        description: 'PostGallery Favorites',
      );
      if (gistId != null) {
        await _repository.saveFavoritesGistId(gistId);
        if (_manuallyAddedFavorites.isNotEmpty) {
          _manuallyAddedFavorites = {};
          await _repository.saveManuallyAddedFavorites(const {});
        }
        await _flushPendingCandidateMasterUpdate();
        _errorMessage = '';
        return gistId;
      }
    }

    _errorMessage = _githubService.lastErrorMessage.isNotEmpty
        ? _githubService.lastErrorMessage
        : AppLocalizations.current.saveFailed;
    return null;
  }

  /// Gist IDを指定してお気に入りを読み込み、ローカルの SharedPreferences に上書きする
  Future<bool> loadFavoritesFromGist(String gistId) async {
    try {
      final content = await _githubService.fetchGistContent(
        gistId,
        'favorites.json',
      );
      if (content == null) return false;
      final data = jsonDecode(content) as Map<String, dynamic>;
      final users = (data['favorite_users'] as List? ?? [])
          .cast<String>()
          .toSet();
      _favoriteUsers = users;
      _manuallyAddedFavorites = {};
      await _repository.saveFavoriteUsers(users);
      await _repository.saveManuallyAddedFavorites(const {});

      // favorites.json に pinned_users が含まれている場合はピン留め状態も同期復元する
      // （未対応の旧 favorites.json 読み込み時は既存のローカルピン留めを保持）
      if (data.containsKey('pinned_users') && data['pinned_users'] is List) {
        final rawPinned = (data['pinned_users'] as List)
            .map((e) => e.toString().trim().replaceFirst(RegExp(r'^@+'), ''))
            .where((u) => u.isNotEmpty);
        final nextPriorities = <String, int>{};
        final seenLower = <String>{};
        for (final u in rawPinned) {
          final lower = u.toLowerCase();
          if (seenLower.add(lower)) {
            final canonical = getCanonicalUsername(u) ?? u;
            nextPriorities[canonical] = 1;
          }
        }
        _userPriorities = nextPriorities;
        await _repository.saveUserPriorities(_userPriorities);
      }

      await _repository.saveFavoritesGistId(gistId);
      await cleanupCandidateFlagsForFavorites();
      if (_currentSource == DataSource.x) {
        await syncFollowingUsersFromGist(gistId: gistId);
      }
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('loadFavoritesFromGist error: $e');
      return false;
    }
  }

  /// [JA] FAVORITE_GIST_ID 内の following.json を読み込み、X フォロー中アカウント一覧を同期する
  ///      ファイル未作成・ネットワークエラー時は既存のローカルキャッシュを保持して安全に終了する
  /// [EN] Syncs X following usernames from `following.json` inside FAVORITE_GIST_ID
  Future<bool> syncFollowingUsersFromGist({String? gistId}) async {
    if (_currentSource != DataSource.x) return false;
    try {
      final targetGistId = (gistId != null && gistId.trim().isNotEmpty)
          ? gistId.trim()
          : (await loadFavoritesGistId())?.trim() ?? '';
      if (targetGistId.isEmpty) return false;

      final content = await _githubService.fetchGistContent(
        targetGistId,
        'following.json',
      );
      if (content == null || content.isEmpty) return false;
      final decoded = jsonDecode(content);
      if (decoded is! Map<String, dynamic>) return false;
      final rawList = decoded['following_users'];
      if (rawList is! List) return false;

      final next = rawList
          .map((e) => e.toString().trim().replaceFirst(RegExp(r'^@+'), '').toLowerCase())
          .where((u) => u.isNotEmpty)
          .toSet();
      if (!setEquals(_followingUsers, next)) {
        _followingUsers = next;
        notifyListeners();
      }
      await _repository.saveFollowingUsers(next);
      return true;
    } catch (e) {
      debugPrint('syncFollowingUsersFromGist error: $e');
      return false;
    }
  }

  /// [JA] お気に入り保存・読込先の Gist ID を取得する。
  ///      .env / --dart-define でプラットフォーム別の FAVORITE_GIST_ID が設定されていれば
  ///      クローラーと同期ズレしないようそれを優先し、未設定時は SharedPreferences 保存値を使う。
  /// [EN] Resolves the favorites Gist ID, preferring the platform env value so the app stays
  ///      in sync with the crawler, falling back to SharedPreferences.
  Future<String?> loadFavoritesGistId() async {
    final envId = favoriteGistId.trim();
    if (envId.isNotEmpty) return envId;
    return _repository.loadFavoritesGistId();
  }

  /// [JA] 現在お気に入り登録されているアカウントの candidate 属性を解除し、必要ならマスターGistを更新する
  /// [EN] Removes candidate flag from all currently favorited users and persists to master Gist
  Future<bool> cleanupCandidateFlagsForFavorites() async {
    if (_favoriteUsers.isEmpty || _userGistEntries.isEmpty) {
      return false;
    }

    final lowerFavs = _favoriteUsers.map((u) => u.toLowerCase()).toSet();
    final clearedUsers = <String>{};
    final updatedEntries = Map<String, UserGistEntry>.from(_userGistEntries);

    for (final entry in _userGistEntries.entries) {
      if (entry.value.isCandidate && lowerFavs.contains(entry.key.toLowerCase())) {
        updatedEntries[entry.key] = entry.value.copyWith(isCandidate: false);
        clearedUsers.add(entry.key);
      }
    }

    if (clearedUsers.isNotEmpty) {
      _userGistEntries = updatedEntries;
      try {
        return await _saveMasterGist(touchedUsers: clearedUsers);
      } catch (e) {
        debugPrint('cleanupCandidateFlagsForFavorites save error: $e');
        return false;
      }
    }
    return false;
  }

  /// [JA] お気に入りタップで保留されていた Candidate 解除を Master Gist へ一括反映する
  /// [EN] Flushes deferred Candidate->Favorite promotions to Master Gist in a single batch
  Future<void> _flushPendingCandidateMasterUpdate() async {
    if (_pendingCandidatePromotions.isEmpty) return;
    final pending = Set<String>.from(_pendingCandidatePromotions);
    try {
      final saved = await _saveMasterGist(touchedUsers: pending);
      if (saved) {
        _pendingCandidatePromotions = Set<String>.from(
          _pendingCandidatePromotions,
        )..removeAll(pending);
      }
    } catch (e) {
      debugPrint('_flushPendingCandidateMasterUpdate save master gist error: $e');
    }
  }

  Future<void> toggleFavorite(String username) async {
    final isAdding = !_favoriteUsers.contains(username);
    final lower = username.toLowerCase();
    if (!isAdding) {
      _favoriteUsers = {..._favoriteUsers}..remove(username);
      _manuallyAddedFavorites = {..._manuallyAddedFavorites}..remove(lower);
    } else {
      _favoriteUsers = {..._favoriteUsers, username};
      _manuallyAddedFavorites = {..._manuallyAddedFavorites, lower};
    }
    await _repository.saveFavoriteUsers(_favoriteUsers);
    await _repository.saveManuallyAddedFavorites(_manuallyAddedFavorites);

    // Candidateからお気に入りに移動した場合はメモリ上のcandidate属性を即座に外し、
    // Master Gistへの反映はUploadボタン押下時（saveFavoritesToGist）にまとめて行う
    if (isAdding && isCandidate(username)) {
      final updatedEntries = Map<String, UserGistEntry>.from(_userGistEntries);
      final updatedUserGists = Map<String, String>.from(_userGists);
      bool found = false;

      for (final entry in _userGistEntries.entries) {
        if (entry.key.toLowerCase() == lower) {
          updatedEntries[entry.key] = entry.value.copyWith(isCandidate: false);
          found = true;
        }
      }

      if (!found) {
        final canonical = getCanonicalUsername(username) ?? username;
        updatedEntries[canonical] = UserGistEntry(
          gistId: _userGists[canonical] ?? '',
          priorityUpdatedAt: _userPriorities[canonical] ?? 0,
          isCandidate: false,
        );
        if (!updatedUserGists.containsKey(canonical)) {
          updatedUserGists[canonical] = '';
        }
      }

      _userGistEntries = updatedEntries;
      _userGists = updatedUserGists;
      _pendingCandidatePromotions = {..._pendingCandidatePromotions, lower};
    }

    notifyListeners();
  }

  /// Gistから指定ID群を削除する共通ヘルパー
  Future<int?> _deleteItemsFromGist({
    required String gistId,
    required List<TweetItem> currentItems,
    required Set<String> targetIds,
    required Future<String> Function() buildJson,
    bool clearSelection = false,
  }) async {
    final remainingCount = currentItems
        .where((item) => !targetIds.contains(item.id))
        .length;
    try {
      final jsonStr = await buildJson();
      final success = await _githubService.updateGistFile(
        gistId: gistId,
        filename: 'data.json',
        content: jsonStr,
      );
      if (success) {
        if (clearSelection) {
          _selectedIds.clear();
        } else {
          _selectedIds.removeAll(targetIds);
        }
        notifyListeners();
        return remainingCount;
      } else {
        _setError(_githubService.lastErrorMessage.isNotEmpty
            ? _githubService.lastErrorMessage
            : AppLocalizations.current.gistUpdateFailed(null));
        return null;
      }
    } catch (e) {
      debugPrint('_deleteItemsFromGist error: $e');
      _setError(AppLocalizations.current.gistUpdateFailed(e.toString()));
      return null;
    }
  }

  /// [JA] 指定ID群をユーザーGist（バッチ形式）から削除して更新する
  /// [EN] Deletes specified item IDs from a user's batch Gist and syncs Master Gist thumbnail if needed
  Future<int?> deleteItemsFromUserGist({
    required String gistId,
    required String username,
    required List<TweetItem> currentItems,
    required Set<String> targetIds,
    bool clearSelection = false,
  }) async {
    final deletedIds = Set<String>.from(targetIds);
    final remainingItems = currentItems
        .where((item) => !deletedIds.contains(item.id))
        .toList()
      ..sort(compareTweetsByNewest);

    final remainingCount = await _deleteItemsFromGist(
      gistId: gistId,
      currentItems: currentItems,
      targetIds: deletedIds,
      clearSelection: clearSelection,
      buildJson: () async {
        final freshJson = await _fetchFreshChildGistContent(gistId);
        if (freshJson != null && freshJson.isNotEmpty) {
          return _repository.buildUserBatchGistJsonFromRaw(
            freshJson,
            username,
            remainingItems,
            deletedIds: deletedIds,
          );
        }
        return _repository.buildUserBatchGistJson(
          gistId,
          username,
          remainingItems,
          deletedIds: deletedIds,
        );
      },
    );

    if (remainingCount != null) {
      _recentlyModifiedChildGists.add(gistId);
      _repository.invalidateUserGistCache(gistId);

      // Master Gist の代表サムネイルが削除対象に含まれていた場合（または最新投稿日時が変わった場合）、
      // ピン留めメディア投稿を優先しつつ最新投稿の createdAt を維持した代表アイテムへ差し替え
      if (remainingItems.isNotEmpty) {
        final lower = username.toLowerCase();
        final currentMasterItem = _items
            .where((item) => item.extractedUsername?.toLowerCase() == lower)
            .firstOrNull;
        final canonical = getCanonicalUsername(username) ?? username;
        final latestRemaining = remainingItems.first;
        final pinnedThumb = remainingItems
            .where((i) => i.isPinned && i.thumbnailUrl.isNotEmpty)
            .firstOrNull;
        final thumbSource = pinnedThumb ??
            remainingItems.firstWhere(
              (i) => i.thumbnailUrl.isNotEmpty,
              orElse: () => latestRemaining,
            );
        final nextThumb = thumbSource.copyWith(
          username: canonical,
          createdAt: latestRemaining.createdAt,
        );
        final masterThumbChanged = currentMasterItem != null &&
            (deletedIds.contains(currentMasterItem.id) ||
                currentMasterItem.id != nextThumb.id ||
                currentMasterItem.createdAt != nextThumb.createdAt);

        // 削除後に該当カテゴリの投稿が 0 件になった場合、Master Gist の cats / cat_thumbs も同期する
        bool masterCatsChanged = false;
        final existingEntryPair = _findEntryIgnoreCase(_userGistEntries, canonical);
        if (existingEntryPair != null && existingEntryPair.value.categories.isNotEmpty) {
          final entry = existingEntryPair.value;
          final remainingByCat = <String, List<TweetItem>>{};
          for (final item in remainingItems) {
            final cat = item.category;
            if (cat != null && cat.isNotEmpty) {
              remainingByCat.putIfAbsent(cat, () => []).add(item);
            }
          }
          final nextCats = entry.categories
              .where((cat) => (remainingByCat[cat]?.isNotEmpty ?? false))
              .toList();
          final nextCatThumbs = <String, String>{};
          for (final cat in nextCats) {
            final remainingMediaUrls = remainingByCat[cat]!
                .expand((i) => i.mediaUrls)
                .toSet();
            final oldThumb = entry.categoryThumbs[cat];
            if (oldThumb != null && remainingMediaUrls.contains(oldThumb)) {
              nextCatThumbs[cat] = oldThumb;
            } else {
              final replacement = remainingByCat[cat]!
                  .where((i) => i.mediaUrls.isNotEmpty)
                  .firstOrNull;
              if (replacement != null) {
                nextCatThumbs[cat] = replacement.mediaUrls.first;
              }
            }
          }
          if (!listEquals(entry.categories, nextCats) ||
              !mapEquals(entry.categoryThumbs, nextCatThumbs)) {
            _userGistEntries = Map<String, UserGistEntry>.from(_userGistEntries)
              ..[existingEntryPair.key] = entry.copyWith(
                categories: nextCats,
                categoryThumbs: nextCatThumbs,
              );
            masterCatsChanged = true;
          }
        }

        if (masterThumbChanged || masterCatsChanged) {
          if (masterThumbChanged) {
            _items = _items
                .where((item) => item.extractedUsername?.toLowerCase() != lower)
                .toList()
              ..insert(0, nextThumb);
          }
          notifyListeners();
          await _saveMasterGist(
            touchedUsers: {username},
            updateThumbForTouched: masterThumbChanged,
            updateCatsForTouched: masterCatsChanged,
          );
        }
      }
    }

    return remainingCount;
  }

  /// ユーザーGist（バッチ形式）から選択中アイテムを削除して更新
  /// 代表サムネイル（1枚目等）が削除された場合は Master Gist の代表アイテムも最新へ同期する
  Future<int?> deleteSelectedFromUserGist(
    String gistId,
    String username,
    List<TweetItem> currentItems,
  ) =>
      deleteItemsFromUserGist(
        gistId: gistId,
        username: username,
        currentItems: currentItems,
        targetIds: Set<String>.from(_selectedIds),
        clearSelection: true,
      );

  /// [JA] 単一ポストをユーザーGistから削除する（残件0件時はマスターGistからもユーザーを除去）
  /// [EN] Deletes a single post from its user's Gist (removes user from Master Gist if 0 remain)
  Future<int?> deleteSingleTweetItem(
    TweetItem item, {
    String? username,
    String? gistId,
    List<TweetItem>? allUserItems,
  }) async {
    final rawUsername = username ?? item.extractedUsername;
    if (rawUsername == null || rawUsername.isEmpty) {
      _setError(AppLocalizations.current.deleteFailedGeneric);
      return null;
    }
    final canonical = getCanonicalUsername(rawUsername) ?? rawUsername;
    final targetGistId = (gistId != null && gistId.isNotEmpty)
        ? gistId
        : getGistIdForUser(canonical);
    if (targetGistId == null || targetGistId.isEmpty) {
      _setError(AppLocalizations.current.deleteFailedGeneric);
      return null;
    }

    final currentItems = allUserItems ?? await fetchUserItems(canonical);
    // ランダム表示等から一覧を再取得した場合、取得失敗（空配列）による誤全削除を防ぐ
    if (allUserItems == null && currentItems.isEmpty) {
      _setError(AppLocalizations.current.deleteFailedGeneric);
      return null;
    }

    final remainingCount = await deleteItemsFromUserGist(
      gistId: targetGistId,
      username: canonical,
      currentItems: currentItems,
      targetIds: {item.id},
    );
    if (remainingCount == 0) {
      await removeUserFromMaster(canonical);
    }
    return remainingCount;
  }

  /// ユーザーを完全に削除する（子Gistから除外 + キューから除外 + お気に入り解除 + マスターから除去）
  Future<bool> deleteUser(String username) async {
    try {
      final gistId = getGistIdForUser(username) ?? '';

      if (gistId.isNotEmpty) {
        try {
          final freshJson = await _fetchFreshChildGistContent(gistId);
          // 子Gist（マルチユーザー形式）から対象ユーザーのみを安全に除外
          final updatedBatchJson = (freshJson != null && freshJson.isNotEmpty)
              ? _repository.buildUserBatchGistJsonFromRaw(
                  freshJson,
                  username,
                  const [],
                )
              : await _repository.buildUserBatchGistJson(
                  gistId,
                  username,
                  const [], // remainingItems が空のとき users.remove(username) が実行される
                );
          final updated = await _githubService.updateGistFile(
            gistId: gistId,
            filename: 'data.json',
            content: updatedBatchJson,
          );
          if (updated) {
            _recentlyModifiedChildGists.add(gistId);
            _repository.invalidateUserGistCache(gistId);
          }
        } catch (e) {
          debugPrint('deleteUser child gist update error: $e');
        }
      }

      // キュー（fetch_queue.json）からも削除してクローラーによる自動復活を防止
      try {
        await _githubService.removeUserFromFetchQueue(username);
      } catch (e) {
        debugPrint('deleteUser removeUserFromFetchQueue error: $e');
      }

      // お気に入りに入っていれば解除
      if (isFavorite(username)) {
        await toggleFavorite(username);
      }

      // マスターGistから除去して保存
      final success = await removeUserFromMaster(username);
      return success;
    } catch (e) {
      debugPrint('deleteUser error: $e');
      _errorMessage = e.toString();
      return false;
    }
  }

  /// [JA] マスターGistの最新状態を書き込み直前に再取得し、アプリ側で変更した差分だけをマージして保存する。
  ///      並列稼働中のクローラー・分類器が書き込んだ last_media_updated_at / cats / 新規候補アカウント / 最新サムネイルの巻き戻りを防ぐ。
  /// [EN] Re-fetches latest remote Master Gist before writing and merges only app-side diffs to prevent rolling back crawler/classifier updates.
  Future<bool> _saveMasterGist({
    Set<String> touchedUsers = const {},
    Set<String> removedUsers = const {},
    bool updateThumbForTouched = false,
    bool updateCatsForTouched = false,
  }) async {
    String masterGistId = defaultMasterGistId;
    if (masterGistId.isEmpty) {
      masterGistId = await _repository.getSavedGistId() ?? '';
    }
    if (masterGistId.isEmpty) {
      debugPrint('_saveMasterGist: masterGistId is empty, skipping update');
      _errorMessage = AppLocalizations.current.masterGistIdNotSet;
      return false;
    }

    try {
      final filename = _repository.lastGistFilename ?? 'data.json';
      var itemsToSave = _items;
      var userNameToSave = _userName;
      var userGistsToSave = _userGists;
      var userPrioritiesToSave = _userPriorities;
      var userGistEntriesToSave = _userGistEntries;
      var mergedWithRemote = false;

      if (touchedUsers.isNotEmpty || removedUsers.isNotEmpty) {
        try {
          // CDN キャッシュ（Fastly の 1〜5 分遅延）による古い状態の書き戻しを防ぐため、
          // GitHub REST API（commit SHA 固定 raw_url）から最新の Master Gist を優先取得する
          var apiJson = await _githubService.fetchGistContent(
            masterGistId,
            filename,
          );
          if (apiJson == null && filename == 'data.json') {
            apiJson = await _githubService.fetchGistContent(
              masterGistId,
              'gallary_data.json',
            );
          }
          final remote = (apiJson != null && apiJson.isNotEmpty)
              ? _repository.parseGalleryDataJson(apiJson)
              : await _repository.fetchGalleryData(masterGistId);
          if (remote.userGists.isNotEmpty || remote.items.isNotEmpty) {
            final mergedItems = List<TweetItem>.from(remote.items);
            final mergedUserGists = Map<String, String>.from(remote.userGists);
            final mergedEntries = Map<String, UserGistEntry>.from(
              remote.userGistEntries,
            );
            final mergedPriorities = Map<String, int>.from(
              remote.userPriorities,
            );

            // 1. 削除対象ユーザーを最新マスターから除去
            final removedLowers = removedUsers
                .map((u) => u.trim().toLowerCase())
                .where((u) => u.isNotEmpty)
                .toSet();
            if (removedLowers.isNotEmpty) {
              mergedUserGists.removeWhere(
                (k, _) => removedLowers.contains(k.toLowerCase()),
              );
              mergedEntries.removeWhere(
                (k, _) => removedLowers.contains(k.toLowerCase()),
              );
              mergedPriorities.removeWhere(
                (k, _) => removedLowers.contains(k.toLowerCase()),
              );
              mergedItems.removeWhere((item) {
                final u = item.extractedUsername?.toLowerCase();
                return u != null && removedLowers.contains(u);
              });
            }

            // 2. 変更対象ユーザーの差分だけを最新マスターへ安全マージ
            final touchedLowers = touchedUsers
                .map((u) => u.trim().toLowerCase())
                .where((u) => u.isNotEmpty && !removedLowers.contains(u))
                .toSet();
            for (final uLower in touchedLowers) {
              final localPair = _findEntryIgnoreCase(_userGistEntries, uLower);
              if (localPair != null) {
                final remotePair = _findEntryIgnoreCase(mergedEntries, uLower);
                final targetKey = remotePair?.key ?? localPair.key;
                final localEntry = localPair.value;
                final remoteEntry = remotePair?.value;

                final mergedEntry = remoteEntry == null
                    ? localEntry
                    : UserGistEntry(
                        gistId: remoteEntry.gistId.isNotEmpty
                            ? remoteEntry.gistId
                            : localEntry.gistId,
                        priorityUpdatedAt: remoteEntry.priorityUpdatedAt,
                        isCandidate: localEntry.isCandidate,
                        isUnavailable: localEntry.isUnavailable,
                        hasVideo: remoteEntry.hasVideo || localEntry.hasVideo,
                        lastMediaUpdatedAt:
                            remoteEntry.lastMediaUpdatedAt >=
                                    localEntry.lastMediaUpdatedAt
                                ? remoteEntry.lastMediaUpdatedAt
                                : localEntry.lastMediaUpdatedAt,
                        categories: updateCatsForTouched
                            ? localEntry.categories
                            : (remoteEntry.categories.isNotEmpty
                                ? remoteEntry.categories
                                : localEntry.categories),
                        categoryThumbs: updateCatsForTouched
                            ? localEntry.categoryThumbs
                            : (remoteEntry.categoryThumbs.isNotEmpty
                                ? remoteEntry.categoryThumbs
                                : localEntry.categoryThumbs),
                        mediaCount: updateThumbForTouched
                            ? localEntry.mediaCount
                            : (remoteEntry.lastMediaUpdatedAt >
                                    localEntry.lastMediaUpdatedAt
                                ? (remoteEntry.mediaCount ??
                                    localEntry.mediaCount)
                                : (localEntry.mediaCount ??
                                    remoteEntry.mediaCount)),
                        postCount: updateThumbForTouched
                            ? localEntry.postCount
                            : (remoteEntry.lastMediaUpdatedAt >
                                    localEntry.lastMediaUpdatedAt
                                ? (remoteEntry.postCount ??
                                    localEntry.postCount)
                                : (localEntry.postCount ??
                                    remoteEntry.postCount)),
                        xMediaCount:
                            remoteEntry.xMediaCount ?? localEntry.xMediaCount,
                        isFullFetched: remoteEntry.isFullFetched,
                        isFullClassified: remoteEntry.isFullClassified,
                      );

                mergedEntries[targetKey] = mergedEntry;
                mergedUserGists[targetKey] = mergedEntry.gistId;
                mergedPriorities[targetKey] = mergedEntry.priorityUpdatedAt;
              }

              if (updateThumbForTouched) {
                final localThumb = _items
                    .where((t) => t.extractedUsername?.toLowerCase() == uLower)
                    .firstOrNull;
                mergedItems.removeWhere(
                  (t) => t.extractedUsername?.toLowerCase() == uLower,
                );
                if (localThumb != null) {
                  mergedItems.insert(0, localThumb);
                }
              }
            }

            itemsToSave = mergedItems;
            userNameToSave = remote.userName.isNotEmpty
                ? remote.userName
                : _userName;
            userGistsToSave = mergedUserGists;
            userPrioritiesToSave = mergedPriorities;
            userGistEntriesToSave = mergedEntries;
            mergedWithRemote = true;
          }
        } catch (e) {
          debugPrint('_saveMasterGist remote re-fetch skipped (using local): $e');
        }
      }

      final jsonStr = _repository.buildMasterGistJson(
        itemsToSave,
        userName: userNameToSave,
        userGists: userGistsToSave,
        userPriorities: userPrioritiesToSave,
        userGistEntries: userGistEntriesToSave,
      );
      final success = await _githubService.updateGistFile(
        gistId: masterGistId,
        filename: filename,
        content: jsonStr,
      );
      if (success) {
        if (mergedWithRemote) {
          _items = itemsToSave;
          _userName = userNameToSave;
          _userGists = userGistsToSave;
          _userGistEntries = userGistEntriesToSave;
          notifyListeners();
        }
        await _repository.clearCache();
      } else {
        _errorMessage = _githubService.lastErrorMessage.isNotEmpty
            ? _githubService.lastErrorMessage
            : AppLocalizations.current.masterGistUpdateFailed(null);
      }
      return success;
    } catch (e) {
      debugPrint('_saveMasterGist error: $e');
      _errorMessage = e.toString();
      return false;
    }
  }

  /// [JA] アカウントがピン留め（トップ固定）されているかを判定
  /// [EN] Checks whether the account is pinned to the top
  bool isPinned(String username) =>
      (_findEntryIgnoreCase(_userPriorities, username)?.value ?? 0) > 0;

  /// [JA] ユーザーのピン留め状態をローカル SharedPreferences へ保存する共通処理
  ///      （マスターGistは書き換えず、favorites.json 経由で同期する）
  /// [EN] Shared helper to update a user's pin state locally in SharedPreferences
  Future<bool> _setUserPriority(String username, int newPriority) async {
    final canonical = getCanonicalUsername(username) ?? username;
    final lower = canonical.toLowerCase();
    _userPriorities = Map<String, int>.fromEntries(
      _userPriorities.entries.where((e) => e.key.toLowerCase() != lower),
    )..[canonical] = newPriority;

    await _repository.saveUserPriorities(_userPriorities);
    notifyListeners();
    return true;
  }

  /// [JA] ピン留めのトグル処理: ピン留め中なら解除（0にリセット）、未ピン留めなら最上位に固定
  /// [EN] Toggles pin state: resets to 0 if already pinned, or updates timestamp to now if unpinned
  Future<bool> togglePin(String username) async {
    final canonical = getCanonicalUsername(username) ?? username;
    final newPriority =
        isPinned(canonical) ? 0 : DateTime.now().millisecondsSinceEpoch;
    return _setUserPriority(canonical, newPriority);
  }

  /// [JA] ピン留め（最上位移動）時: 優先順位タイムスタンプを現在時刻に更新し、マスターGistに保存して一覧を更新
  /// [EN] Bumps user priority to now, saves to master Gist, and updates the list
  Future<bool> bumpUserPriority(String username) =>
      _setUserPriority(username, DateTime.now().millisecondsSinceEpoch);

  /// [JA] 新規アカウント登録時: priority_updated_at は未操作（0）としてマスターGistを更新
  /// [EN] Registers a new user with priority_updated_at defaulting to 0 (unpinned)
  Future<bool> registerUser(
    String username, {
    String gistId = '',
    bool isCandidate = false,
  }) async {
    _userGists = Map.from(_userGists)..[username] = gistId;
    _userPriorities = Map.from(_userPriorities)..[username] = 0;
    _userGistEntries = Map.from(_userGistEntries)..[username] = UserGistEntry(
      gistId: gistId,
      priorityUpdatedAt: 0,
      isCandidate: isCandidate,
    );
    await _repository.saveUserPriorities(_userPriorities);
    notifyListeners();
    return await _saveMasterGist(touchedUsers: {username});
  }

  /// [JA] 全ポスト削除後にマスターGistからユーザーを除去する
  /// [EN] Completely removes a user and their items from master Gist after all posts are deleted
  Future<bool> removeUserFromMaster(String username) async {
    final lower = username.toLowerCase();
    _userGists = Map.fromEntries(
      _userGists.entries.where((e) => e.key.toLowerCase() != lower),
    );
    _userPriorities = Map.fromEntries(
      _userPriorities.entries.where((e) => e.key.toLowerCase() != lower),
    );
    _userGistEntries = Map.fromEntries(
      _userGistEntries.entries.where((e) => e.key.toLowerCase() != lower),
    );
    _items = _items.where((item) {
      final u = item.extractedUsername?.toLowerCase();
      return u != lower;
    }).toList();
    await _repository.saveUserPriorities(_userPriorities);
    notifyListeners();
    return await _saveMasterGist(removedUsers: {username});
  }

  /// [JA] スクロール位置の保存・復元
  /// [EN] Saves and restores scroll index position
  Future<int?> getSavedScrollIndex() => _repository.getSavedScrollIndex();
  Future<void> saveScrollIndex(int index) => _repository.saveScrollIndex(index);
}
