import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../l10n/app_localizations.dart';
import '../../models/account_badge_filter.dart';
import '../../models/account_following_filter.dart';
import '../../models/data_source.dart';
import '../../models/gallery_tab.dart';
import '../../models/tweet_item.dart';
import '../../utils/date_helper.dart';
import '../../viewmodels/gallery_viewmodel.dart';
import 'components/account_status_actions.dart';
import 'components/dialog_helpers.dart';
import 'components/tweet_grid_view.dart';
import 'components/user_card.dart';
import 'user_gallery_swipe_page.dart';
import 'latest_gallery_feed_page.dart';
import 'random_gallery_swipe_page.dart';
import 'user_search_results_page.dart';

/// [JA] メインギャラリー画面（お気に入り・ユーザー一覧・Gist連携）
/// [EN] Main gallery screen (Favorites, Users list, Gist synchronization)
class GalleryPage extends StatefulWidget {
  final List<TweetItem>? initialItems;
  final String? title;

  /// ユーザーGistから開いた場合のGist ID（Append/Delete時に使用）
  final String? userGistId;

  /// ユーザーGistから開いた場合のユーザー名（Append/Delete時に使用）
  final String? userGistUsername;

  const GalleryPage({
    super.key,
    this.initialItems,
    this.title,
    this.userGistId,
    this.userGistUsername,
  });

  @override
  State<GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends State<GalleryPage> {
  final ScrollController _gridController = ScrollController();
  final ScrollController _pinnedGridController = ScrollController();
  final ScrollController _favGridController = ScrollController();
  final ScrollController _othersGridController = ScrollController();
  final ScrollController _candidateGridController = ScrollController();
  final ScrollController _unavailableGridController = ScrollController();
  final ScrollController _catRealGridController = ScrollController();
  final ScrollController _catAnimeGridController = ScrollController();
  final ScrollController _catOtherGridController = ScrollController();
  static const int _kLoopCenter = 2520; // 1〜10 すべての最小公倍数 (2520)
  late final PageController _pageController;
  GalleryTab _currentTab = GalleryTab.pinned;
  AccountBadgeFilter _badgeFilter = AccountBadgeFilter.all;
  AccountFollowingFilter _followingFilter = AccountFollowingFilter.all;
  List<TweetItem>? _localItems; // Append後の再フィルタ結果を保持

  bool _supportsBadgeFilter(GalleryTab tab) =>
      tab != GalleryTab.candidates && tab != GalleryTab.unavailable;

  bool _supportsLatestFeed(GalleryTab tab) =>
      tab != GalleryTab.candidates && tab != GalleryTab.unavailable;

  bool _isFollowingFilterActive(GalleryViewModel vm) =>
      _followingFilter != AccountFollowingFilter.all &&
      vm.currentSource == DataSource.x;

  bool _matchesFollowingFilter(GalleryViewModel vm, String username) =>
      !_isFollowingFilterActive(vm) ||
      _followingFilter.matches(isFollowing: vm.isFollowing(username));

  bool _matchesBadgeFilter(GalleryViewModel vm, String username) =>
      _badgeFilter.matches(vm.getUserGistEntry(username));

  String _resolveEmptyMessage(
    GalleryViewModel vm,
    AppLocalizations l10n, {
    required bool badgeActive,
    required String fallback,
  }) {
    final followingActive = _isFollowingFilterActive(vm);
    if (badgeActive && followingActive) {
      return l10n.noAccountsMatchingFilters;
    }
    if (followingActive) {
      return _followingFilter == AccountFollowingFilter.following
          ? l10n.noAccountsMatchingFollowingFilter
          : l10n.noAccountsMatchingNotFollowingFilter;
    }
    if (badgeActive) {
      return l10n.noAccountsMatchingBadgeFilter;
    }
    return fallback;
  }

  Future<void> _showFollowingFilterDialog() async {
    final l10n = AppLocalizations.of(context);
    final selected = await showDialog<AccountFollowingFilter>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(l10n.followingFilterLabel),
        children: AccountFollowingFilter.values.map((filter) {
          final isSelected = _followingFilter == filter;
          final (IconData icon, Color? color) = switch (filter) {
            AccountFollowingFilter.all => (Icons.people_outline, null),
            AccountFollowingFilter.following => (
              Icons.how_to_reg,
              Colors.lightBlueAccent,
            ),
            AccountFollowingFilter.notFollowing => (
              Icons.person_outline,
              Colors.orangeAccent,
            ),
          };
          return SimpleDialogOption(
            key: ValueKey('following_filter_option_${filter.name}'),
            onPressed: () => Navigator.pop(dialogContext, filter),
            child: Row(
              children: [
                Icon(icon, size: 20, color: color),
                const SizedBox(width: 12),
                Expanded(child: Text(filter.localizedLabel(l10n))),
                if (isSelected)
                  Icon(
                    Icons.check,
                    size: 18,
                    color: Theme.of(dialogContext).colorScheme.primary,
                  ),
              ],
            ),
          );
        }).toList(),
      ),
    );
    if (selected != null && selected != _followingFilter && mounted) {
      setState(() => _followingFilter = selected);
    }
  }

  @override
  void initState() {
    super.initState();
    _pageController = PageController(initialPage: _kLoopCenter);
    if (widget.initialItems != null) {
      // フィルタ済みサブギャラリー：ViewModelには触れず直接表示
    } else {
      _handleInitialLoad();
    }
  }

  @override
  void dispose() {
    _gridController.dispose();
    _pageController.dispose();
    _pinnedGridController.dispose();
    _favGridController.dispose();
    _othersGridController.dispose();
    _candidateGridController.dispose();
    _unavailableGridController.dispose();
    _catRealGridController.dispose();
    _catAnimeGridController.dispose();
    _catOtherGridController.dispose();
    super.dispose();
  }

  Future<void> _handleInitialLoad() async {
    final vm = context.read<GalleryViewModel>();
    final found = await vm.handleInitialLoad();
    if (!found && mounted) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _showPasswordDialog(),
      );
    }
    if (found) {
      _restoreScrollPosition();
      _applyInitialTab();
    }
  }

  void _applyInitialTab() {
    final t = Uri.base.queryParameters['t'];
    if (t == null) return;
    final targetTab = GalleryTab.fromQueryParam(t);
    if (targetTab == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final visibleTabs = context.read<GalleryViewModel>().visibleGalleryTabs;
      final page = visibleTabs.indexOf(targetTab);
      if (page < 0) return;
      if (visibleTabs.length > 1 && _pageController.hasClients) {
        final currentRaw = _pageController.page?.round() ?? _kLoopCenter;
        final currentLogical = _toLogicalTabIndex(
          currentRaw,
          visibleTabs.length,
        );
        final target = currentRaw - currentLogical + page;
        _pageController.jumpToPage(target);
      }
      setState(() => _currentTab = targetTab);
    });
  }

  void _restoreScrollPosition() async {
    final vm = context.read<GalleryViewModel>();
    final index = await vm.getSavedScrollIndex();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (index != null && _gridController.hasClients) {
        final position = (index / 3) * (MediaQuery.of(context).size.width / 3);
        _gridController.jumpTo(
          position.clamp(0.0, _gridController.position.maxScrollExtent),
        );
      }
    });
  }

  // --- ダイアログ系（BuildContext必要なのでウィジェットに残す） ---

  void _showPasswordDialog({bool canCancel = false}) {
    final l10n = AppLocalizations.of(context);
    String gistIdInput = "";

    void handleUnlock() {
      Navigator.pop(context);
      if (gistIdInput.isNotEmpty) {
        _loadAndRestore(gistIdInput);
      } else {
        showErrorSnackBar(context, l10n.enterGistIdError);
        if (mounted) _showPasswordDialog(canCancel: canCancel);
      }
    }

    showDialog(
      context: context,
      barrierDismissible: canCancel,
      builder: (context) => AlertDialog(
        title: Text(l10n.unlockGalleryTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l10n.enterGistIdPrompt),
            const SizedBox(height: 10),
            TextField(
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                labelText: l10n.gistIdLabel,
              ),
              onChanged: (value) => gistIdInput = value,
              onSubmitted: (_) => handleUnlock(),
            ),
          ],
        ),
        actions: [
          if (canCancel)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.cancel),
            ),
          TextButton(onPressed: handleUnlock, child: Text(l10n.unlock)),
        ],
      ),
    );
  }

  Future<void> _loadAndRestore(String gistId) async {
    final vm = context.read<GalleryViewModel>();
    await vm.loadGallery(gistId);
    if (!mounted) return;
    if (vm.status == GalleryStatus.error) {
      showErrorSnackBar(context, vm.errorMessage);
      _showPasswordDialog(canCancel: true);
    } else {
      _restoreScrollPosition();
    }
  }

  // --- お気に入り Gist 保存・読込 ---

  Future<void> _saveFavoritesToGist() async {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    showProgressDialog(context, message: l10n.savingToGist);

    final gistId = await vm.saveFavoritesToGist();
    if (!mounted) return;
    Navigator.pop(context);

    if (gistId != null) {
      final excludedCount = vm.lastAutoUnfavoritedExcludedCount;
      if (excludedCount > 0) {
        showToastNotification(
          context,
          l10n.autoUnfavoritedSyncedNotice(excludedCount),
          icon: Icons.sync,
        );
      }
      showDialog(
        context: context,
        builder: (_) => AlertDialog(
          title: Text(l10n.saveCompleted),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.saveGistIdNote),
              const SizedBox(height: 8),
              SelectableText(
                gistId,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.ok),
            ),
          ],
        ),
      );
    } else {
      final msg = vm.errorMessage.isNotEmpty
          ? vm.errorMessage
          : l10n.saveFailed;
      showErrorSnackBar(context, msg);
    }
  }

  Future<void> _loadFavoritesFromGist() async {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    final savedId = await vm.loadFavoritesGistId();

    if (!mounted) return;
    final controller = TextEditingController(text: savedId ?? '');
    final gistId = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.loadFromGistTitle),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(
            labelText: l10n.gistIdLabel,
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (_) => Navigator.pop(context, controller.text),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.cancel),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(l10n.load),
          ),
        ],
      ),
    );
    controller.dispose();

    if (gistId == null || gistId.trim().isEmpty || !mounted) return;

    showProgressDialog(context, message: l10n.loadingFromGist);

    final success = await vm.loadFavoritesFromGist(gistId.trim());
    if (!mounted) return;
    Navigator.pop(context);

    if (success) {
      showSuccessSnackBar(context, l10n.loadedFavoritesSuccess);
    } else {
      showErrorSnackBar(context, l10n.loadFailedCheckId);
    }
  }

  // --- Append 関連 ---

  Future<void> _handleAppend({String? user}) =>
      queueUserWithConfigDialog(context, user ?? '');

  Future<void> _showDeleteConfirmDialog() async {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    final count = vm.selectedCount;

    if (!await showDeleteConfirmDialog(context, count) || !mounted) return;

    showProgressDialog(context);

    final currentItems = _localItems ?? widget.initialItems ?? [];
    final deletedIds = Set<String>.from(vm.selectedIds); // 削除前にキャプチャ

    int? remainingCount;
    if (widget.userGistId != null && widget.userGistUsername != null) {
      // ユーザーGist削除
      remainingCount = await vm.deleteSelectedFromUserGist(
        widget.userGistId!,
        widget.userGistUsername!,
        currentItems,
      );
    }

    if (mounted) Navigator.pop(context); // 処理中ダイアログを閉じる

    if (remainingCount != null) {
      if (remainingCount == 0 && widget.userGistUsername != null) {
        // ポストがなくなったユーザーをマスターGistから削除して画面を閉じる
        await vm.removeUserFromMaster(widget.userGistUsername!);
        if (mounted) Navigator.pop(context);
      } else {
        // 削除済みアイテムを _localItems から除外
        setState(() {
          _localItems = currentItems
              .where((item) => !deletedIds.contains(item.id))
              .toList();
        });
      }
      if (mounted) {
        showSuccessSnackBar(context, l10n.deletedCount(count));
      }
    } else if (mounted) {
      showErrorSnackBar(context, vm.errorMessage);
    }
  }

  Future<void> _confirmDeleteUser(String username) =>
      confirmAndDeleteUser(context, username);

  Future<void> _handleSearchUser() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const UserSearchResultsPage(),
      ),
    );
  }

  Future<void> _handleSwitchDataSource(DataSource newSource) async {
    final vm = context.read<GalleryViewModel>();
    if (vm.currentSource == newSource) return;
    final l10n = AppLocalizations.of(context);
    final loaded = await vm.switchSource(newSource);
    if (!mounted) return;
    if (loaded) {
      if (vm.status == GalleryStatus.error) {
        showErrorSnackBar(context, vm.errorMessage);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.switchedDataSource(newSource.displayName)),
            duration: const Duration(seconds: 2),
          ),
        );
        _restoreScrollPosition();
      }
    } else {
      _showPasswordDialog(canCancel: true);
    }
  }

  // --- 外部連携 ---
  Future<void> _launchX(String username) {
    final source = context.read<GalleryViewModel>().currentSource;
    return launchExternalUrl(context, source.profileUrl(username));
  }

  @override
  Widget build(BuildContext context) {
    final vm = context.watch<GalleryViewModel>();

    // フィルタ済みサブギャラリー：アイテムは静的リスト（Append後は _localItems）
    if (widget.initialItems != null) {
      final baseItems = _localItems ?? widget.initialItems!;
      return _buildScaffold(
        items: baseItems,
        userName: '',
        isAuthenticated: true,
        isSelectionMode: vm.isSelectionMode,
        selectedIds: vm.selectedIds,
      );
    }

    // ルートギャラリー：メイン / お気に入り を PageView で切り替え
    final isAuthenticated = vm.status == GalleryStatus.authenticated ||
        (vm.status == GalleryStatus.loading && vm.items.isNotEmpty);
    return _buildRootScaffold(vm, isAuthenticated);
  }

  int _toLogicalTabIndex(int rawPage, int tabCount) =>
      ((rawPage % tabCount) + tabCount) % tabCount;

  Widget _buildDataSourceButton(GalleryViewModel vm, AppLocalizations l10n) {
    final Color badgeFill;
    final Color badgeBorder;
    switch (vm.currentSource) {
      case DataSource.instagram:
        badgeFill = Colors.pinkAccent.withValues(alpha: 0.22);
        badgeBorder = Colors.pinkAccent;
        break;
      case DataSource.tiktok:
        badgeFill = Colors.cyanAccent.withValues(alpha: 0.22);
        badgeBorder = Colors.cyanAccent;
        break;
      case DataSource.x:
        badgeFill = Colors.white12;
        badgeBorder = Colors.white30;
        break;
    }

    return PopupMenuButton<DataSource>(
      tooltip: l10n.tooltipSwitchDataSource,
      onSelected: _handleSwitchDataSource,
      itemBuilder: (_) => DataSource.values
          .map(
            (source) => CheckedPopupMenuItem<DataSource>(
              value: source,
              checked: vm.currentSource == source,
              child: Text(source.displayName),
            ),
          )
          .toList(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: badgeFill,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: badgeBorder),
          ),
          child: Text(
            vm.currentSource.shortLabel,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ),
      ),
    );
  }

  /// [JA] AppBar 用のバッジフィルタードロップダウンメニュー
  /// [EN] AppBar dropdown menu for filtering accounts by badge status
  Widget _buildBadgeFilterButton(AppLocalizations l10n) {
    final IconData buttonIcon;
    final Color iconColor;
    final Color fill;
    final Color border;
    switch (_badgeFilter) {
      case AccountBadgeFilter.green:
        buttonIcon = Icons.verified;
        iconColor = Colors.greenAccent;
        fill = Colors.greenAccent.withValues(alpha: 0.2);
        border = Colors.greenAccent;
        break;
      case AccountBadgeFilter.orange:
        buttonIcon = Icons.verified;
        iconColor = Colors.orangeAccent;
        fill = Colors.orangeAccent.withValues(alpha: 0.2);
        border = Colors.orangeAccent;
        break;
      case AccountBadgeFilter.none:
        buttonIcon = Icons.radio_button_unchecked;
        iconColor = Colors.white70;
        fill = Colors.white12;
        border = Colors.white54;
        break;
      case AccountBadgeFilter.all:
        buttonIcon = Icons.filter_list;
        iconColor = Colors.white70;
        fill = Colors.white12;
        border = Colors.white30;
        break;
    }

    IconData optionIcon(AccountBadgeFilter filter) {
      switch (filter) {
        case AccountBadgeFilter.all:
          return Icons.filter_list;
        case AccountBadgeFilter.green:
        case AccountBadgeFilter.orange:
          return Icons.verified;
        case AccountBadgeFilter.none:
          return Icons.radio_button_unchecked;
      }
    }

    Color optionIconColor(AccountBadgeFilter filter) {
      switch (filter) {
        case AccountBadgeFilter.all:
          return Colors.white70;
        case AccountBadgeFilter.green:
          return Colors.greenAccent;
        case AccountBadgeFilter.orange:
          return Colors.orangeAccent;
        case AccountBadgeFilter.none:
          return Colors.grey;
      }
    }

    return PopupMenuButton<AccountBadgeFilter>(
      key: const ValueKey('badge_filter_menu_button'),
      tooltip: l10n.tooltipBadgeFilter,
      initialValue: _badgeFilter,
      onSelected: (filter) {
        if (filter == _badgeFilter) return;
        setState(() => _badgeFilter = filter);
      },
      itemBuilder: (context) => AccountBadgeFilter.values
          .map(
            (filter) => CheckedPopupMenuItem<AccountBadgeFilter>(
              key: ValueKey('badge_filter_option_${filter.name}'),
              value: filter,
              checked: _badgeFilter == filter,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    optionIcon(filter),
                    size: 16,
                    color: optionIconColor(filter),
                  ),
                  const SizedBox(width: 8),
                  Text(filter.localizedLabel(l10n)),
                ],
              ),
            ),
          )
          .toList(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(buttonIcon, size: 15, color: iconColor),
              const Icon(Icons.arrow_drop_down, size: 15, color: Colors.white70),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTabContent(
    GalleryViewModel vm,
    GalleryTab tab,
    List<TweetItem> pinnedFavoriteItems,
    List<TweetItem> unpinnedFavoriteItems,
  ) {
    final Widget content;
    switch (tab) {
      case GalleryTab.pinned:
        content = _buildFavoritesGrid(
          pinnedFavoriteItems,
          vm.userGists,
          vm.favoriteUsers,
          vm.userPriorities,
          pinnedOnly: true,
        );
        break;
      case GalleryTab.favorites:
        content = _buildFavoritesGrid(
          unpinnedFavoriteItems,
          vm.userGists,
          vm.favoriteUsers,
          vm.userPriorities,
          pinnedOnly: false,
        );
        break;
      case GalleryTab.others:
        content = _buildUserGroupedGrid(
          vm.items,
          vm.userGists,
          vm.favoriteUsers,
          vm.userPriorities,
          isOthersView: true,
        );
        break;
      case GalleryTab.users:
        content = _buildUserGroupedGrid(
          vm.items,
          vm.userGists,
          vm.favoriteUsers,
          vm.userPriorities,
          isCandidateView: false,
        );
        break;
      case GalleryTab.candidates:
        content = _buildUserGroupedGrid(
          vm.items,
          vm.userGists,
          vm.favoriteUsers,
          vm.userPriorities,
          isCandidateView: true,
        );
        break;
      case GalleryTab.unavailable:
        content = _buildUserGroupedGrid(
          vm.items,
          vm.userGists,
          vm.favoriteUsers,
          vm.userPriorities,
          isUnavailableView: true,
        );
        break;
      case GalleryTab.catReal:
      case GalleryTab.catAnime:
      case GalleryTab.catOther:
        content = _buildMediaCategoryGrid(vm, tab);
        break;
    }
    return RefreshIndicator(
      onRefresh: () => context.read<GalleryViewModel>().reloadGallery(),
      child: content,
    );
  }

  Widget _buildRootScaffold(GalleryViewModel vm, bool isAuthenticated) {
    final visibleTabs = vm.visibleGalleryTabs;
    final effectiveTab = visibleTabs.contains(_currentTab)
        ? _currentTab
        : visibleTabs.first;
    final effectiveIndex = visibleTabs.indexOf(effectiveTab);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_currentTab != effectiveTab) {
        setState(() => _currentTab = effectiveTab);
      }
      if (visibleTabs.length > 1 && _pageController.hasClients) {
        final currentRaw =
            _pageController.page?.round() ?? (_kLoopCenter + effectiveIndex);
        final currentLogical = _toLogicalTabIndex(
          currentRaw,
          visibleTabs.length,
        );
        if (currentLogical != effectiveIndex) {
          final target = currentRaw - currentLogical + effectiveIndex;
          _pageController.jumpToPage(target);
        }
      }
    });

    final l10n = AppLocalizations.of(context);
    final isFavPage =
        effectiveTab == GalleryTab.pinned ||
        effectiveTab == GalleryTab.favorites;
    final pinnedFavoriteItems = <TweetItem>[];
    final unpinnedFavoriteItems = <TweetItem>[];
    for (final item in vm.items) {
      final key = item.extractedUsername;
      if (key == null || !vm.isFavorite(key) || vm.isUnavailable(key)) continue;
      if (vm.isPinned(key)) {
        pinnedFavoriteItems.add(item);
      } else {
        unpinnedFavoriteItems.add(item);
      }
    }

    final currentTitle = vm.isSelectionMode
        ? l10n.selectedCount(vm.selectedIds.length)
        : effectiveTab.localizedTitle(l10n);

    // モバイルブラウザのスワイプbackでアプリが終了しないよう、
    // ルートページでは pop を無効化する。
    return PopScope(
      canPop: false,
      child: Scaffold(
        appBar: AppBar(
          leading: vm.isSelectionMode
              ? IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () =>
                      context.read<GalleryViewModel>().clearSelection(),
                )
              : null,
          title: Text(currentTitle),
          actions: [
            if (!vm.isSelectionMode) ...[
              _buildDataSourceButton(vm, l10n),
              if (_supportsBadgeFilter(effectiveTab))
                _buildBadgeFilterButton(l10n),
              if (isFavPage)
                IconButton(
                  icon: const Icon(Icons.cloud_upload),
                  tooltip: l10n.tooltipSaveToGist,
                  onPressed: _saveFavoritesToGist,
                ),
              IconButton(
                icon: const Icon(Icons.search),
                tooltip: l10n.userSearch,
                onPressed: _handleSearchUser,
              ),
              IconButton(
                icon: vm.status == GalleryStatus.loading
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.refresh),
                tooltip: l10n.reload,
                onPressed: vm.status == GalleryStatus.loading
                    ? null
                    : () => context.read<GalleryViewModel>().reloadGallery(),
              ),
              PopupMenuButton<String>(
                icon: _isFollowingFilterActive(vm)
                    ? Stack(
                        clipBehavior: Clip.none,
                        children: [
                          const Icon(Icons.menu),
                          Positioned(
                            right: -2,
                            top: -2,
                            child: SizedBox(
                              width: 8,
                              height: 8,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: _followingFilter ==
                                          AccountFollowingFilter.following
                                      ? Colors.lightBlueAccent
                                      : Colors.orangeAccent,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                          ),
                        ],
                      )
                    : const Icon(Icons.menu),
                onSelected: (value) {
                  switch (value) {
                    case 'key':
                      _showPasswordDialog(canCancel: true);
                      break;
                    case 'load_favorites':
                      _loadFavoritesFromGist();
                      break;
                    case 'refresh_urls':
                      _handleRefreshCurrentTabUrls();
                      break;
                    case 'search_user':
                      _handleSearchUser();
                      break;
                    case 'latest_all':
                      _openCurrentTabLatestFeed(videosOnly: false);
                      break;
                    case 'latest_video':
                      _openCurrentTabLatestFeed(videosOnly: true);
                      break;
                    case 'random_all':
                      _openCurrentTabRandomMode(videosOnly: false);
                      break;
                    case 'random_video':
                      _openCurrentTabRandomMode(videosOnly: true);
                      break;
                    case 'following_filter':
                      _showFollowingFilterDialog();
                      break;
                    case 'grid_columns':
                      showGridColumnsDialog(context);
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
                    case 'visible_galleries':
                      showVisibleGalleriesDialog(context);
                      break;
                    case 'allow_mobile_without_prompt':
                      vm.setAllowMobileWithoutPrompt(
                        !vm.allowMobileWithoutPrompt,
                      );
                      break;
                  }
                },
                itemBuilder: (context) => [
                  if (_supportsLatestFeed(effectiveTab)) ...[
                    PopupMenuItem(
                      value: 'latest_all',
                      child: ListTile(
                        leading: const Icon(Icons.schedule),
                        title: Text(l10n.latestFeedAll),
                        dense: true,
                      ),
                    ),
                    PopupMenuItem(
                      value: 'latest_video',
                      child: ListTile(
                        leading: const Icon(Icons.video_library_outlined),
                        title: Text(l10n.latestFeedVideos),
                        dense: true,
                      ),
                    ),
                  ],
                  PopupMenuItem(
                    value: 'random_all',
                    child: ListTile(
                      leading: const Icon(Icons.shuffle),
                      title: Text(l10n.randomSelectionAll),
                      dense: true,
                    ),
                  ),
                  PopupMenuItem(
                    value: 'random_video',
                    child: ListTile(
                      leading: const Icon(Icons.videocam_outlined),
                      title: Text(l10n.randomSelectionVideos),
                      dense: true,
                    ),
                  ),
                  PopupMenuItem(
                    value: 'search_user',
                    child: ListTile(
                      leading: const Icon(Icons.person_search),
                      title: Text(l10n.userSearch),
                      dense: true,
                    ),
                  ),
                  if (isFavPage)
                    PopupMenuItem(
                      value: 'load_favorites',
                      child: ListTile(
                        leading: const Icon(Icons.cloud_download),
                        title: Text(l10n.tooltipLoadFromGist),
                        dense: true,
                      ),
                    ),
                  if (vm.currentSource.supportsUrlRefresh)
                    PopupMenuItem(
                      value: 'refresh_urls',
                      child: ListTile(
                        leading: const Icon(Icons.sync),
                        title: Text(l10n.refreshMediaUrls),
                        dense: true,
                      ),
                    ),
                  PopupMenuItem(
                    value: 'key',
                    child: ListTile(
                      leading: const Icon(Icons.vpn_key_outlined),
                      title: Text(l10n.gistIdLabel),
                      dense: true,
                    ),
                  ),
                  const PopupMenuDivider(),
                  if (vm.currentSource == DataSource.x)
                    PopupMenuItem<String>(
                      key: const ValueKey('following_filter_menu_item'),
                      value: 'following_filter',
                      child: ListTile(
                        leading: Icon(
                          _followingFilter ==
                                  AccountFollowingFilter.notFollowing
                              ? Icons.person_outline
                              : Icons.how_to_reg,
                          color: _followingFilter ==
                                  AccountFollowingFilter.following
                              ? Colors.lightBlueAccent
                              : (_followingFilter ==
                                        AccountFollowingFilter.notFollowing
                                    ? Colors.orangeAccent
                                    : null),
                        ),
                        title: Text(l10n.followingFilterLabel),
                        subtitle: Text(
                          _followingFilter.localizedLabel(l10n),
                          style: const TextStyle(fontSize: 12),
                        ),
                        dense: true,
                      ),
                    ),
                  buildVisibleGalleriesMenuItem(context),
                  buildGridColumnsMenuItem(context),
                  buildRowHeightMenuItem(context),
                  buildRandomViewModeMenuItem(context),
                  buildRandomDateFilterMenuItem(context),
                  buildAllowMobileWithoutPromptMenuItem(context),
                ],
              ),
            ],
          ],
        ),
        body: !isAuthenticated
            ? Center(child: Text(l10n.waitingForAuthentication))
            : vm.items.isEmpty
            ? const Center(child: CircularProgressIndicator())
            : visibleTabs.length == 1
            ? _buildTabContent(
                vm,
                visibleTabs.first,
                pinnedFavoriteItems,
                unpinnedFavoriteItems,
              )
            : PageView.builder(
                controller: _pageController,
                onPageChanged: (rawPage) {
                  final logicalIndex = _toLogicalTabIndex(
                    rawPage,
                    visibleTabs.length,
                  );
                  final nextTab = visibleTabs[logicalIndex];
                  if (_currentTab != nextTab) {
                    setState(() => _currentTab = nextTab);
                  }
                },
                itemBuilder: (context, index) {
                  final logicalIndex = _toLogicalTabIndex(
                    index,
                    visibleTabs.length,
                  );
                  return _buildTabContent(
                    vm,
                    visibleTabs[logicalIndex],
                    pinnedFavoriteItems,
                    unpinnedFavoriteItems,
                  );
                },
              ),
      ),
    );
  }

  Widget _buildScaffold({
    required List<TweetItem> items,
    required String userName,
    required bool isAuthenticated,
    required bool isSelectionMode,
    required Set<String> selectedIds,
  }) {
    final l10n = AppLocalizations.of(context);
    final currentSource = context.select<GalleryViewModel, DataSource>(
      (vm) => vm.currentSource,
    );
    final canFetchUser = currentSource.supportsUserFetch;
    final String currentTitle = widget.title ?? '';
    final bool isUserFilter = currentTitle.contains('@');

    String displayTitle = widget.title ?? 'PostGallery';

    String twitterId = displayTitle.startsWith('@')
        ? displayTitle.replaceFirst('@', '')
        : (isUserFilter
              ? currentTitle
                    .substring(currentTitle.indexOf('@'))
                    .replaceFirst('@', '')
              : '');

    final bool showLinkButton =
        isUserFilter || displayTitle.startsWith('@');

    return Scaffold(
      appBar: AppBar(
        leading: isSelectionMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: () =>
                    context.read<GalleryViewModel>().clearSelection(),
              )
            : null,
        title: isSelectionMode
            ? Text(l10n.selectedCount(selectedIds.length))
            : (showLinkButton
                  ? GestureDetector(
                      onTap: () => _launchX(twitterId),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              displayTitle,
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
                    )
                  : Text(displayTitle)),
        actions: [
          if (isSelectionMode && widget.userGistId != null)
            IconButton(
              icon: const Icon(Icons.delete, color: Colors.redAccent),
              onPressed: _showDeleteConfirmDialog,
            )
          else if (isUserFilter) ...[
            if (widget.userGistUsername != null) ...[
              Consumer<GalleryViewModel>(
                builder: (context, vm, _) => AccountStatusActions(
                  vm: vm,
                  username: widget.userGistUsername!,
                ),
              ),
            ],
            IconButton(
              icon: const Icon(Icons.add),
              tooltip: canFetchUser
                  ? l10n.add
                  : l10n.userFetchUnsupported(currentSource.displayName),
              onPressed: canFetchUser
                  ? () => _handleAppend(
                        user: twitterId,
                      )
                  : null,
            ),
          ],
        ],
      ),
      body: !isAuthenticated
          ? Center(child: Text(l10n.waitingForAuthentication))
          : (items.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : TweetGridView(
                    items: items,
                    selectedIds: selectedIds,
                    scrollController: _gridController,
                    username: widget.userGistUsername,
                    userGistId: widget.userGistId,
                    onItemDeleted: (deletedId, _) {
                      final currentItems =
                          _localItems ?? widget.initialItems ?? [];
                      setState(() {
                        _localItems = currentItems
                            .where((item) => item.id != deletedId)
                            .toList();
                      });
                    },
                    onUserEmptied: () {
                      if (widget.userGistUsername != null && mounted) {
                        Navigator.pop(context);
                      }
                    },
                  )),
    );
  }

  /// [JA] メインギャラリー表示順の比較関数
  /// 1. ピン留めされているグループ（priority_updated_at > 0）をピン留めされていないグループより優先して上に配置
  /// 2. ピン留め内外それぞれのグループ内において、「最新ポスト（代表アイテム）の時刻の新しい順（降順）」でソート
  /// 3. ポスト時刻が同一または判別不能な場合は元の登録順（降順）で比較
  int _compareUserEntries(
    MapEntry<String, List<TweetItem>> a,
    MapEntry<String, List<TweetItem>> b,
    Map<String, int> userPriorities,
    Map<String, int> originalIndex,
  ) {
    final isPinnedA = (userPriorities[a.key] ?? 0) > 0;
    final isPinnedB = (userPriorities[b.key] ?? 0) > 0;

    // 1. ピン留めグループと非ピン留めグループの分離
    if (isPinnedA != isPinnedB) {
      return isPinnedB ? 1 : -1;
    }

    // 2. ピン留め内外それぞれのグループ内で、最新ポスト（代表アイテム）の投稿日時の新しい順
    final thumbA = selectThumbnailTweetItem(a.value);
    final thumbB = selectThumbnailTweetItem(b.value);
    final tweetCmp = compareTweetsByNewest(thumbA, thumbB);
    if (tweetCmp != 0) return tweetCmp;

    // 3. 同一ポスト時刻の場合は元のインデックスで比較
    final idxA = originalIndex[a.key] ?? -1;
    final idxB = originalIndex[b.key] ?? -1;
    return idxB.compareTo(idxA);
  }

  Widget _buildScrollableEmptyPlaceholder(String message) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(
            child: Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.grey),
            ),
          ),
        ),
      ),
    );
  }

  /// [JA] ユーザーごとのグループ化＆ソート済みエントリを構築する共通ヘルパー
  /// [EN] Shared helper to group items by user and sort entries consistently
  List<MapEntry<String, List<TweetItem>>> _buildOrderedUserEntries({
    required List<TweetItem> items,
    required List<String> seedUsernames,
    required Map<String, int> userPriorities,
    required bool prioritizePinned,
    bool includeEmptySeedUsers = true,
    bool Function(String username)? userFilter,
  }) {
    final Map<String, List<TweetItem>> grouped = {};
    for (final item in items) {
      final key = item.extractedUsername ?? '_unknown';
      if (userFilter != null && !userFilter(key)) continue;
      grouped.putIfAbsent(key, () => []).add(item);
    }

    final Map<String, int> originalIndex = {
      for (int i = 0; i < seedUsernames.length; i++) seedUsernames[i]: i,
    };

    final List<MapEntry<String, List<TweetItem>>> entries = [];
    final Set<String> addedUsers = {};

    for (final username in seedUsernames) {
      if (userFilter != null && !userFilter(username)) continue;
      final userItems = grouped[username] ?? [];
      if (!includeEmptySeedUsers && userItems.isEmpty) continue;
      entries.add(MapEntry(username, userItems));
      addedUsers.add(username);
    }

    for (final entry in grouped.entries) {
      if (!addedUsers.contains(entry.key)) {
        entries.add(entry);
        addedUsers.add(entry.key);
      }
    }

    entries.sort((a, b) {
      if (prioritizePinned) {
        return _compareUserEntries(a, b, userPriorities, originalIndex);
      }
      final tweetCmp = compareTweetsByNewest(
        selectThumbnailTweetItem(a.value),
        selectThumbnailTweetItem(b.value),
      );
      if (tweetCmp != 0) return tweetCmp;
      final idxA = originalIndex[a.key] ?? -1;
      final idxB = originalIndex[b.key] ?? -1;
      return idxB.compareTo(idxA);
    });

    return entries;
  }

  /// [JA] UserCard グリッドの共通レンダラー（Favorites / Others / Users / Candidates 共通）
  /// [EN] Shared UserCardsGrid renderer
  Widget _buildUserCardsGrid({
    required List<MapEntry<String, List<TweetItem>>> entries,
    required ScrollController scrollController,
    required Set<String> favoriteUsers,
    required Map<String, int> userPriorities,
    bool forceFavorite = false,
    String? categoryFilter,
  }) {
    return UserCardsGrid(
      entries: entries,
      scrollController: scrollController,
      favoriteUsers: favoriteUsers,
      userPriorities: userPriorities,
      forceFavorite: forceFavorite,
      onUserTap: (username, scope) => _openUserGallery(
        username,
        scope: scope,
        categoryFilter: categoryFilter,
      ),
      onUserLongPress: _confirmDeleteUser,
    );
  }

  /// [JA] 画像分類カテゴリ（実写人物 / アニメ人物 / その他(画像)）のギャラリーを構築する
  /// [EN] Builds a gallery grid for a media classification category tab
  Widget _buildMediaCategoryGrid(GalleryViewModel vm, GalleryTab tab) {
    final category = tab.mediaCategory!;
    final rawEntries = _buildOrderedUserEntries(
      items: vm.items,
      seedUsernames: vm.userGists.keys.toList(),
      userPriorities: vm.userPriorities,
      prioritizePinned: true,
      userFilter: (u) =>
          !vm.isUnavailable(u) &&
          vm.hasMediaCategory(u, category) &&
          _matchesBadgeFilter(vm, u) &&
          _matchesFollowingFilter(vm, u),
    );

    if (rawEntries.isEmpty) {
      final l10n = AppLocalizations.of(context);
      return _buildScrollableEmptyPlaceholder(
        _resolveEmptyMessage(
          vm,
          l10n,
          badgeActive: _badgeFilter != AccountBadgeFilter.all,
          fallback: l10n.noCategoryPostsYet,
        ),
      );
    }

    // カテゴリ専用の代表サムネイルがある場合はカード表示用に差し替える
    final entries = rawEntries.map((entry) {
      final catThumb = vm.categoryThumbnailUrl(entry.key, category);
      if (catThumb == null || catThumb.isEmpty) return entry;
      if (entry.value.isNotEmpty) {
        final first = entry.value.first.copyWith(
          mediaUrls: [catThumb],
          videoUrls: const [],
        );
        return MapEntry(entry.key, [first, ...entry.value.skip(1)]);
      }
      return MapEntry(entry.key, [
        TweetItem(
          id: 'cat_thumb_${entry.key}_$category',
          fullText: '',
          createdAt: '',
          mediaUrls: [catThumb],
          username: entry.key,
          category: category,
        ),
      ]);
    }).toList();

    final controller = switch (tab) {
      GalleryTab.catReal => _catRealGridController,
      GalleryTab.catAnime => _catAnimeGridController,
      _ => _catOtherGridController,
    };

    return _buildUserCardsGrid(
      entries: entries,
      scrollController: controller,
      favoriteUsers: vm.favoriteUsers,
      userPriorities: vm.userPriorities,
      categoryFilter: category,
    );
  }

  /// ユーザーグループ化したグリッド（その他 / ユーザー / 候補 / 取得不可ギャラリー用）
  Widget _buildUserGroupedGrid(
    List<TweetItem> items,
    Map<String, String> userGists,
    Set<String> favoriteUsers,
    Map<String, int> userPriorities, {
    bool isCandidateView = false,
    bool isOthersView = false,
    bool isUnavailableView = false,
  }) {
    final vm = context.read<GalleryViewModel>();
    final entries = _buildOrderedUserEntries(
      items: items,
      seedUsernames: userGists.keys.toList(),
      userPriorities: userPriorities,
      prioritizePinned: isCandidateView,
      userFilter: (u) {
        if (!_matchesFollowingFilter(vm, u)) {
          return false;
        }
        if (isUnavailableView) {
          return vm.isUnavailable(u);
        }
        if (vm.isUnavailable(u)) {
          return false;
        }
        if (isCandidateView) {
          return !favoriteUsers.contains(u) && vm.isCandidate(u);
        }
        if (isOthersView) {
          return !favoriteUsers.contains(u) &&
              !vm.isCandidate(u) &&
              _matchesBadgeFilter(vm, u);
        }
        return !vm.isCandidate(u) && _matchesBadgeFilter(vm, u);
      },
    );

    final badgeActive = !isUnavailableView &&
        !isCandidateView &&
        _badgeFilter != AccountBadgeFilter.all;
    final followingActive = _isFollowingFilterActive(vm);
    if (entries.isEmpty &&
        (isCandidateView ||
            isOthersView ||
            isUnavailableView ||
            badgeActive ||
            followingActive)) {
      final l10n = AppLocalizations.of(context);
      return _buildScrollableEmptyPlaceholder(
        _resolveEmptyMessage(
          vm,
          l10n,
          badgeActive: badgeActive,
          fallback: isUnavailableView
              ? l10n.noUnavailableYet
              : (isCandidateView ? l10n.noCandidatesYet : l10n.noOthersYet),
        ),
      );
    }

    return _buildUserCardsGrid(
      entries: entries,
      scrollController: isUnavailableView
          ? _unavailableGridController
          : (isCandidateView
                ? _candidateGridController
                : (isOthersView ? _othersGridController : _gridController)),
      favoriteUsers: favoriteUsers,
      userPriorities: userPriorities,
    );
  }

  /// [JA] お気に入りギャラリー（pinnedOnly でピン留め済み／未ピン留めを分離）
  /// [EN] Favorites gallery split by pinned state
  Widget _buildFavoritesGrid(
    List<TweetItem> favoriteItems,
    Map<String, String> userGists,
    Set<String> favoriteUsers,
    Map<String, int> userPriorities, {
    required bool pinnedOnly,
  }) {
    if (favoriteItems.isEmpty) {
      final l10n = AppLocalizations.of(context);
      return _buildScrollableEmptyPlaceholder(
        pinnedOnly ? l10n.noPinnedFavoritesYet : l10n.noFavoritesYet,
      );
    }

    final vm = context.read<GalleryViewModel>();
    final entries = _buildOrderedUserEntries(
      items: favoriteItems,
      seedUsernames: favoriteUsers.toList(),
      userPriorities: userPriorities,
      prioritizePinned: false,
      includeEmptySeedUsers: false,
      userFilter: (u) =>
          _matchesBadgeFilter(vm, u) && _matchesFollowingFilter(vm, u),
    );

    final badgeActive = _badgeFilter != AccountBadgeFilter.all;
    if (entries.isEmpty && (badgeActive || _isFollowingFilterActive(vm))) {
      final l10n = AppLocalizations.of(context);
      return _buildScrollableEmptyPlaceholder(
        _resolveEmptyMessage(
          vm,
          l10n,
          badgeActive: badgeActive,
          fallback: pinnedOnly ? l10n.noPinnedFavoritesYet : l10n.noFavoritesYet,
        ),
      );
    }

    return _buildUserCardsGrid(
      entries: entries,
      scrollController:
          pinnedOnly ? _pinnedGridController : _favGridController,
      favoriteUsers: favoriteUsers,
      userPriorities: userPriorities,
      forceFavorite: true,
    );
  }

  List<String> _getAllUsernames(List<TweetItem> items) {
    final Set<String> usernames = {};
    for (final item in items) {
      final key = item.extractedUsername;
      if (key != null && key != '_unknown') {
        usernames.add(key);
      }
    }
    return usernames.toList();
  }

  Future<void> _openLatestFeedMode({
    required List<String> usernames,
    required String emptyMessage,
    required String tabTitle,
    required bool videosOnly,
    String? categoryFilter,
  }) async {
    final l10n = AppLocalizations.of(context);
    if (usernames.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(emptyMessage)),
        );
      }
      return;
    }

    final modeLabel = videosOnly ? l10n.latestFeedVideos : l10n.latestFeedAll;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LatestGalleryFeedPage(
          usernames: usernames,
          title: '$modeLabel ($tabTitle)',
          videosOnly: videosOnly,
          categoryFilter: categoryFilter,
        ),
      ),
    );
  }

  Future<void> _openRandomMode({
    required List<String> usernames,
    required String emptyMessage,
    required String tabTitle,
    required bool videosOnly,
    String? categoryFilter,
  }) async {
    final l10n = AppLocalizations.of(context);
    if (usernames.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(emptyMessage)),
        );
      }
      return;
    }

    final modeLabel =
        videosOnly ? l10n.randomSelectionVideos : l10n.randomSelectionAll;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => RandomGallerySwipePage(
          usernames: usernames,
          title: '$modeLabel ($tabTitle)',
          videosOnly: videosOnly,
          categoryFilter: categoryFilter,
        ),
      ),
    );
  }

  /// [JA] 現在アクティブなタブのユーザーからランダム選択を開く
  /// [EN] Opens random selection scoped to the currently active root gallery tab
  ({
    List<String> usernames,
    String emptyMessage,
    String tabTitle,
    String? categoryFilter,
  })
      _currentTabScope(GalleryViewModel vm, AppLocalizations l10n) {
    final visibleTabs = vm.visibleGalleryTabs;
    final effectiveTab = visibleTabs.contains(_currentTab)
        ? _currentTab
        : visibleTabs.first;
    final bool badgeFilterActive =
        _supportsBadgeFilter(effectiveTab) &&
        _badgeFilter != AccountBadgeFilter.all;
    switch (effectiveTab) {
      case GalleryTab.pinned:
        return (
          usernames: vm.favoriteUsers
              .where(
                (u) =>
                    vm.isPinned(u) &&
                    !vm.isUnavailable(u) &&
                    _matchesBadgeFilter(vm, u) &&
                    _matchesFollowingFilter(vm, u),
              )
              .toList(),
          emptyMessage: _resolveEmptyMessage(
            vm,
            l10n,
            badgeActive: badgeFilterActive,
            fallback: l10n.noPinnedFavoriteUsersRegistered,
          ),
          tabTitle: l10n.tabPinned,
          categoryFilter: null,
        );
      case GalleryTab.favorites:
        return (
          usernames: vm.favoriteUsers
              .where(
                (u) =>
                    !vm.isPinned(u) &&
                    !vm.isUnavailable(u) &&
                    _matchesBadgeFilter(vm, u) &&
                    _matchesFollowingFilter(vm, u),
              )
              .toList(),
          emptyMessage: _resolveEmptyMessage(
            vm,
            l10n,
            badgeActive: badgeFilterActive,
            fallback: l10n.noFavoriteUsersRegistered,
          ),
          tabTitle: l10n.tabFavorites,
          categoryFilter: null,
        );
      case GalleryTab.others:
        return (
          usernames: _getAllUsernames(vm.items)
              .where(
                (username) =>
                    !vm.isUnavailable(username) &&
                    !vm.favoriteUsers.contains(username) &&
                    !vm.isCandidate(username) &&
                    _matchesBadgeFilter(vm, username) &&
                    _matchesFollowingFilter(vm, username),
              )
              .toList(),
          emptyMessage: _resolveEmptyMessage(
            vm,
            l10n,
            badgeActive: badgeFilterActive,
            fallback: l10n.noOthersYet,
          ),
          tabTitle: l10n.tabOthers,
          categoryFilter: null,
        );
      case GalleryTab.users:
        return (
          usernames: _getAllUsernames(vm.items)
              .where(
                (username) =>
                    !vm.isUnavailable(username) &&
                    !vm.isCandidate(username) &&
                    _matchesBadgeFilter(vm, username) &&
                    _matchesFollowingFilter(vm, username),
              )
              .toList(),
          emptyMessage: _resolveEmptyMessage(
            vm,
            l10n,
            badgeActive: badgeFilterActive,
            fallback: l10n.userNotFound,
          ),
          tabTitle: l10n.tabUsers,
          categoryFilter: null,
        );
      case GalleryTab.candidates:
        return (
          usernames: _getAllUsernames(vm.items)
              .where(
                (username) =>
                    !vm.isUnavailable(username) &&
                    !vm.favoriteUsers.contains(username) &&
                    vm.isCandidate(username) &&
                    _matchesFollowingFilter(vm, username),
              )
              .toList(),
          emptyMessage: _resolveEmptyMessage(
            vm,
            l10n,
            badgeActive: false,
            fallback: l10n.noCandidatesYet,
          ),
          tabTitle: l10n.tabCandidate,
          categoryFilter: null,
        );
      case GalleryTab.unavailable:
        return (
          usernames: _getAllUsernames(vm.items)
              .where(
                (username) =>
                    vm.isUnavailable(username) &&
                    _matchesFollowingFilter(vm, username),
              )
              .toList(),
          emptyMessage: _resolveEmptyMessage(
            vm,
            l10n,
            badgeActive: false,
            fallback: l10n.noUnavailableYet,
          ),
          tabTitle: l10n.tabUnavailable,
          categoryFilter: null,
        );
      case GalleryTab.catReal:
      case GalleryTab.catAnime:
      case GalleryTab.catOther:
        final category = effectiveTab.mediaCategory!;
        return (
          usernames: vm.userGists.keys
              .where(
                (username) =>
                    !vm.isUnavailable(username) &&
                    vm.hasMediaCategory(username, category) &&
                    _matchesBadgeFilter(vm, username) &&
                    _matchesFollowingFilter(vm, username),
              )
              .toList(),
          emptyMessage: _resolveEmptyMessage(
            vm,
            l10n,
            badgeActive: badgeFilterActive,
            fallback: l10n.noCategoryPostsYet,
          ),
          tabTitle: effectiveTab.localizedTitle(l10n),
          categoryFilter: category,
        );
    }
  }

  Future<void> _handleRefreshCurrentTabUrls() {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    final scope = _currentTabScope(vm, l10n);
    return confirmAndQueueUrlRefresh(
      context,
      targetLabel: scope.tabTitle,
      usernames: scope.usernames,
    );
  }

  Future<void> _openCurrentTabLatestFeed({required bool videosOnly}) {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    final scope = _currentTabScope(vm, l10n);
    return _openLatestFeedMode(
      usernames: scope.usernames,
      emptyMessage: scope.emptyMessage,
      tabTitle: scope.tabTitle,
      videosOnly: videosOnly,
      categoryFilter: scope.categoryFilter,
    );
  }

  Future<void> _openCurrentTabRandomMode({required bool videosOnly}) {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    final scope = _currentTabScope(vm, l10n);
    return _openRandomMode(
      usernames: scope.usernames,
      emptyMessage: scope.emptyMessage,
      tabTitle: scope.tabTitle,
      videosOnly: videosOnly,
      categoryFilter: scope.categoryFilter,
    );
  }

  Future<void> _openUserGallery(
    String username, {
    List<String>? scope,
    String? categoryFilter,
  }) async {
    final vm = context.read<GalleryViewModel>();

    List<String> sortedUsernames;
    if (scope != null) {
      // お気に入りなど呼び出し元が既に順序を決めているケース
      sortedUsernames = scope;
    } else {
      // グリッドと同じ最新ポスト順でユーザー一覧を構築
      sortedUsernames = _buildOrderedUserEntries(
        items: vm.items,
        seedUsernames: vm.userGists.keys.toList(),
        userPriorities: vm.userPriorities,
        prioritizePinned: false,
        userFilter: (u) => !vm.isCandidate(u),
      ).map((e) => e.key).toList();
    }

    int initialIndex = sortedUsernames.indexWhere(
      (u) => u.toLowerCase() == username.toLowerCase(),
    );
    if (initialIndex < 0) {
      final canonical = vm.getCanonicalUsername(username) ?? username;
      sortedUsernames = List.from(sortedUsernames)..insert(0, canonical);
      initialIndex = 0;
    }

    final gistIds = sortedUsernames.map((u) => vm.getGistIdForUser(u)).toList();

    if (mounted) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => UserGallerySwipePage(
            usernames: sortedUsernames,
            userGistIds: gistIds,
            initialIndex: initialIndex,
            categoryFilter: categoryFilter,
          ),
        ),
      );
    }
  }
}
