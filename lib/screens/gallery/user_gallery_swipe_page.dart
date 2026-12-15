import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../l10n/app_localizations.dart';
import '../../models/data_source.dart';
import '../../models/tweet_item.dart';
import '../../viewmodels/gallery_viewmodel.dart';
import 'components/dialog_helpers.dart';
import 'components/tweet_grid_view.dart';
import 'random_gallery_swipe_page.dart';

/// [JA] 単一ユーザーまたは全ユーザーのスワイプ表示画面
/// [EN] Swipeable gallery screen for a single user or all users
class UserGallerySwipePage extends StatefulWidget {
  final List<String> usernames;
  final List<String?> userGistIds;
  final int initialIndex;
  final String? categoryFilter;

  const UserGallerySwipePage({
    super.key,
    required this.usernames,
    required this.userGistIds,
    required this.initialIndex,
    this.categoryFilter,
  });

  @override
  State<UserGallerySwipePage> createState() => _UserGallerySwipePageState();
}

class _UserGallerySwipePageState extends State<UserGallerySwipePage> {
  late final PageController _pageController;
  late int _currentIndex;

  // ユーザー名 → ロード済みアイテム（null = 未ロード）
  final Map<String, List<TweetItem>?> _loadedItems = {};
  final Map<String, bool> _loading = {};
  final Map<String, ScrollController> _scrollControllers = {};

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _pageController = PageController(initialPage: widget.initialIndex);
    _loadPage(_currentIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        final vm = context.read<GalleryViewModel>();
        vm.loadAccountGridColumnCount();
        vm.loadRowHeightMode();
      }
    });
  }

  @override
  void dispose() {
    _pageController.dispose();
    for (final c in _scrollControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  String get _currentUsername => widget.usernames[_currentIndex];
  String? get _currentGistId => widget.userGistIds[_currentIndex];

  ScrollController _controllerFor(String username) {
    return _scrollControllers.putIfAbsent(username, () => ScrollController());
  }

  Future<void> _loadPage(int index) async {
    final username = widget.usernames[index];
    if (_loadedItems.containsKey(username)) return; // 既にロード済みまたはロード中
    setState(() => _loading[username] = true);

    final vm = context.read<GalleryViewModel>();
    try {
      final items = await vm.fetchUserItems(username);
      if (mounted) {
        setState(() => _loadedItems[username] = items);
        // 0件返却時（移行直後や一時失敗等）はキャッシュ済み投稿数を0で上書きしない
        if (items.isNotEmpty) {
          _syncLocalMediaCounts(vm, username, items);
        }
      }
    } catch (e, stack) {
      debugPrint('[UserGallerySwipePage] Error loading items for $username: $e\n$stack');
      if (mounted) setState(() => _loadedItems[username] = []);
    } finally {
      if (mounted) setState(() => _loading[username] = false);
    }
  }

  void _onPageChanged(int index) {
    context.read<GalleryViewModel>().clearSelection();
    setState(() => _currentIndex = index);
    _loadPage(index);
    // 隣のページをプリロード
    if (index + 1 < widget.usernames.length) _loadPage(index + 1);
    if (index - 1 >= 0) _loadPage(index - 1);
  }

  void _navigateToPreviousAccount() {
    if (_currentIndex > 0) {
      _pageController.previousPage(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  void _navigateToNextAccount() {
    if (_currentIndex < widget.usernames.length - 1) {
      _pageController.nextPage(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  // --- ダイアログ系 [JA: ダイアログ系 / EN: Dialogs] ---

  Future<void> _handleAppend(String username) =>
      queueUserWithConfigDialog(context, username);

  Future<void> _showDeleteConfirmDialog(String username) async {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    final count = vm.selectedCount;

    if (!await showDeleteConfirmDialog(context, count)) return;
    if (!mounted) return;

    showProgressDialog(context);

    final gistId =
        vm.getGistIdForUser(username) ?? widget.userGistIds[_currentIndex]!;
    final currentItems = _loadedItems[username] ?? [];
    final deletedIds = Set<String>.from(vm.selectedIds);
    final remainingCount = await vm.deleteSelectedFromUserGist(
      gistId,
      username,
      currentItems,
    );

    if (mounted) Navigator.pop(context);

    if (remainingCount != null) {
      if (remainingCount == 0) {
        await vm.removeUserFromMaster(username);
        if (mounted) Navigator.pop(context);
      } else {
        final nextItems = currentItems
            .where((item) => !deletedIds.contains(item.id))
            .toList();
        setState(() {
          _loadedItems[username] = nextItems;
        });
        _syncLocalMediaCounts(vm, username, nextItems);
      }
      if (mounted) showSuccessSnackBar(context, l10n.deletedCount(count));
    } else {
      if (mounted) showErrorSnackBar(context, vm.errorMessage);
    }
  }

  Future<void> _confirmDeleteUser(String username) async {
    final l10n = AppLocalizations.of(context);
    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.deleteUserTitle),
        content: Text(l10n.deleteUserConfirmMessage(username)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    if (!mounted) return;
    final vm = context.read<GalleryViewModel>();
    if (!await vm.isAdminAuthenticated()) {
      if (mounted) {
        showErrorSnackBar(context, l10n.pleaseLoginWithMasterGist);
      }
      return;
    }

    if (mounted) {
      showProgressDialog(context);
    }

    final success = await vm.deleteUser(username);

    if (mounted) {
      Navigator.pop(context); // Close progress dialog
      if (success) {
        showSuccessSnackBar(context, l10n.deletedUserSuccess(username));
        Navigator.pop(context); // Go back to previous screen
      } else {
        showErrorSnackBar(context, l10n.deleteFailed(vm.errorMessage));
      }
    }
  }

  Future<void> _launchX(String username) {
    final source = context.read<GalleryViewModel>().currentSource;
    return launchExternalUrl(context, source.profileUrl(username));
  }

  void _syncLocalMediaCounts(
    GalleryViewModel vm,
    String username,
    List<TweetItem> allItems,
  ) {
    final totalMedia = allItems.fold<int>(0, (sum, item) => sum + item.mediaCount);
    vm.updateUserMediaCountsLocally(
      username,
      mediaCount: totalMedia,
      postCount: allItems.length,
    );
  }

  void _handleSingleItemDeleted(String username, String deletedId) {
    final currentItems = _loadedItems[username];
    if (currentItems == null || !mounted) return;
    final nextItems =
        currentItems.where((item) => item.id != deletedId).toList();
    setState(() {
      _loadedItems[username] = nextItems;
    });
    _syncLocalMediaCounts(context.read<GalleryViewModel>(), username, nextItems);
  }

  /// [JA] カテゴリフィルタ指定時は該当カテゴリの投稿のみ抽出する（削除処理では元の全件を保持）
  /// [EN] Filters posts by category when categoryFilter is set (full list is kept intact for deletions)
  List<TweetItem> _visibleItemsFor(List<TweetItem> rawItems) {
    final filter = widget.categoryFilter;
    if (filter == null || filter.isEmpty) return rawItems;
    return rawItems.where((item) => item.category == filter).toList();
  }

  /// [JA] 現在表示中アカウントの投稿からランダム選択画面を開く（すべて / 動画のみ）
  /// [EN] Opens random selection view for the currently displayed account (all or videos only)
  Future<void> _openAccountRandomMode(
    String username, {
    required bool videosOnly,
  }) async {
    final l10n = AppLocalizations.of(context);
    final items = _visibleItemsFor(_loadedItems[username] ?? const []);
    final candidates = videosOnly
        ? items.where((item) => item.isVideo && item.videoUrl != null).toList()
        : items.where((item) => item.mediaUrls.isNotEmpty).toList();

    if (candidates.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(videosOnly ? l10n.noVideosFound : l10n.noPostsFound),
          ),
        );
      }
      return;
    }

    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => RandomGallerySwipePage(
          usernames: [username],
          title: '@$username',
          videosOnly: videosOnly,
          preloadedItems: candidates,
          allowOpenUserGallery: false,
          onItemDeleted: (deletedId, remainingCount) {
            _handleSingleItemDeleted(username, deletedId);
          },
        ),
      ),
    );
    if (mounted && (_loadedItems[username]?.isEmpty ?? false)) {
      Navigator.pop(context);
    }
  }

  // --- ビルド ---

  @override
  Widget build(BuildContext context) {
    return Consumer<GalleryViewModel>(
      builder: (context, vm, _) {
        final username = _currentUsername;
        final gistId = vm.getGistIdForUser(username) ?? _currentGistId;
        final isSelectionMode = vm.isSelectionMode;
        final canFetchUser = vm.currentSource.supportsUserFetch;
        final canRefreshUrls = vm.currentSource.supportsUrlRefresh;
        final disabledColor = Theme.of(context).disabledColor;
        final l10n = AppLocalizations.of(context);

        return Scaffold(
          appBar: AppBar(
            leading: isSelectionMode
                ? IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: vm.clearSelection,
                  )
                : null,
            title: isSelectionMode
                ? Text(l10n.selectedCount(vm.selectedCount))
                : Builder(
                    builder: (context) {
                      final entry = vm.getUserGistEntry(username);
                      final loadedAll = _loadedItems[username];
                      final isFiltered =
                          widget.categoryFilter != null &&
                          widget.categoryFilter!.isNotEmpty;
                      int? displayMediaCount;
                      int? displayPostCount;
                      int? displayXMediaCount;
                      if (loadedAll != null) {
                        final visible = _visibleItemsFor(loadedAll);
                        displayMediaCount = visible.fold<int>(
                          0,
                          (sum, item) => sum + item.mediaCount,
                        );
                        displayPostCount = visible.length;
                        displayXMediaCount =
                            isFiltered ? null : entry?.xMediaCount;
                      } else if (!isFiltered && entry?.mediaCount != null) {
                        displayMediaCount = entry!.mediaCount;
                        displayPostCount = entry.postCount ?? 0;
                        displayXMediaCount = entry.xMediaCount;
                      }
                      final summaryText = displayMediaCount != null &&
                              displayPostCount != null
                          ? l10n.accountMediaSummary(
                              displayMediaCount,
                              displayPostCount,
                              xMediaCount: displayXMediaCount,
                            )
                          : null;
                      return GestureDetector(
                        onTap: () => _launchX(username),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    '@$username',
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                const Icon(
                                  Icons.open_in_new,
                                  size: 14,
                                  color: Colors.grey,
                                ),
                              ],
                            ),
                            if (summaryText != null)
                              Text(
                                summaryText,
                                key: const ValueKey('account_media_summary'),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.grey[400],
                                  fontWeight: FontWeight.normal,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                          ],
                        ),
                      );
                    },
                  ),
            actions: [
              if (isSelectionMode && gistId != null) ...[
                IconButton(
                  icon: const Icon(Icons.select_all),
                  tooltip: l10n.selectAll,
                  onPressed: () {
                    final visible = _visibleItemsFor(
                      _loadedItems[username] ?? const [],
                    );
                    vm.selectAll(visible.map((e) => e.id));
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.delete, color: Colors.redAccent),
                  onPressed: () => _showDeleteConfirmDialog(username),
                ),
              ] else ...[
                Builder(
                  builder: (context) {
                    final entry = vm.getUserGistEntry(username);
                    final isFullClassified = entry?.isFullClassified ?? false;
                    final isFullFetched =
                        (entry?.isFullFetched ?? false) || isFullClassified;
                    final isFav = vm.isFavorite(username);
                    // UserCard と統一: ピン留めはお気に入りアカウントのみ排他表示
                    final isPinned = isFav && vm.isPinned(username);
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isFullFetched)
                          Tooltip(
                            message: isFullClassified
                                ? l10n.tooltipFullClassifiedBadge
                                : l10n.tooltipFullFetchedBadge,
                            triggerMode: TooltipTriggerMode.tap,
                            child: Padding(
                              key: ValueKey('account_full_fetched_badge_$username'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 8,
                              ),
                              child: Icon(
                                Icons.verified,
                                color: isFullClassified
                                    ? Colors.greenAccent
                                    : Colors.orangeAccent,
                                size: 20,
                              ),
                            ),
                          ),
                        Tooltip(
                          message: isPinned
                              ? l10n.tooltipStatusPinned
                              : (isFav
                                  ? l10n.tooltipStatusFavorite
                                  : l10n.tooltipStatusNotFavorite),
                          child: InkResponse(
                            key: ValueKey('account_status_action_$username'),
                            radius: 20,
                            onTap: () => vm.toggleFavorite(username),
                            onLongPress: () => togglePinAccountWithFavorite(
                              context,
                              vm,
                              username,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: Icon(
                                isPinned
                                    ? Icons.push_pin
                                    : (isFav
                                        ? Icons.favorite
                                        : Icons.favorite_border),
                                color: isPinned
                                    ? Colors.amber
                                    : (isFav ? Colors.redAccent : null),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.menu),
                  onSelected: (value) {
                    switch (value) {
                      case 'append':
                        if (canFetchUser) {
                          _handleAppend(username);
                        }
                        break;
                      case 'toggle_pin':
                        togglePinAccountWithFavorite(context, vm, username);
                        break;
                      case 'refresh_urls':
                        if (canRefreshUrls) {
                          confirmAndQueueUrlRefresh(
                            context,
                            targetLabel: '@$username',
                            usernames: [username],
                          );
                        }
                        break;
                      case 'random_all':
                        _openAccountRandomMode(username, videosOnly: false);
                        break;
                      case 'random_video':
                        _openAccountRandomMode(username, videosOnly: true);
                        break;
                      case 'select_all':
                        final visible = _visibleItemsFor(
                          _loadedItems[username] ?? const [],
                        );
                        vm.selectAll(visible.map((e) => e.id));
                        break;
                      case 'grid_columns':
                        showGridColumnsDialog(context, isAccountGallery: true);
                        break;
                      case 'row_height':
                        showRowHeightDialog(context);
                        break;
                      case 'random_view_mode':
                        showRandomViewModeDialog(context);
                        break;
                      case 'random_date_filter':
                        showRandomDateFilterDialog(context);
                        break;
                      case 'clear_unavailable':
                        vm.clearUnavailable(username).then((ok) {
                          if (ok && context.mounted) {
                            showToastNotification(
                              context,
                              l10n.clearedUnavailableSuccess(username),
                              icon: Icons.restore,
                            );
                          }
                        });
                        break;
                      case 'delete_user':
                        _confirmDeleteUser(username);
                        break;
                    }
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem(
                      value: 'append',
                      enabled: canFetchUser,
                      child: Row(
                        children: [
                          Icon(
                            Icons.add,
                            color: canFetchUser ? null : disabledColor,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            l10n.fetchImages,
                            style: canFetchUser
                                ? null
                                : TextStyle(color: disabledColor),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'toggle_pin',
                      child: Builder(
                        builder: (context) {
                          final isPinned = vm.isFavorite(username) &&
                              vm.isPinned(username);
                          return Row(
                            children: [
                              Icon(
                                isPinned
                                    ? Icons.push_pin
                                    : Icons.push_pin_outlined,
                                color: isPinned ? Colors.amber : null,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  isPinned
                                      ? l10n.tooltipUnpin
                                      : l10n.tooltipPinToTop,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                    if (canRefreshUrls)
                      PopupMenuItem(
                        value: 'refresh_urls',
                        child: Row(
                          children: [
                            const Icon(Icons.sync),
                            const SizedBox(width: 8),
                            Text(l10n.refreshMediaUrls),
                          ],
                        ),
                      ),
                    PopupMenuItem(
                      value: 'random_all',
                      child: Row(
                        children: [
                          const Icon(Icons.shuffle),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              l10n.randomSelectionAll,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'random_video',
                      child: Row(
                        children: [
                          const Icon(Icons.videocam_outlined),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              l10n.randomSelectionVideos,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_visibleItemsFor(_loadedItems[username] ?? const [])
                        .isNotEmpty)
                      PopupMenuItem(
                        value: 'select_all',
                        child: Row(
                          children: [
                            const Icon(Icons.select_all),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                l10n.selectAll,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    buildGridColumnsMenuItem(context),
                    buildRowHeightMenuItem(context),
                    buildRandomViewModeMenuItem(context),
                    buildRandomDateFilterMenuItem(context),
                    if (vm.isUnavailable(username))
                      PopupMenuItem(
                        value: 'clear_unavailable',
                        child: Row(
                          children: [
                            const Icon(Icons.restore),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                l10n.clearUnavailable,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'delete_user',
                      child: Row(
                        children: [
                          const Icon(Icons.close, color: Colors.redAccent),
                          const SizedBox(width: 8),
                          Text(
                            l10n.tooltipDeleteUser,
                            style: const TextStyle(color: Colors.redAccent),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
          body: PageView.builder(
            controller: _pageController,
            onPageChanged: _onPageChanged,
            itemCount: widget.usernames.length,
            itemBuilder: (context, index) {
              final uname = widget.usernames[index];
              final isLoadingPage = _loading[uname] ?? false;
              final rawItems = _loadedItems[uname];

              if (isLoadingPage || rawItems == null) {
                return const Center(child: CircularProgressIndicator());
              }
              final items = _visibleItemsFor(rawItems);
              if (items.isEmpty) {
                return Center(child: Text(l10n.noPostsFound));
              }
              return TweetGridView(
                items: items,
                selectedIds: vm.selectedIds,
                scrollController: _controllerFor(uname),
                onNavigatePreviousAccount: _navigateToPreviousAccount,
                onNavigateNextAccount: _navigateToNextAccount,
                hasPreviousAccount: index > 0,
                hasNextAccount: index < widget.usernames.length - 1,
                username: uname,
                userGistId: vm.getGistIdForUser(uname) ?? widget.userGistIds[index],
                isFilteredSubset: widget.categoryFilter != null,
                onItemDeleted: (deletedId, _) =>
                    _handleSingleItemDeleted(uname, deletedId),
                onUserEmptied: () {
                  if (mounted) Navigator.pop(context);
                },
              );
            },
          ),
        );
      },
    );
  }
}
