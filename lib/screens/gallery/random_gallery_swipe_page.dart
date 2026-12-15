import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../l10n/app_localizations.dart';
import '../../models/data_source.dart';
import '../../models/random_date_filter.dart';
import '../../models/tweet_item.dart';
import '../../services/gallery_repository.dart';
import '../../utils/image_aspect_ratio_manager.dart';
import '../../viewmodels/gallery_viewmodel.dart';
import '../detail/detail_image_item.dart';
import 'components/dialog_helpers.dart';
import 'components/tweet_grid_view.dart';
import 'user_gallery_swipe_page.dart';

/// [JA] ランダムに選んだ投稿（すべて / 動画のみ）を左右スワイプで表示するページ
/// [EN] Page that displays randomly selected posts (all or videos only) via horizontal swipe
class RandomGallerySwipePage extends StatefulWidget {
  final List<String> usernames;
  final String title;
  final bool videosOnly;
  final String? categoryFilter;
  final List<TweetItem>? preloadedItems;
  final bool allowOpenUserGallery;
  final void Function(String deletedId, int remainingCount)? onItemDeleted;

  const RandomGallerySwipePage({
    super.key,
    required this.usernames,
    required this.title,
    this.videosOnly = false,
    this.categoryFilter,
    this.preloadedItems,
    this.allowOpenUserGallery = true,
    this.onItemDeleted,
  });

  @override
  State<RandomGallerySwipePage> createState() => _RandomGallerySwipePageState();
}

class _RandomGallerySwipePageState extends State<RandomGallerySwipePage> {
  static const int _verticalBatchSize = 5;
  static const int _maxRandomFetchAttempts = 30;

  late final PageController _pageController;
  late final ScrollController _verticalScrollController;
  final List<TweetItem> _historyItems = [];
  final Set<String> _shownItemKeys = {};
  final Set<String> _emptyUsers = {};
  final Set<String> _brokenImageUrls = {};
  final ValueNotifier<bool> _firstVideoMutedNotifier = ValueNotifier<bool>(true);
  List<TweetItem>? _preloadedPool;
  int _historyIndex = 0;
  int _deleteGeneration = 0;
  bool _isZoomed = false;
  bool _initialized = false;
  bool _initError = false;
  bool _isLoadingNext = false;
  bool _isLoadingBatch = false;
  bool _isExhausted = false;

  @override
  void initState() {
    super.initState();
    _pageController = PageController();
    _verticalScrollController = ScrollController()
      ..addListener(_onVerticalScroll);
    _preloadedPool = widget.preloadedItems != null
        ? List<TweetItem>.from(widget.preloadedItems!)
        : null;
    // preloadedItems がある場合は同期的に precacheImage(..., context) へ到達するため、
    // initState 完了後（初回フレーム後）に初期化を開始する
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _initRandomGallery();
    });
  }

  @override
  void dispose() {
    _verticalScrollController.removeListener(_onVerticalScroll);
    _verticalScrollController.dispose();
    _pageController.dispose();
    _firstVideoMutedNotifier.dispose();
    super.dispose();
  }

  List<TweetItem> _filterEligibleItems(
    List<TweetItem> items,
    RandomDateFilter dateFilter,
  ) {
    final catFilter = widget.categoryFilter;
    final Iterable<TweetItem> categoryFiltered =
        (catFilter != null && catFilter.isNotEmpty)
        ? items.where((item) => item.category == catFilter)
        : items;
    final Iterable<TweetItem> mediaFiltered = widget.videosOnly
        ? categoryFiltered.where((item) => item.isVideo && item.videoUrl != null)
        : categoryFiltered.where((item) => item.mediaUrls.isNotEmpty);
    if (!dateFilter.isActive) return mediaFiltered.toList();
    return mediaFiltered.where(dateFilter.matchesTweet).toList();
  }

  /// [JA] 同一ポスト重複抑止用の一意キーを生成する
  /// [EN] Builds a stable deduplication key for a post
  String _itemKey(TweetItem item) {
    if (item.id.isNotEmpty) return item.id;
    if (item.postUrl != null && item.postUrl!.isNotEmpty) return item.postUrl!;
    if (item.mediaUrls.isNotEmpty) return item.mediaUrls.first;
    return '${item.createdAt}_${item.fullText.hashCode}';
  }

  /// [JA] 未表示の候補プールから重複なくランダムに1件選出し、残余有無を返す
  /// [EN] Picks one unseen item at random and returns whether unseen items remain
  ({TweetItem item, bool hasMoreUnseen})? _pickUnseenRandomItem(
    List<TweetItem> pool,
    math.Random random,
  ) {
    final unseenByKey = <String, TweetItem>{};
    for (final item in pool) {
      final key = _itemKey(item);
      if (!_shownItemKeys.contains(key)) {
        unseenByKey.putIfAbsent(key, () => item);
      }
    }
    if (unseenByKey.isEmpty) return null;
    final unseenList = unseenByKey.values.toList(growable: false);
    final picked = unseenList[random.nextInt(unseenList.length)];
    return (item: picked, hasMoreUnseen: unseenList.length > 1);
  }

  List<String> _resolveCandidateUsernames(GalleryViewModel vm) {
    final dateFilter = vm.randomDateFilter;
    Map<String, TweetItem>? latestMasterItemByUser;
    if (dateFilter.isActive) {
      latestMasterItemByUser = {};
      for (final item in vm.items) {
        final u = item.extractedUsername?.toLowerCase();
        if (u != null && !latestMasterItemByUser.containsKey(u)) {
          latestMasterItemByUser[u] = item;
        }
      }
    }

    final available = widget.usernames.where((u) {
      final lower = u.toLowerCase();
      if (_emptyUsers.contains(lower)) return false;
      if (latestMasterItemByUser != null) {
        final latestMaster = latestMasterItemByUser[lower];
        if (latestMaster != null &&
            !dateFilter.mightAccountHaveMatchingPost(latestMaster)) {
          return false;
        }
      }
      return true;
    }).toList();
    if (available.isEmpty) return [];
    if (!widget.videosOnly) return available;

    // 動画限定時は hasVideo=true または代表アイテムが動画のアカウントを優先して無駄なフェッチを減らす
    final videoUsersFromMaster = vm.items
        .where((item) => item.isVideo && item.extractedUsername != null)
        .map((item) => item.extractedUsername!.toLowerCase())
        .toSet();
    bool isKnownVideoUser(String u) {
      final lower = u.toLowerCase();
      if (videoUsersFromMaster.contains(lower)) return true;
      final entry = vm.userGistEntries[u];
      if (entry != null) return entry.hasVideo;
      for (final e in vm.userGistEntries.entries) {
        if (e.key.toLowerCase() == lower) return e.value.hasVideo;
      }
      return false;
    }

    final hasKnownVideoUsers = widget.usernames.any(isKnownVideoUser);
    if (hasKnownVideoUsers) {
      // hasVideo メタデータが存在する場合は動画ありアカウントのみを候補とし、
      // 消化後に動画なしアカウントへ無駄フェッチしないようにする
      return available.where(isKnownVideoUser).toList();
    }

    return available;
  }

  Future<void> _initRandomGallery() async {
    if (widget.preloadedItems == null && widget.usernames.isEmpty) {
      if (mounted) {
        setState(() {
          _initError = true;
          _initialized = true;
        });
      }
      return;
    }

    // 最初のアイテムをロード
    await _loadNextRandomItem();
    if (_historyItems.isEmpty) {
      if (mounted) {
        setState(() {
          _initError = true;
          _initialized = true;
        });
      }
      return;
    }

    if (mounted) {
      setState(() {
        _initialized = true;
      });
    }

    if (!mounted) return;
    final isVertical = context.read<GalleryViewModel>().isRandomVerticalScroll;
    if (isVertical) {
      final remaining = _verticalBatchSize - _historyItems.length;
      if (remaining > 0) {
        _loadVerticalBatch(remaining);
      }
    } else {
      // 2枚目のアイテムをバックグラウンドでロード
      _checkAndLoadMore();
    }
  }

  /// [JA] 動画ポストで動画本体またはサムネイル URL が既知リンク切れか判定する
  /// [EN] Returns true if a video post's video or thumbnail URL is known broken
  bool _isVideoMediaKnownBroken(TweetItem item) {
    if (item.videoUrls.any(_brokenImageUrls.contains)) return true;
    final thumb = item.thumbnailUrl;
    if (thumb.isNotEmpty && _brokenImageUrls.contains(thumb)) return true;
    final videoThumb = item.videoThumbnailUrl;
    if (videoThumb != null &&
        videoThumb.isNotEmpty &&
        _brokenImageUrls.contains(videoThumb)) {
      return true;
    }
    if (item.mediaUrls.isNotEmpty) {
      final firstRaw = item.mediaUrls.first;
      final firstOrig = item.origUrls.isNotEmpty ? item.origUrls.first : firstRaw;
      if (_brokenImageUrls.contains(firstRaw) ||
          _brokenImageUrls.contains(firstOrig)) {
        return true;
      }
    }
    return false;
  }

  /// [JA] 既知のリンク切れメディアURLを投稿から除外する（全メディア切れ・動画リンク切れなら null）
  /// [EN] Strips known-broken media URLs from a post (returns null if video or all images are broken)
  TweetItem? _stripKnownBrokenUrls(TweetItem item) {
    if (item.isVideo) {
      return _isVideoMediaKnownBroken(item) ? null : item;
    }
    final rawUrls = item.mediaUrls;
    final origUrls = item.origUrls;
    if (rawUrls.isEmpty) return null;

    final validRawUrls = <String>[];
    for (int i = 0; i < rawUrls.length; i++) {
      final raw = rawUrls[i];
      final orig = i < origUrls.length ? origUrls[i] : raw;
      if (!_brokenImageUrls.contains(raw) && !_brokenImageUrls.contains(orig)) {
        validRawUrls.add(raw);
      }
    }
    if (validRawUrls.isEmpty) return null;
    if (validRawUrls.length == rawUrls.length) return item;
    return item.copyWith(mediaUrls: validRawUrls);
  }

  /// [JA] 投稿内の静止画／動画サムネイルを非同期プリキャッシュし、リンク切れ検知時は即座に除外・再抽選する
  /// [EN] Precaches images/video thumbnails asynchronously and removes/replaces on load error
  void _precacheAndWatchItemImages(TweetItem item) {
    if (!mounted) return;
    final itemKey = _itemKey(item);
    if (item.isVideo) {
      final thumb = item.thumbnailUrl;
      if (thumb.isNotEmpty) {
        precacheImage(
          NetworkImage(thumb),
          context,
          onError: (_, _) {
            if (mounted) {
              _handleBrokenImageUrl(itemKey, thumb);
            }
          },
        );
      }
      return;
    }
    for (final origUrl in item.origUrls) {
      if (origUrl.isEmpty) continue;
      precacheImage(
        NetworkImage(origUrl),
        context,
        onError: (_, _) {
          if (mounted) {
            _handleBrokenImageUrl(itemKey, origUrl);
          }
        },
      );
    }
  }

  /// [JA] 動画ポストで動画本体または代表サムネイルがリンク切れかを判定する
  /// [EN] Returns true if the failed URL belongs to the video itself or its thumbnail
  bool _isVideoPrimaryMediaUrl(TweetItem item, String failedUrl) {
    if (item.videoUrls.contains(failedUrl)) return true;
    if (item.thumbnailUrl.isNotEmpty && failedUrl == item.thumbnailUrl) {
      return true;
    }
    if (item.videoThumbnailUrl != null &&
        item.videoThumbnailUrl!.isNotEmpty &&
        failedUrl == item.videoThumbnailUrl) {
      return true;
    }
    if (failedUrl.contains('video_thumb')) return true;
    if (item.mediaUrls.isNotEmpty) {
      final firstRaw = item.mediaUrls.first;
      final firstOrig = item.origUrls.isNotEmpty ? item.origUrls.first : firstRaw;
      if (failedUrl == firstRaw || failedUrl == firstOrig) {
        return true;
      }
    }
    return false;
  }

  /// [JA] 画像・動画読み込み失敗時にリンク切れメディア（または投稿自体）をランダム表示一覧から除外し、必要なら補充する
  /// [EN] Removes a broken image/video (or entire post if none remain) from Random Gallery and backfills
  void _handleBrokenImageUrl(String itemKey, String failedUrl) {
    if (!mounted || failedUrl.isEmpty) return;
    _brokenImageUrls.add(failedUrl);

    final index = _historyItems.indexWhere((e) => _itemKey(e) == itemKey);
    if (index < 0) return;

    final item = _historyItems[index];
    bool removeWholePost = false;

    if (item.isVideo) {
      if (_isVideoPrimaryMediaUrl(item, failedUrl)) {
        if (item.thumbnailUrl.isNotEmpty) {
          _brokenImageUrls.add(item.thumbnailUrl);
        }
        for (final v in item.videoUrls) {
          if (v.isNotEmpty) _brokenImageUrls.add(v);
        }
        removeWholePost = true;
      } else {
        // 混在メディアで添付静止画のみリンク切れの場合は該当画像だけ除外
        final rawUrls = item.mediaUrls;
        final origUrls = item.origUrls;
        final remainingRawUrls = <String>[];
        for (int i = 0; i < rawUrls.length; i++) {
          final raw = rawUrls[i];
          final orig = i < origUrls.length ? origUrls[i] : raw;
          if (raw == failedUrl ||
              orig == failedUrl ||
              _brokenImageUrls.contains(raw) ||
              _brokenImageUrls.contains(orig)) {
            _brokenImageUrls.add(raw);
            _brokenImageUrls.add(orig);
            continue;
          }
          remainingRawUrls.add(raw);
        }
        if (remainingRawUrls.length != rawUrls.length) {
          setState(() {
            _historyItems[index] = item.copyWith(mediaUrls: remainingRawUrls);
          });
        }
        return;
      }
    } else {
      final rawUrls = item.mediaUrls;
      final origUrls = item.origUrls;
      final remainingRawUrls = <String>[];
      for (int i = 0; i < rawUrls.length; i++) {
        final raw = rawUrls[i];
        final orig = i < origUrls.length ? origUrls[i] : raw;
        if (raw == failedUrl ||
            orig == failedUrl ||
            _brokenImageUrls.contains(raw) ||
            _brokenImageUrls.contains(orig)) {
          _brokenImageUrls.add(raw);
          _brokenImageUrls.add(orig);
          continue;
        }
        remainingRawUrls.add(raw);
      }

      if (remainingRawUrls.isNotEmpty) {
        // 複数画像ポストで他画像が生きている場合はリンク切れ画像のみ除外
        if (remainingRawUrls.length != rawUrls.length) {
          setState(() {
            _historyItems[index] = item.copyWith(mediaUrls: remainingRawUrls);
          });
        }
        return;
      }
      removeWholePost = true;
    }

    if (!removeWholePost) return;

    // 投稿内の全メディアがリンク切れの場合は投稿自体を一覧から除去して次候補を補充
    final isVertical = context.read<GalleryViewModel>().isRandomVerticalScroll;
    final removedAtOrBeforeCurrent = index <= _historyIndex;
    _historyItems.removeAt(index);
    _deleteGeneration++;

    final nextIndex = _historyItems.isEmpty
        ? 0
        : (index < _historyIndex
              ? (_historyIndex - 1).clamp(0, _historyItems.length - 1)
              : _historyIndex.clamp(0, _historyItems.length - 1));

    setState(() {
      _historyIndex = nextIndex;
      if (_historyItems.isEmpty) {
        _isZoomed = false;
      }
    });

    if (isVertical) {
      if (!_isExhausted) {
        if (_historyItems.length < _verticalBatchSize) {
          _loadVerticalBatch(1);
        } else {
          _loadNextRandomItem();
        }
      }
    } else {
      if (removedAtOrBeforeCurrent && _historyItems.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _pageController.hasClients) {
            _pageController.jumpToPage(
              _historyIndex.clamp(0, _historyItems.length - 1),
            );
          }
        });
      }
      if (!_isExhausted) {
        _checkAndLoadMore();
      }
    }
  }

  Future<void> _loadNextRandomItem() async {
    if (_isLoadingNext || _isExhausted) return;
    _isLoadingNext = true;

    final random = math.Random();

    final vm = context.read<GalleryViewModel>();
    final dateFilter = vm.randomDateFilter;

    // アカウント単位など、既に読み込み済みリストが渡されている場合は即座に抽選
    if (_preloadedPool != null) {
      final eligible = _filterEligibleItems(_preloadedPool!, dateFilter);
      while (mounted) {
        final picked = _pickUnseenRandomItem(eligible, random);
        if (picked == null) {
          if (mounted) {
            setState(() {
              _isExhausted = true;
              _isLoadingNext = false;
            });
          }
          return;
        }
        final randomItem = picked.item;
        _shownItemKeys.add(_itemKey(randomItem));
        final candidate = _stripKnownBrokenUrls(randomItem);
        if (candidate == null) {
          continue;
        }
        if (mounted) {
          setState(() {
            _historyItems.add(candidate);
            _isExhausted = !picked.hasMoreUnseen;
            _isLoadingNext = false;
          });
          _precacheAndWatchItemImages(candidate);
        }
        return;
      }
      _isLoadingNext = false;
      return;
    }

    // 無限ループを防ぐため試行回数を制限（既知リンク切れスキップを考慮）
    for (int retry = 0; retry < _maxRandomFetchAttempts && mounted; retry++) {
      final candidateUsers = _resolveCandidateUsernames(vm);
      if (candidateUsers.isEmpty) {
        if (mounted) {
          setState(() {
            _isExhausted = true;
            _isLoadingNext = false;
          });
        }
        return;
      }
      final username = candidateUsers[random.nextInt(candidateUsers.length)];
      try {
        final items = await vm.fetchUserItems(username);
        if (!mounted) {
          _isLoadingNext = false;
          return;
        }
        final eligible = _filterEligibleItems(items, dateFilter);
        final picked = _pickUnseenRandomItem(eligible, random);
        if (picked != null) {
          final randomItem = picked.item;
          _shownItemKeys.add(_itemKey(randomItem));
          if (!picked.hasMoreUnseen) {
            _emptyUsers.add(username.toLowerCase());
          }
          final candidate = _stripKnownBrokenUrls(randomItem);
          if (candidate == null) {
            continue;
          }
          final exhaustedNow = _resolveCandidateUsernames(vm).isEmpty;
          setState(() {
            _historyItems.add(candidate);
            _isExhausted = exhaustedNow;
            _isLoadingNext = false;
          });
          _precacheAndWatchItemImages(candidate);
          return;
        } else {
          _emptyUsers.add(username.toLowerCase());
        }
      } catch (e) {
        debugPrint("Error loading random user items: $e");
      }
    }

    if (mounted) {
      setState(() {
        if (_resolveCandidateUsernames(vm).isEmpty) {
          _isExhausted = true;
        }
        _isLoadingNext = false;
      });
    } else {
      _isLoadingNext = false;
    }
  }

  Future<void> _launchTweet(TweetItem item) async {
    String? urlStr = item.postUrl;
    if (urlStr == null || urlStr.isEmpty) {
      final username = item.extractedUsername;
      if (username != null && username.isNotEmpty && item.id.isNotEmpty) {
        final source = context.read<GalleryViewModel>().currentSource;
        urlStr = source.fallbackPostUrl(username, item.id);
      }
    }
    if (urlStr != null && urlStr.isNotEmpty) {
      await launchExternalUrl(context, urlStr);
    }
  }

  void _openUserGallery(String username) {
    if (!mounted) return;
    final vm = context.read<GalleryViewModel>();

    int initialIndex = widget.usernames.indexWhere(
      (u) => u.toLowerCase() == username.toLowerCase(),
    );

    List<String> sortedUsernames = List.from(widget.usernames);
    if (initialIndex < 0) {
      final canonical = vm.getCanonicalUsername(username) ?? username;
      sortedUsernames.insert(0, canonical);
      initialIndex = 0;
    }

    final gistIds = sortedUsernames.map((u) => vm.getGistIdForUser(u)).toList();

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => UserGallerySwipePage(
          usernames: sortedUsernames,
          userGistIds: gistIds,
          initialIndex: initialIndex,
          categoryFilter: widget.categoryFilter,
        ),
      ),
    );
  }

  void _handleZoomChanged(bool zoomed) {
    if (_isZoomed != zoomed) {
      setState(() => _isZoomed = zoomed);
    }
  }

  void _onPageChanged(int index) {
    setState(() {
      _isZoomed = false;
      _historyIndex = index;
    });
    // 新しい動画へ切り替わった際は意図しない音声出力を防ぐため必ずMUTE ONへ戻す
    _firstVideoMutedNotifier.value = true;

    _checkAndLoadMore();
  }

  bool _canDeleteItem(GalleryViewModel vm, TweetItem item) {
    final uname = item.extractedUsername ??
        (widget.usernames.length == 1 ? widget.usernames.first : null);
    if (uname == null || uname.isEmpty) return false;
    return (vm.getGistIdForUser(uname) ?? '').isNotEmpty;
  }

  Future<void> _handleDeleteCurrentItem(TweetItem item) async {
    final fallbackUsername =
        item.extractedUsername ??
            (widget.usernames.length == 1 ? widget.usernames.first : null);
    final remainingCount = await confirmAndDeleteSingleTweet(
      context,
      item,
      username: fallbackUsername,
    );
    if (remainingCount == null) return;

    widget.onItemDeleted?.call(item.id, remainingCount);
    if (!mounted) return;

    if (remainingCount == 0 && fallbackUsername != null) {
      _emptyUsers.add(fallbackUsername.toLowerCase());
    }
    _preloadedPool?.removeWhere((e) => e.id == item.id);
    _historyItems.removeWhere((e) => e.id == item.id);
    _deleteGeneration++;

    if (_historyItems.isEmpty) {
      setState(() {
        _historyIndex = 0;
        _isZoomed = false;
      });
      await _loadNextRandomItem();
      if (!mounted) return;
      if (_historyItems.isEmpty) {
        setState(() => _initError = true);
        return;
      }
      _firstVideoMutedNotifier.value = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pageController.hasClients) {
          _pageController.jumpToPage(0);
        }
      });
      _checkAndLoadMore();
      return;
    }

    final nextIndex = _historyIndex.clamp(0, _historyItems.length - 1);
    setState(() {
      _historyIndex = nextIndex;
      _isZoomed = false;
    });
    _firstVideoMutedNotifier.value = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pageController.hasClients) {
        _pageController.jumpToPage(_historyIndex);
      }
    });
    _checkAndLoadMore();
  }

  Future<void> _checkAndLoadMore() async {
    int failCount = 0;
    while (!_isExhausted && _historyIndex >= _historyItems.length - 1) {
      if (failCount > 5) break; // 最大5回連続の失敗で無限ループを防ぐ
      if (_isLoadingNext) {
        await Future.delayed(const Duration(milliseconds: 100));
        if (!mounted) return;
        continue;
      }
      final prevLength = _historyItems.length;
      await _loadNextRandomItem();
      if (!mounted) return;
      if (_historyItems.length == prevLength) {
        failCount++;
      } else {
        failCount = 0;
      }
    }
  }

  void _onVerticalScroll() {
    if (_isExhausted || !_verticalScrollController.hasClients) return;
    if (_verticalScrollController.position.extentAfter < 600) {
      _loadVerticalBatch(_verticalBatchSize);
    }
  }

  Future<void> _loadVerticalBatch(int count) async {
    if (_isLoadingBatch || _isExhausted || count <= 0 || !mounted) return;
    setState(() => _isLoadingBatch = true);
    int loaded = 0;
    int failCount = 0;
    try {
      while (loaded < count && !_isExhausted && failCount <= 5 && mounted) {
        if (_isLoadingNext) {
          await Future.delayed(const Duration(milliseconds: 100));
          continue;
        }
        final prevLength = _historyItems.length;
        await _loadNextRandomItem();
        if (!mounted) return;
        if (_historyItems.length > prevLength) {
          loaded++;
          failCount = 0;
        } else {
          failCount++;
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isLoadingBatch = false);
      }
    }
  }

  Future<void> _toggleViewMode(GalleryViewModel vm) async {
    final nextMode = vm.isRandomVerticalScroll
        ? GalleryRepository.randomViewModeHorizontal
        : GalleryRepository.randomViewModeVertical;
    await vm.setRandomViewMode(nextMode);
    if (!mounted) return;
    if (nextMode == GalleryRepository.randomViewModeVertical) {
      final remaining = _verticalBatchSize - _historyItems.length;
      if (remaining > 0) {
        _loadVerticalBatch(remaining);
      }
    } else {
      _checkAndLoadMore();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pageController.hasClients && _historyItems.isNotEmpty) {
          _pageController.jumpToPage(
            _historyIndex.clamp(0, _historyItems.length - 1),
          );
        }
      });
    }
  }

  void _onDetailItemDeleted(
    String deletedId,
    int remainingCount,
    String? username,
  ) {
    widget.onItemDeleted?.call(deletedId, remainingCount);
    if (!mounted) return;
    if (remainingCount == 0 && username != null) {
      _emptyUsers.add(username.toLowerCase());
    }
    _preloadedPool?.removeWhere((e) => e.id == deletedId);
    _historyItems.removeWhere((e) => e.id == deletedId);
    _deleteGeneration++;
    setState(() {
      if (_historyItems.isEmpty) {
        _historyIndex = 0;
      } else {
        _historyIndex = _historyIndex.clamp(0, _historyItems.length - 1);
      }
    });
  }

  Widget _buildMuteToggleButton(AppLocalizations l10n) {
    return ValueListenableBuilder<bool>(
      valueListenable: _firstVideoMutedNotifier,
      builder: (context, isMuted, _) {
        return IconButton(
          icon: Icon(
            isMuted ? Icons.volume_off : Icons.volume_up,
            color: Colors.white,
          ),
          tooltip: isMuted ? l10n.tooltipUnmute : l10n.tooltipMute,
          onPressed: () {
            _firstVideoMutedNotifier.value = !_firstVideoMutedNotifier.value;
          },
        );
      },
    );
  }

  Widget _buildViewModeToggleButton(
    GalleryViewModel vm,
    AppLocalizations l10n,
  ) {
    final isVertical = vm.isRandomVerticalScroll;
    return IconButton(
      icon: Icon(
        isVertical ? Icons.view_carousel_outlined : Icons.view_day_outlined,
        color: Colors.white,
      ),
      tooltip: l10n.tooltipSwitchRandomViewMode,
      onPressed: () => _toggleViewMode(vm),
    );
  }

  Future<void> _openRandomViewModeSetting(GalleryViewModel vm) async {
    final wasVertical = vm.isRandomVerticalScroll;
    await showRandomViewModeDialog(context);
    if (!mounted) return;
    final isNowVertical = vm.isRandomVerticalScroll;
    if (wasVertical == isNowVertical) return;
    if (isNowVertical) {
      final remaining = _verticalBatchSize - _historyItems.length;
      if (remaining > 0) {
        _loadVerticalBatch(remaining);
      }
    } else {
      _checkAndLoadMore();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pageController.hasClients && _historyItems.isNotEmpty) {
          _pageController.jumpToPage(
            _historyIndex.clamp(0, _historyItems.length - 1),
          );
        }
      });
    }
  }

  Future<void> _openRandomDateFilterSetting(GalleryViewModel vm) async {
    final changed = await showRandomDateFilterDialog(context);
    if (!changed || !mounted) return;
    setState(() {
      _historyItems.clear();
      _shownItemKeys.clear();
      _emptyUsers.clear();
      _historyIndex = 0;
      _deleteGeneration++;
      _initialized = false;
      _initError = false;
      _isLoadingNext = false;
      _isLoadingBatch = false;
      _isExhausted = false;
    });
    await _initRandomGallery();
  }

  Widget _buildVerticalOverlayAction({
    required IconData icon,
    required VoidCallback onTap,
    Color color = Colors.white,
    String? tooltip,
  }) {
    final button = InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Icon(icon, size: 18, color: color),
      ),
    );
    return tooltip != null ? Tooltip(message: tooltip, child: button) : button;
  }

  Widget _buildVerticalBody(GalleryViewModel vm, AppLocalizations l10n) {
    final topSafeOffset = MediaQuery.paddingOf(context).top + kToolbarHeight;

    return RawScrollbar(
      controller: _verticalScrollController,
      thumbVisibility: true,
      trackVisibility: false,
      interactive: true,
      thickness: 4.0,
      minThumbLength: 36.0,
      radius: const Radius.circular(2.0),
      thumbColor: Colors.white38,
      crossAxisMargin: 1.0,
      child: MediaQuery.removePadding(
        context: context,
        removeTop: true,
        child: ListView.builder(
          controller: _verticalScrollController,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.only(
            bottom: MediaQuery.paddingOf(context).bottom + 12,
          ),
          itemCount: _historyItems.length + (_isLoadingBatch ? 1 : 0),
          itemBuilder: (context, index) {
            if (index >= _historyItems.length) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final item = _historyItems[index];
            final itemUsername = item.extractedUsername ??
                (widget.usernames.length == 1 ? widget.usernames.first : null);
            final isFav = itemUsername != null && vm.isFavorite(itemUsername);
            final canDelete = _canDeleteItem(vm, item);
            final userGistId = itemUsername != null
                ? vm.getGistIdForUser(itemUsername)
                : null;
            // 1枚目は透明 AppBar（戻る/メニュー）と重ならないよう下へオフセット
            final overlayTop = index == 0 ? topSafeOffset : 8.0;

            return Padding(
              key: ValueKey('v_${item.id}_${index}_$_deleteGeneration'),
              padding: const EdgeInsets.only(bottom: 4.0),
              child: _RandomVerticalMediaFrame(
                imageUrl: item.displayImageUrl(columnCount: 1),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    TweetGridItem(
                      items: _historyItems,
                      index: index,
                      selectedIds: const {},
                      columnCount: 1,
                      username: itemUsername,
                      userGistId: userGistId,
                      muteNotifier: _firstVideoMutedNotifier,
                      allowSelection: false,
                      alwaysAllowHorizontalSwipe: true,
                      pageIndicatorAtBottom: true,
                      hideBrokenImages: true,
                      onImageLoadError: (url) =>
                          _handleBrokenImageUrl(_itemKey(item), url),
                      onItemDeleted: (deletedId, remaining) =>
                          _onDetailItemDeleted(
                        deletedId,
                        remaining,
                        itemUsername,
                      ),
                    ),
                    // 画像内上部の半透過オーバーレイ（アカウント名＋操作ボタン）
                    Positioned(
                      top: overlayTop,
                      left: 8,
                      right: 8,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          if (itemUsername != null)
                            Flexible(
                              child: Material(
                                color: Colors.black.withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(16),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(16),
                                  onTap: widget.allowOpenUserGallery
                                      ? () => _openUserGallery(itemUsername)
                                      : null,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 4,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Flexible(
                                          child: Text(
                                            '@$itemUsername',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 13,
                                              fontWeight: FontWeight.w500,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        if (widget.allowOpenUserGallery) ...[
                                          const SizedBox(width: 2),
                                          const Icon(
                                            Icons.chevron_right,
                                            size: 16,
                                            color: Colors.white70,
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            )
                          else
                            const Spacer(),
                          const SizedBox(width: 8),
                          Material(
                            color: Colors.black.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(16),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (itemUsername != null)
                                  _buildVerticalOverlayAction(
                                    icon: isFav
                                        ? Icons.favorite
                                        : Icons.favorite_border,
                                    color: isFav
                                        ? Colors.redAccent
                                        : Colors.white,
                                    onTap: () =>
                                        vm.toggleFavorite(itemUsername),
                                  ),
                                _buildVerticalOverlayAction(
                                  icon: Icons.open_in_new,
                                  tooltip: l10n.tooltipOpenOriginalPost,
                                  onTap: () => _launchTweet(item),
                                ),
                                if (canDelete)
                                  _buildVerticalOverlayAction(
                                    icon: Icons.delete_outline,
                                    tooltip: l10n.delete,
                                    onTap: () => _handleDeleteCurrentItem(item),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (!_initialized ||
        (_historyItems.isEmpty &&
            !_initError &&
            !_isExhausted &&
            (_isLoadingNext || _isLoadingBatch))) {
      return Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          foregroundColor: Colors.white,
          title: Text(widget.title),
        ),
        body: const Center(
          child: CircularProgressIndicator(),
        ),
      );
    }

    if (_initError || _historyItems.isEmpty) {
      return Consumer<GalleryViewModel>(
        builder: (context, vm, _) {
          final dateFilter = vm.randomDateFilter;
          final message = dateFilter.isActive
              ? '${l10n.noPostsInSelectedDateRange}\n(${formatRandomDateFilterSummary(dateFilter, l10n)})'
              : (widget.videosOnly
                    ? l10n.noVideosFound
                    : l10n.failedToLoadImagesCheckUser);
          return Scaffold(
            backgroundColor: Colors.black,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              elevation: 0,
              foregroundColor: Colors.white,
              title: Text(widget.title),
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      message,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.grey),
                    ),
                    if (dateFilter.isActive) ...[
                      const SizedBox(height: 16),
                      ElevatedButton.icon(
                        icon: const Icon(Icons.date_range),
                        label: Text(l10n.changeDateRange),
                        onPressed: () => _openRandomDateFilterSetting(vm),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      );
    }

    final currentItem =
        _historyIndex < _historyItems.length ? _historyItems[_historyIndex] : null;
    final currentUsername = currentItem?.extractedUsername;
    final hasVideo = currentItem?.isVideo ?? false;

    return Consumer<GalleryViewModel>(
      builder: (context, vm, _) {
        final isVertical = vm.isRandomVerticalScroll;

        if (isVertical) {
          final hasAnyVideo =
              widget.videosOnly || _historyItems.any((i) => i.isVideo);
          return Scaffold(
            backgroundColor: Colors.black,
            extendBodyBehindAppBar: true,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              elevation: 0,
              foregroundColor: Colors.white,
              leading: Padding(
                padding: const EdgeInsets.all(8),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.4),
                    shape: BoxShape.circle,
                  ),
                  child: const BackButton(color: Colors.white),
                ),
              ),
              actions: [
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.4),
                      shape: BoxShape.circle,
                    ),
                    child: PopupMenuButton<String>(
                      icon: const Icon(Icons.menu, color: Colors.white),
                      onSelected: (value) {
                        switch (value) {
                          case 'toggle_mute':
                            _firstVideoMutedNotifier.value =
                                !_firstVideoMutedNotifier.value;
                            break;
                          case 'random_view_mode':
                            _openRandomViewModeSetting(vm);
                            break;
                          case 'random_date_filter':
                            _openRandomDateFilterSetting(vm);
                            break;
                        }
                      },
                      itemBuilder: (context) {
                        final isMuted = _firstVideoMutedNotifier.value;
                        return [
                          if (hasAnyVideo)
                            PopupMenuItem<String>(
                              value: 'toggle_mute',
                              child: Row(
                                children: [
                                  Icon(
                                    isMuted
                                        ? Icons.volume_up
                                        : Icons.volume_off,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    isMuted
                                        ? l10n.tooltipUnmute
                                        : l10n.tooltipMute,
                                  ),
                                ],
                              ),
                            ),
                          buildRandomViewModeMenuItem(context),
                          buildRandomDateFilterMenuItem(context),
                        ];
                      },
                    ),
                  ),
                ),
              ],
            ),
            body: _buildVerticalBody(vm, l10n),
          );
        }

        final isFav = currentUsername != null && vm.isFavorite(currentUsername);

        return Scaffold(
          backgroundColor: Colors.black,
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            foregroundColor: Colors.white,
            title: currentUsername != null
                ? (widget.allowOpenUserGallery
                    ? GestureDetector(
                        onTap: () => _openUserGallery(currentUsername),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                '@$currentUsername',
                                style: const TextStyle(fontSize: 16),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 4),
                            const Icon(
                              Icons.chevron_right,
                              size: 18,
                              color: Colors.white70,
                            ),
                          ],
                        ),
                      )
                    : Text(
                        '@$currentUsername',
                        style: const TextStyle(fontSize: 16),
                        overflow: TextOverflow.ellipsis,
                      ))
                : Text(widget.title),
            actions: [
              if (hasVideo) _buildMuteToggleButton(l10n),
              if (currentUsername != null)
                IconButton(
                  icon: Icon(
                    isFav ? Icons.favorite : Icons.favorite_border,
                    color: isFav ? Colors.redAccent : null,
                  ),
                  onPressed: () => vm.toggleFavorite(currentUsername),
                ),
              if (currentItem != null)
                IconButton(
                  icon: const Icon(Icons.open_in_new),
                  tooltip: l10n.tooltipOpenOriginalPost,
                  onPressed: () => _launchTweet(currentItem),
                ),
              if (currentItem != null && _canDeleteItem(vm, currentItem))
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: l10n.delete,
                  onPressed: () => _handleDeleteCurrentItem(currentItem),
                ),
              IconButton(
                icon: Icon(
                  Icons.date_range,
                  color: vm.randomDateFilter.isActive
                      ? Colors.amber
                      : Colors.white,
                ),
                tooltip: l10n.randomDateFilterLabel,
                onPressed: () => _openRandomDateFilterSetting(vm),
              ),
              _buildViewModeToggleButton(vm, l10n),
            ],
          ),
          body: PageView.builder(
            controller: _pageController,
            physics: _isZoomed
                ? const NeverScrollableScrollPhysics()
                : const BouncingScrollPhysics(),
            onPageChanged: _onPageChanged,
            itemCount: _historyItems.length + (_isExhausted ? 0 : 1), // 未表示が残る間のみ次読込枠を表示
            itemBuilder: (context, index) {
              if (index < _historyItems.length) {
                final item = _historyItems[index];
                return DetailImageItem(
                  key: ValueKey('${item.id}_$_deleteGeneration'),
                  item: item,
                  onZoomChanged: _handleZoomChanged,
                  muteNotifier:
                      index == _historyIndex ? _firstVideoMutedNotifier : null,
                  hideBrokenImages: true,
                  onImageLoadError: (url) =>
                      _handleBrokenImageUrl(_itemKey(item), url),
                );
              } else {
                return const Center(
                  child: CircularProgressIndicator(),
                );
              }
            },
          ),
        );
      },
    );
  }
}

/// [JA] 縦スクロールランダム表示用: 画像の自然なアスペクト比で1列枠を確保するコンテナ
/// [EN] Resolves natural aspect ratio for a 1-column item in vertical random view
class _RandomVerticalMediaFrame extends StatefulWidget {
  final String imageUrl;
  final Widget child;

  const _RandomVerticalMediaFrame({
    required this.imageUrl,
    required this.child,
  });

  @override
  State<_RandomVerticalMediaFrame> createState() =>
      _RandomVerticalMediaFrameState();
}

class _RandomVerticalMediaFrameState extends State<_RandomVerticalMediaFrame> {
  @override
  void initState() {
    super.initState();
    _resolveAspectRatio();
  }

  @override
  void didUpdateWidget(covariant _RandomVerticalMediaFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl) {
      _resolveAspectRatio();
    }
  }

  void _resolveAspectRatio() {
    if (widget.imageUrl.isEmpty) return;
    if (ImageAspectRatioManager.instance.getAspectRatio(widget.imageUrl) ==
        null) {
      ImageAspectRatioManager.instance.resolve(
        widget.imageUrl,
        onResolved: () {
          if (mounted) setState(() {});
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final rawRatio =
        ImageAspectRatioManager.instance.getAspectRatio(widget.imageUrl);
    final aspectRatio =
        (rawRatio != null && rawRatio > 0) ? rawRatio.clamp(0.4, 2.5) : 1.0;
    return AspectRatio(
      aspectRatio: aspectRatio,
      child: widget.child,
    );
  }
}
