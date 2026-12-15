import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../models/tweet_item.dart';
import '../../../viewmodels/gallery_viewmodel.dart';
import '../../detail/detail_page.dart';
import 'aspect_ratio_grid_view.dart';
import 'thumbnail_video_player.dart';

/// ツイート画像グリッド（gallery_page / user_gallery_swipe_page 共通）
class TweetGridView extends StatelessWidget {
  final List<TweetItem> items;
  final Set<String> selectedIds;
  final ScrollController scrollController;
  final VoidCallback? onNavigatePreviousAccount;
  final VoidCallback? onNavigateNextAccount;
  final bool? hasPreviousAccount;
  final bool? hasNextAccount;
  final String? username;
  final String? userGistId;
  final bool isFilteredSubset;
  final void Function(String deletedId, int remainingCount)? onItemDeleted;
  final VoidCallback? onUserEmptied;

  const TweetGridView({
    super.key,
    required this.items,
    required this.selectedIds,
    required this.scrollController,
    this.onNavigatePreviousAccount,
    this.onNavigateNextAccount,
    this.hasPreviousAccount,
    this.hasNextAccount,
    this.username,
    this.userGistId,
    this.isFilteredSubset = false,
    this.onItemDeleted,
    this.onUserEmptied,
  });

  @override
  Widget build(BuildContext context) {
    final columnCount =
        context.watch<GalleryViewModel?>()?.accountGridColumnCount ?? 2;
    return AspectRatioGridView<TweetItem>(
      scrollController: scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.all(4),
      columnCount: columnCount,
      items: items,
      getImageUrl: (item) =>
          item.displayImageUrl(columnCount: columnCount),
      itemBuilder: (context, item, index) => TweetGridItem(
        items: items,
        index: index,
        selectedIds: selectedIds,
        columnCount: columnCount,
        onNavigatePreviousAccount: onNavigatePreviousAccount,
        onNavigateNextAccount: onNavigateNextAccount,
        hasPreviousAccount: hasPreviousAccount,
        hasNextAccount: hasNextAccount,
        username: username,
        userGistId: userGistId,
        isFilteredSubset: isFilteredSubset,
        onItemDeleted: onItemDeleted,
        onUserEmptied: onUserEmptied,
      ),
    );
  }
}

/// グリッド内の1件分（画像 + 選択オーバーレイ + 1列時複数画像横スクロール）
class TweetGridItem extends StatefulWidget {
  final List<TweetItem> items;
  final int index;
  final Set<String> selectedIds;
  final int columnCount;
  final VoidCallback? onNavigatePreviousAccount;
  final VoidCallback? onNavigateNextAccount;
  final bool? hasPreviousAccount;
  final bool? hasNextAccount;
  final String? username;
  final String? userGistId;
  final bool isFilteredSubset;
  final void Function(String deletedId, int remainingCount)? onItemDeleted;
  final VoidCallback? onUserEmptied;
  final ValueListenable<bool>? muteNotifier;
  final bool allowSelection;
  final bool alwaysAllowHorizontalSwipe;
  final bool pageIndicatorAtBottom;
  final void Function(String failedUrl)? onImageLoadError;
  final bool hideBrokenImages;

  const TweetGridItem({
    super.key,
    required this.items,
    required this.index,
    required this.selectedIds,
    this.columnCount = 3,
    this.onNavigatePreviousAccount,
    this.onNavigateNextAccount,
    this.hasPreviousAccount,
    this.hasNextAccount,
    this.username,
    this.userGistId,
    this.isFilteredSubset = false,
    this.onItemDeleted,
    this.onUserEmptied,
    this.muteNotifier,
    this.allowSelection = true,
    this.alwaysAllowHorizontalSwipe = false,
    this.pageIndicatorAtBottom = false,
    this.onImageLoadError,
    this.hideBrokenImages = false,
  });

  @override
  State<TweetGridItem> createState() => _TweetGridItemState();
}

class _TweetGridItemState extends State<TweetGridItem> {
  late final PageController _imagePageController;
  int _currentImageIndex = 0;
  bool _isMostlyVisible = false;
  ScrollPosition? _scrollPosition;
  double _minOverscrollPixels = 0.0;
  double _maxOverscrollPixels = 0.0;
  bool _navigated = false;
  final Set<String> _precachedUrls = {};
  final Set<String> _reportedErrorUrls = {};

  void _notifyImageLoadError(String url) {
    final callback = widget.onImageLoadError;
    if (callback == null || url.isEmpty || !_reportedErrorUrls.add(url)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        callback(url);
      }
    });
  }

  bool _isMultiImageInOneColumn(TweetItem item) =>
      widget.columnCount == 1 && !item.isVideo && item.mediaUrls.length > 1;

  /// [JA] 複数画像の前後ページを先読みしてスワイプ時の黒画面ちらつきを防ぐ
  /// [EN] Precache adjacent images in a multi-image post to avoid black flashes on swipe
  void _precacheNearbyImages({int? centerIndex, int lookAhead = 2}) {
    if (!mounted) return;
    final item = widget.items[widget.index];
    if (!_isMultiImageInOneColumn(item)) return;

    final base = centerIndex ?? _currentImageIndex;
    final count = item.mediaUrls.length;
    final start = (base - 1).clamp(0, count - 1);
    final end = (base + lookAhead).clamp(0, count - 1);

    for (int i = start; i <= end; i++) {
      if (i == base) continue;
      final url = item.imageUrlAt(i, columnCount: widget.columnCount);
      if (url.isEmpty || !_precachedUrls.add(url)) continue;
      precacheImage(
        NetworkImage(url),
        context,
        onError: (_, _) {
          _precachedUrls.remove(url);
          _notifyImageLoadError(url);
        },
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _imagePageController = PageController();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkVisibility();
      // マウント時点で最低でも2枚目を先読みしておく
      _precacheNearbyImages(lookAhead: 1);
    });
  }

  @override
  void didUpdateWidget(covariant TweetGridItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldItem = oldWidget.items[oldWidget.index];
    final newItem = widget.items[widget.index];
    if (oldWidget.columnCount != widget.columnCount ||
        oldItem.id != newItem.id) {
      _precachedUrls.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _precacheNearbyImages(lookAhead: _isMostlyVisible ? 2 : 1);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final newPosition = Scrollable.maybeOf(context)?.position;
    if (_scrollPosition != newPosition) {
      _scrollPosition?.removeListener(_checkVisibility);
      _scrollPosition = newPosition;
      _scrollPosition?.addListener(_checkVisibility);
    }
  }

  @override
  void dispose() {
    _scrollPosition?.removeListener(_checkVisibility);
    _imagePageController.dispose();
    super.dispose();
  }

  void _checkVisibility() {
    if (!mounted) return;
    final rb = context.findRenderObject() as RenderBox?;
    if (rb == null || !rb.hasSize) return;

    final pos = rb.localToGlobal(Offset.zero);
    final size = rb.size;
    final screenHeight = MediaQuery.of(context).size.height;

    // 画面中央線がアイテムの縦幅内にある場合（画面の主役として大部分を占める）
    final midY = screenHeight * 0.5;
    final isCenter = pos.dy <= midY && (pos.dy + size.height) >= midY;

    if (isCenter != _isMostlyVisible) {
      setState(() {
        _isMostlyVisible = isCenter;
      });
      if (isCenter) {
        _precacheNearbyImages(lookAhead: 2);
      }
    }
  }

  /// [JA] 複数画像 PageView の端オーバースクロールで前後アカウントへ遷移する処理
  /// [EN] Handles edge overscroll on multi-image PageView to navigate prev/next account
  bool _handleMultiImageScrollNotification(
    ScrollNotification notification,
    int mediaCount,
  ) {
    final lastIndex = mediaCount - 1;
    void tryPrev(double over) {
      if (!_navigated &&
          _currentImageIndex == 0 &&
          (widget.hasPreviousAccount ?? false) &&
          over < -15.0) {
        _navigated = true;
        widget.onNavigatePreviousAccount?.call();
      }
    }

    void tryNext(double over) {
      if (!_navigated &&
          _currentImageIndex == lastIndex &&
          (widget.hasNextAccount ?? false) &&
          over > 15.0) {
        _navigated = true;
        widget.onNavigateNextAccount?.call();
      }
    }

    if (notification is ScrollStartNotification) {
      _minOverscrollPixels = 0.0;
      _maxOverscrollPixels = 0.0;
      _navigated = false;
    } else if (notification is OverscrollNotification) {
      if (notification.overscroll < 0) {
        _minOverscrollPixels += notification.overscroll;
        tryPrev(_minOverscrollPixels);
      } else if (notification.overscroll > 0) {
        _maxOverscrollPixels += notification.overscroll;
        tryNext(_maxOverscrollPixels);
      }
    } else if (notification is ScrollUpdateNotification) {
      final px = notification.metrics.pixels;
      final minExt = notification.metrics.minScrollExtent;
      final maxExt = notification.metrics.maxScrollExtent;
      if (px < minExt) {
        final over = px - minExt;
        if (over < _minOverscrollPixels) _minOverscrollPixels = over;
        tryPrev(over);
      } else if (px > maxExt) {
        final over = px - maxExt;
        if (over > _maxOverscrollPixels) _maxOverscrollPixels = over;
        tryNext(over);
      }
    } else if (notification is ScrollEndNotification) {
      const threshold = 20.0;
      if (!_navigated) {
        if (_currentImageIndex == 0 && _minOverscrollPixels < -threshold) {
          widget.onNavigatePreviousAccount?.call();
        } else if (_currentImageIndex == lastIndex &&
            _maxOverscrollPixels > threshold) {
          widget.onNavigateNextAccount?.call();
        }
      }
      _minOverscrollPixels = 0.0;
      _maxOverscrollPixels = 0.0;
      _navigated = false;
    }
    return false;
  }

  Future<void> _openDetail() async {
    final userBecameEmpty = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => DetailPage(
          items: widget.items,
          initialIndex: widget.index,
          username: widget.username,
          userGistId: widget.userGistId,
          isFilteredSubset: widget.isFilteredSubset,
          onItemDeleted: widget.onItemDeleted,
        ),
      ),
    );
    if (userBecameEmpty == true && mounted) {
      widget.onUserEmptied?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.items[widget.index];
    final isSelected = widget.selectedIds.contains(item.id);
    final isSelectionMode = widget.selectedIds.isNotEmpty;
    final isMultiImageInOneColumn = _isMultiImageInOneColumn(item);

    return GestureDetector(
      onTap: () {
        if (widget.allowSelection && isSelectionMode) {
          context.read<GalleryViewModel>().toggleSelection(item.id);
        } else {
          _openDetail();
        }
      },
      onLongPress: widget.allowSelection
          ? () => context.read<GalleryViewModel>().toggleSelection(item.id)
          : null,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            decoration: BoxDecoration(color: Colors.grey[900]),
            child: isMultiImageInOneColumn
                ? NotificationListener<ScrollNotification>(
                    onNotification: (notification) =>
                        _handleMultiImageScrollNotification(
                      notification,
                      item.mediaUrls.length,
                    ),
                    child: PageView.builder(
                      controller: _imagePageController,
                      allowImplicitScrolling: true,
                      physics: (widget.alwaysAllowHorizontalSwipe || _isMostlyVisible)
                          ? const BouncingScrollPhysics(
                              parent: PageScrollPhysics(),
                            )
                          : const NeverScrollableScrollPhysics(),
                      itemCount: item.mediaUrls.length,
                      onPageChanged: (pageIndex) {
                        setState(() => _currentImageIndex = pageIndex);
                        _precacheNearbyImages(
                          centerIndex: pageIndex,
                          lookAhead: 2,
                        );
                      },
                      itemBuilder: (context, imgIndex) {
                        final url = item.imageUrlAt(imgIndex,
                            columnCount: widget.columnCount);
                        return Image.network(
                          url,
                          fit: BoxFit.cover,
                          alignment: Alignment.topCenter,
                          gaplessPlayback: true,
                          errorBuilder: (c, e, s) {
                            _notifyImageLoadError(url);
                            if (widget.hideBrokenImages) {
                              return const SizedBox.shrink();
                            }
                            return const Center(
                              child:
                                  Icon(Icons.broken_image, color: Colors.grey),
                            );
                          },
                        );
                      },
                    ),
                  )
                : (item.isVideo && item.videoUrl != null
                    ? ThumbnailVideoPlayer(
                        videoUrl: item.videoUrl!,
                        thumbnailUrl: item.thumbnailUrl,
                        bottomOffset: widget.columnCount == 1 ? 14.0 : 8.0,
                        muteNotifier: widget.muteNotifier,
                        progressBarBottomOffset: 0.0,
                        enableAutoplay: widget.columnCount == 1,
                        hideBrokenImages: widget.hideBrokenImages,
                        onMediaLoadError: _notifyImageLoadError,
                      )
                    : () {
                        final displayUrl = item.displayImageUrl(
                            columnCount: widget.columnCount);
                        return displayUrl.isNotEmpty
                            ? Image.network(
                                displayUrl,
                                fit: BoxFit.cover,
                                alignment: Alignment.topCenter,
                                errorBuilder: (c, e, s) {
                                  _notifyImageLoadError(displayUrl);
                                  if (widget.hideBrokenImages) {
                                    return const SizedBox.shrink();
                                  }
                                  return const Center(
                                    child: Icon(Icons.broken_image,
                                        color: Colors.grey),
                                  );
                                },
                              )
                            : (widget.hideBrokenImages
                                ? const SizedBox.shrink()
                                : const Center(
                                    child: Icon(Icons.broken_image,
                                        color: Colors.grey),
                                  ));
                      }()),
          ),
          // 1列表示かつ複数画像の場合のインジケータ・操作ボタン
          if (isMultiImageInOneColumn) ...[
            // ページ番号インジケータ（通常は右上、上部オーバーレイ併用時は右下）
            Positioned(
              top: widget.pageIndicatorAtBottom ? null : 6,
              bottom: widget.pageIndicatorAtBottom ? 8 : null,
              right: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  '${_currentImageIndex + 1}/${item.mediaUrls.length}',
                  style: const TextStyle(fontSize: 11, color: Colors.white),
                ),
              ),
            ),
            // 画面の大部分を占めている時の左右矢印（タップでのページ送り補助）
            if (_isMostlyVisible && _currentImageIndex > 0)
              Positioned(
                left: 4,
                top: 0,
                bottom: 0,
                child: Center(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _imagePageController.previousPage(
                        duration: const Duration(milliseconds: 250),
                        curve: Curves.easeInOut,
                      );
                    },
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.chevron_left,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                  ),
                ),
              ),
            if (_isMostlyVisible &&
                _currentImageIndex < item.mediaUrls.length - 1)
              Positioned(
                right: 4,
                top: 0,
                bottom: 0,
                child: Center(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _imagePageController.nextPage(
                        duration: const Duration(milliseconds: 250),
                        curve: Curves.easeInOut,
                      );
                    },
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.chevron_right,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                  ),
                ),
              ),
          ],
          if (item.isVideo && item.videoUrl == null)
            Positioned(
              right: 6,
              bottom: 6,
              child: Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Icon(
                  Icons.play_arrow,
                  color: Colors.white,
                  size: 14,
                ),
              ),
            ),
          if (isSelected)
            Container(
              color: Colors.blue.withValues(alpha: 0.4),
              child: const Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(
                    Icons.check_circle,
                    color: Colors.white,
                    size: 24,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
