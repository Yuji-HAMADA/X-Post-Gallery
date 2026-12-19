import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../l10n/app_localizations.dart';
import '../../models/data_source.dart';
import '../../models/tweet_item.dart';
import '../../utils/date_helper.dart';
import '../../utils/image_aspect_ratio_manager.dart';
import '../../viewmodels/gallery_viewmodel.dart';
import 'components/dialog_helpers.dart';
import 'components/tweet_grid_view.dart';
import 'user_gallery_swipe_page.dart';

/// [JA] 複数アカウントの投稿を新しい順（降順）で1列表示するタイムライン画面（すべて / 動画のみ）
/// [EN] 1-column chronological (newest-first) gallery feed across accounts (all or videos only)
class LatestGalleryFeedPage extends StatefulWidget {
  final List<String> usernames;
  final String title;
  final bool videosOnly;
  final String? categoryFilter;
  final bool allowOpenUserGallery;
  final void Function(String deletedId, int remainingCount)? onItemDeleted;

  const LatestGalleryFeedPage({
    super.key,
    required this.usernames,
    required this.title,
    this.videosOnly = false,
    this.categoryFilter,
    this.allowOpenUserGallery = true,
    this.onItemDeleted,
  });

  @override
  State<LatestGalleryFeedPage> createState() => _LatestGalleryFeedPageState();
}

class _PendingUserEntry {
  final String username;
  final DateTime? upperBound;

  const _PendingUserEntry({
    required this.username,
    required this.upperBound,
  });
}

class _LatestGalleryFeedPageState extends State<LatestGalleryFeedPage> {
  static const int _initialBatchSize = 5;
  static const int _batchSize = 10;
  static const int _fetchConcurrency = 4;

  late final ScrollController _scrollController;
  final ValueNotifier<bool> _videoMutedNotifier = ValueNotifier<bool>(true);

  final List<_PendingUserEntry> _pendingUsers = [];
  int _pendingCursor = 0;
  final List<TweetItem> _bufferedItems = [];
  final List<TweetItem> _displayedItems = [];
  final Set<String> _seenItemKeys = {};
  final Set<String> _brokenImageUrls = {};

  int _deleteGeneration = 0;
  bool _initialized = false;
  bool _isLoadingBatch = false;
  bool _isExhausted = false;

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController()..addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _initFeed();
    });
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _videoMutedNotifier.dispose();
    super.dispose();
  }

  String _itemKey(TweetItem item) {
    if (item.id.isNotEmpty) return item.id;
    if (item.postUrl != null && item.postUrl!.isNotEmpty) return item.postUrl!;
    if (item.mediaUrls.isNotEmpty) return item.mediaUrls.first;
    return '${item.createdAt}_${item.fullText.hashCode}';
  }

  bool _isEligibleItem(TweetItem item) {
    final catFilter = widget.categoryFilter;
    if (catFilter != null && catFilter.isNotEmpty && item.category != catFilter) {
      return false;
    }
    if (widget.videosOnly) {
      return item.isVideo && item.videoUrl != null;
    }
    return item.mediaUrls.isNotEmpty || (item.isVideo && item.videoUrl != null);
  }

  List<_PendingUserEntry> _buildPendingUserQueue(GalleryViewModel vm) {
    // 動画限定時は hasVideo=true または代表アイテムが動画のアカウントを優先し、不要なフェッチを削減
    List<String> candidates = List<String>.from(widget.usernames);
    if (widget.videosOnly) {
      final videoUsersFromMaster = vm.items
          .where((item) => item.isVideo && item.extractedUsername != null)
          .map((item) => item.extractedUsername!.toLowerCase())
          .toSet();
      bool isKnownVideoUser(String u) {
        final lower = u.toLowerCase();
        if (videoUsersFromMaster.contains(lower)) return true;
        final entry = vm.getUserGistEntry(u);
        return entry?.hasVideo ?? false;
      }

      if (candidates.any(isKnownVideoUser)) {
        candidates = candidates.where(isKnownVideoUser).toList();
      }
    }

    // Master Gist の代表ツイート日時と lastMediaUpdatedAt から各アカウントの最新日時上限を算出
    final latestMasterByLower = <String, DateTime>{};
    for (final item in vm.items) {
      final u = item.extractedUsername?.toLowerCase();
      if (u == null) continue;
      final dt = parseToJstDateTime(item.createdAt);
      if (dt == null) continue;
      final existing = latestMasterByLower[u];
      if (existing == null || dt.isAfter(existing)) {
        latestMasterByLower[u] = dt;
      }
    }

    final seenLower = <String>{};
    final queue = <_PendingUserEntry>[];
    for (final username in candidates) {
      final lower = username.toLowerCase();
      if (!seenLower.add(lower)) continue;
      DateTime? bound = latestMasterByLower[lower];
      if (bound == null) {
        final entry = vm.getUserGistEntry(username);
        final rawMs = entry?.lastMediaUpdatedAt ?? 0;
        if (rawMs > 0) {
          final ms = rawMs < 100000000000 ? rawMs * 1000 : rawMs;
          bound = DateTime.fromMillisecondsSinceEpoch(
            ms,
            isUtc: true,
          ).add(const Duration(hours: 9));
        }
      }
      queue.add(_PendingUserEntry(username: username, upperBound: bound));
    }

    // 上限日時の新しい順（日時不明は末尾）に並べる
    queue.sort((a, b) {
      final dtA = a.upperBound;
      final dtB = b.upperBound;
      if (dtA != null && dtB != null) return dtB.compareTo(dtA);
      if (dtA != null) return -1;
      if (dtB != null) return 1;
      return a.username.toLowerCase().compareTo(b.username.toLowerCase());
    });
    return queue;
  }

  Future<void> _initFeed() async {
    final vm = context.read<GalleryViewModel>();
    _pendingUsers
      ..clear()
      ..addAll(_buildPendingUserQueue(vm));
    _pendingCursor = 0;

    if (_pendingUsers.isEmpty) {
      if (mounted) {
        setState(() {
          _initialized = true;
          _isExhausted = true;
        });
      }
      return;
    }

    await _loadMoreBatch(_initialBatchSize);
    if (mounted && !_initialized) {
      setState(() => _initialized = true);
    }
  }

  void _onScroll() {
    if (_isExhausted || _isLoadingBatch || !_scrollController.hasClients) return;
    if (_scrollController.position.extentAfter < 800) {
      _loadMoreBatch(_batchSize);
    }
  }

  Future<List<TweetItem>> _safeFetchUserItems(
    GalleryViewModel vm,
    String username,
  ) async {
    try {
      return await vm.fetchUserItems(username);
    } catch (e) {
      debugPrint('[LatestGalleryFeedPage] fetchUserItems($username) error: $e');
      return const [];
    }
  }

  Future<void> _loadMoreBatch(int targetCount) async {
    if (_isLoadingBatch || _isExhausted || targetCount <= 0 || !mounted) return;
    setState(() => _isLoadingBatch = true);

    final vm = context.read<GalleryViewModel>();
    final newlyAdded = <TweetItem>[];

    try {
      while (mounted && newlyAdded.length < targetCount) {
        final hasPendingUsers = _pendingCursor < _pendingUsers.length;
        final DateTime? nextPendingBound = hasPendingUsers
            ? _pendingUsers[_pendingCursor].upperBound
            : null;

        // バッファ先頭が「未取得アカウントの最新上限日時」以上なら厳密に最新確定として出力可能
        if (_bufferedItems.isNotEmpty) {
          final top = _bufferedItems.first;
          final topDt = parseToJstDateTime(top.createdAt);
          final canEmitTop = !hasPendingUsers ||
              nextPendingBound == null ||
              (topDt != null && !topDt.isBefore(nextPendingBound));

          if (canEmitTop) {
            _bufferedItems.removeAt(0);
            final candidate = _stripKnownBrokenUrls(top);
            if (candidate != null) {
              newlyAdded.add(candidate);
            }
            continue;
          }
        }

        if (!hasPendingUsers) {
          break;
        }

        // 未取得アカウントを並列バッチ取得してバッファへマージ
        final end = (_pendingCursor + _fetchConcurrency)
            .clamp(0, _pendingUsers.length);
        final batchUsers = _pendingUsers.sublist(_pendingCursor, end);
        _pendingCursor = end;

        final results = await Future.wait(
          batchUsers.map((u) => _safeFetchUserItems(vm, u.username)),
        );
        if (!mounted) return;

        bool insertedAny = false;
        for (int i = 0; i < batchUsers.length; i++) {
          final fallbackUser = batchUsers[i].username;
          for (final raw in results[i]) {
            if (!_isEligibleItem(raw)) continue;
            final item = (raw.username == null || raw.username!.isEmpty)
                ? raw.copyWith(username: fallbackUser)
                : raw;
            final key = _itemKey(item);
            if (_seenItemKeys.add(key)) {
              _bufferedItems.add(item);
              insertedAny = true;
            }
          }
        }
        if (insertedAny) {
          _bufferedItems.sort(compareTweetsByNewest);
        }
      }
    } finally {
      if (mounted) {
        final exhaustedNow =
            _pendingCursor >= _pendingUsers.length && _bufferedItems.isEmpty;
        setState(() {
          if (newlyAdded.isNotEmpty) {
            _displayedItems.addAll(newlyAdded);
          }
          _initialized = true;
          _isExhausted = exhaustedNow;
          _isLoadingBatch = false;
        });
        for (final item in newlyAdded) {
          _precacheAndWatchItemImages(item);
        }
      }
    }
  }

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
            if (mounted) _handleBrokenImageUrl(itemKey, thumb);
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
          if (mounted) _handleBrokenImageUrl(itemKey, origUrl);
        },
      );
    }
  }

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

  void _handleBrokenImageUrl(String itemKey, String failedUrl) {
    if (!mounted || failedUrl.isEmpty) return;
    _brokenImageUrls.add(failedUrl);

    final index = _displayedItems.indexWhere((e) => _itemKey(e) == itemKey);
    if (index < 0) return;

    final item = _displayedItems[index];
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
            _displayedItems[index] = item.copyWith(mediaUrls: remainingRawUrls);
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
        if (remainingRawUrls.length != rawUrls.length) {
          setState(() {
            _displayedItems[index] = item.copyWith(mediaUrls: remainingRawUrls);
          });
        }
        return;
      }
      removeWholePost = true;
    }

    if (!removeWholePost) return;

    setState(() {
      _displayedItems.removeAt(index);
      _deleteGeneration++;
    });

    if (!_isExhausted && _displayedItems.length < _batchSize) {
      _loadMoreBatch(1);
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
    List<String> sortedUsernames = List<String>.from(widget.usernames);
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

  bool _canDeleteItem(GalleryViewModel vm, TweetItem item) {
    final uname = item.extractedUsername ??
        (widget.usernames.length == 1 ? widget.usernames.first : null);
    if (uname == null || uname.isEmpty) return false;
    return (vm.getGistIdForUser(uname) ?? '').isNotEmpty;
  }

  Future<void> _handleDeleteItem(TweetItem item) async {
    final fallbackUsername = item.extractedUsername ??
        (widget.usernames.length == 1 ? widget.usernames.first : null);
    final remainingCount = await confirmAndDeleteSingleTweet(
      context,
      item,
      username: fallbackUsername,
    );
    if (remainingCount == null) return;
    _removeDeletedItem(item.id, remainingCount);
  }

  void _removeDeletedItem(String deletedId, int remainingCount) {
    widget.onItemDeleted?.call(deletedId, remainingCount);
    if (!mounted) return;
    setState(() {
      _displayedItems.removeWhere((e) => e.id == deletedId);
      _bufferedItems.removeWhere((e) => e.id == deletedId);
      _deleteGeneration++;
    });
    if (!_isExhausted && _displayedItems.length < _batchSize) {
      _loadMoreBatch(1);
    }
  }

  String _formatCompactDate(String rawCreatedAt) {
    final dt = parseToJstDateTime(rawCreatedAt);
    if (dt == null) return '';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}/${two(dt.month)}/${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  Widget _buildOverlayAction({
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

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    if (!_initialized) {
      return Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          foregroundColor: Colors.white,
          title: Text(widget.title),
        ),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    if (_displayedItems.isEmpty) {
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
            child: Text(
              widget.videosOnly ? l10n.noVideosFound : l10n.noPostsFound,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.grey),
            ),
          ),
        ),
      );
    }

    final topSafeOffset = MediaQuery.paddingOf(context).top + kToolbarHeight;

    return Consumer<GalleryViewModel>(
      builder: (context, vm, _) {
        final hasAnyVideo =
            widget.videosOnly || _displayedItems.any((i) => i.isVideo);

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
              if (hasAnyVideo)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.4),
                      shape: BoxShape.circle,
                    ),
                    child: ValueListenableBuilder<bool>(
                      valueListenable: _videoMutedNotifier,
                      builder: (context, isMuted, _) {
                        return IconButton(
                          icon: Icon(
                            isMuted ? Icons.volume_off : Icons.volume_up,
                            color: Colors.white,
                          ),
                          tooltip: isMuted
                              ? l10n.tooltipUnmute
                              : l10n.tooltipMute,
                          onPressed: () {
                            _videoMutedNotifier.value =
                                !_videoMutedNotifier.value;
                          },
                        );
                      },
                    ),
                  ),
                ),
            ],
          ),
          body: RawScrollbar(
            controller: _scrollController,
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
                controller: _scrollController,
                physics: const AlwaysScrollableScrollPhysics(),
                padding: EdgeInsets.only(
                  bottom: MediaQuery.paddingOf(context).bottom + 12,
                ),
                itemCount: _displayedItems.length + (_isLoadingBatch ? 1 : 0),
                itemBuilder: (context, index) {
                  if (index >= _displayedItems.length) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }
                  final item = _displayedItems[index];
                  final itemUsername = item.extractedUsername ??
                      (widget.usernames.length == 1
                          ? widget.usernames.first
                          : null);
                  final isFav =
                      itemUsername != null && vm.isFavorite(itemUsername);
                  final canDelete = _canDeleteItem(vm, item);
                  final userGistId = itemUsername != null
                      ? vm.getGistIdForUser(itemUsername)
                      : null;
                  final compactDate = _formatCompactDate(item.createdAt);
                  final overlayTop = index == 0 ? topSafeOffset : 8.0;

                  return Padding(
                    key: ValueKey('latest_${item.id}_${index}_$_deleteGeneration'),
                    padding: const EdgeInsets.only(bottom: 4.0),
                    child: _LatestVerticalMediaFrame(
                      imageUrl: item.displayImageUrl(columnCount: 1),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          TweetGridItem(
                            items: _displayedItems,
                            index: index,
                            selectedIds: const {},
                            columnCount: 1,
                            username: itemUsername,
                            userGistId: userGistId,
                            muteNotifier: _videoMutedNotifier,
                            allowSelection: false,
                            alwaysAllowHorizontalSwipe: true,
                            pageIndicatorAtBottom: true,
                            hideBrokenImages: true,
                            onImageLoadError: (url) =>
                                _handleBrokenImageUrl(_itemKey(item), url),
                            onItemDeleted: (deletedId, remaining) =>
                                _removeDeletedItem(deletedId, remaining),
                          ),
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
                                                  compactDate.isNotEmpty
                                                      ? '@$itemUsername · $compactDate'
                                                      : '@$itemUsername',
                                                  style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w500,
                                                  ),
                                                  overflow:
                                                      TextOverflow.ellipsis,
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
                                        _buildOverlayAction(
                                          icon: isFav
                                              ? Icons.favorite
                                              : Icons.favorite_border,
                                          color: isFav
                                              ? Colors.redAccent
                                              : Colors.white,
                                          onTap: () =>
                                              vm.toggleFavorite(itemUsername),
                                        ),
                                      _buildOverlayAction(
                                        icon: Icons.open_in_new,
                                        tooltip: l10n.tooltipOpenOriginalPost,
                                        onTap: () => _launchTweet(item),
                                      ),
                                      if (canDelete)
                                        _buildOverlayAction(
                                          icon: Icons.delete_outline,
                                          tooltip: l10n.delete,
                                          onTap: () => _handleDeleteItem(item),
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
          ),
        );
      },
    );
  }
}

/// [JA] 1列タイムライン表示用: 画像の自然なアスペクト比で枠を確保するコンテナ
/// [EN] Resolves natural aspect ratio for a 1-column item in the latest chronological feed
class _LatestVerticalMediaFrame extends StatefulWidget {
  final String imageUrl;
  final Widget child;

  const _LatestVerticalMediaFrame({
    required this.imageUrl,
    required this.child,
  });

  @override
  State<_LatestVerticalMediaFrame> createState() =>
      _LatestVerticalMediaFrameState();
}

class _LatestVerticalMediaFrameState extends State<_LatestVerticalMediaFrame> {
  @override
  void initState() {
    super.initState();
    _resolveAspectRatio();
  }

  @override
  void didUpdateWidget(covariant _LatestVerticalMediaFrame oldWidget) {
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
