import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../l10n/app_localizations.dart';
import '../../models/data_source.dart';
import '../../models/tweet_item.dart';
import '../../utils/date_helper.dart';
import '../../viewmodels/gallery_viewmodel.dart';
import 'components/aspect_ratio_grid_view.dart';
import 'components/dialog_helpers.dart';
import 'components/user_card.dart';
import 'user_gallery_swipe_page.dart';

/// [JA] ユーザー部分一致検索の最小入力文字数
/// [EN] Minimum query length for partial username search
const int kMinUserSearchLength = 2;

/// [JA] 入力文字列から先頭 @ と前後空白を取り除いた検索クエリを返す
/// [EN] Normalizes a search input by trimming whitespace and leading '@'
String normalizeUserSearchQuery(String raw) {
  var cleaned = raw.trim();
  while (cleaned.startsWith('@')) {
    cleaned = cleaned.substring(1).trim();
  }
  return cleaned;
}

/// [JA] クエリに部分一致するアカウントを Favorites / Users / Candidates 全横断で抽出し、
///      完全一致 → 前方一致 → その他部分一致（同順位内は最新投稿順）で並べて返す
/// [EN] Finds matching usernames across all galleries (exact -> prefix -> substring, then newest post)
List<MapEntry<String, List<TweetItem>>> findMatchingUserEntries({
  required String query,
  required Iterable<String> usernames,
  required List<TweetItem> items,
}) {
  final cleaned = normalizeUserSearchQuery(query);
  if (cleaned.length < kMinUserSearchLength) {
    return const [];
  }
  final queryLower = cleaned.toLowerCase();

  // 大文字小文字の揺れを統合して正準ユーザー名ごとにアイテムを集約
  final Map<String, String> canonicalByLower = {};
  for (final u in usernames) {
    if (u.isEmpty) continue;
    canonicalByLower.putIfAbsent(u.toLowerCase(), () => u);
  }

  final Map<String, List<TweetItem>> grouped = {};
  for (final item in items) {
    final raw = item.extractedUsername;
    if (raw == null || raw.isEmpty) continue;
    final lower = raw.toLowerCase();
    final canonical = canonicalByLower.putIfAbsent(lower, () => raw);
    grouped.putIfAbsent(canonical, () => []).add(item);
  }

  final List<MapEntry<String, List<TweetItem>>> matches = [];
  for (final entry in canonicalByLower.entries) {
    if (!entry.key.contains(queryLower)) continue;
    final canonical = entry.value;
    matches.add(MapEntry(canonical, grouped[canonical] ?? const []));
  }

  int matchRank(String username) {
    final lower = username.toLowerCase();
    if (lower == queryLower) return 0;
    if (lower.startsWith(queryLower)) return 1;
    return 2;
  }

  TweetItem representative(List<TweetItem> userItems) {
    return userItems.firstWhere(
      (i) => i.thumbnailUrl.isNotEmpty,
      orElse: () => userItems.isNotEmpty
          ? userItems.first
          : TweetItem(
              id: '',
              fullText: '',
              createdAt: '',
              mediaUrls: const [],
            ),
    );
  }

  matches.sort((a, b) {
    final rankCmp = matchRank(a.key).compareTo(matchRank(b.key));
    if (rankCmp != 0) return rankCmp;
    final tweetCmp = compareTweetsByNewest(
      representative(a.value),
      representative(b.value),
    );
    if (tweetCmp != 0) return tweetCmp;
    return a.key.toLowerCase().compareTo(b.key.toLowerCase());
  });

  return matches;
}

/// [JA] AppBar 入力でリアルタイム絞り込みを行う全ギャラリー横断ユーザー検索画面
/// [EN] Live real-time partial username search screen across all galleries
class UserSearchResultsPage extends StatefulWidget {
  final String initialQuery;

  const UserSearchResultsPage({
    super.key,
    this.initialQuery = '',
  });

  @override
  State<UserSearchResultsPage> createState() => _UserSearchResultsPageState();
}

class _UserSearchResultsPageState extends State<UserSearchResultsPage> {
  late final TextEditingController _searchController;
  final ScrollController _scrollController = ScrollController();
  late String _rawQuery;

  @override
  void initState() {
    super.initState();
    _rawQuery = widget.initialQuery;
    _searchController = TextEditingController(text: widget.initialQuery);
  }

  @override
  void dispose() {
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  TweetItem _selectThumbnailItem(List<TweetItem> userItems) {
    return userItems.firstWhere(
      (i) => i.thumbnailUrl.isNotEmpty,
      orElse: () => userItems.isNotEmpty
          ? userItems.first
          : TweetItem(
              id: '',
              fullText: '',
              createdAt: '',
              mediaUrls: const [],
            ),
    );
  }

  void _openUserGallery(String username, List<String> scopeUsernames) {
    final vm = context.read<GalleryViewModel>();
    final initialIndex = scopeUsernames.indexOf(username);
    final ordered = initialIndex >= 0 ? scopeUsernames : <String>[username];
    final gistIds = ordered.map((u) => vm.getGistIdForUser(u)).toList();

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => UserGallerySwipePage(
          usernames: ordered,
          userGistIds: gistIds,
          initialIndex: initialIndex >= 0 ? initialIndex : 0,
        ),
      ),
    );
  }

  Future<void> _confirmDeleteUser(String username) async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.deleteUserConfirmTitle(username)),
        content: Text(l10n.deleteAllDataWarning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.delete, style: const TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    showProgressDialog(context);
    final success = await context.read<GalleryViewModel>().deleteUser(username);
    if (mounted) Navigator.pop(context);
    if (!mounted) return;
    if (success) {
      showSuccessSnackBar(context, l10n.deletedUserSuccess(username));
    } else {
      showErrorSnackBar(context, l10n.deleteFailedGeneric);
    }
  }

  Future<void> _verifyAndAddNewUser(String username) async {
    final l10n = AppLocalizations.of(context);
    final vm = context.read<GalleryViewModel>();
    if (username.isEmpty) return;

    showProgressDialog(
      context,
      message: l10n.verifyingOnSource(vm.currentSource.displayName),
    );
    final exists = await vm.checkUserExistsOnX(username);
    if (mounted) Navigator.pop(context);
    if (!mounted) return;

    if (!exists) {
      showErrorSnackBar(
        context,
        l10n.userNotFoundOnSource(username, vm.currentSource.displayName),
      );
      return;
    }

    await queueUserWithConfigDialog(context, username, registerOnSuccess: true);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    return Consumer<GalleryViewModel>(
      builder: (context, vm, _) {
        final cleanedQuery = normalizeUserSearchQuery(_rawQuery);
        final isQueryReady = cleanedQuery.length >= kMinUserSearchLength;
        final entries = isQueryReady
            ? findMatchingUserEntries(
                query: cleanedQuery,
                usernames: vm.userGists.keys,
                items: vm.items,
              )
            : const <MapEntry<String, List<TweetItem>>>[];
        final scopeUsernames = entries.map((e) => e.key).toList();
        final queryLower = cleanedQuery.toLowerCase();
        final hasExactMatch =
            entries.any((e) => e.key.toLowerCase() == queryLower);

        return Scaffold(
          appBar: AppBar(
            title: TextField(
              controller: _searchController,
              autofocus: widget.initialQuery.isEmpty,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: l10n.userSearchHint,
                border: InputBorder.none,
              ),
              onChanged: (value) {
                setState(() => _rawQuery = value);
              },
            ),
            actions: [
              if (_rawQuery.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: l10n.cancel,
                  onPressed: () {
                    _searchController.clear();
                    setState(() => _rawQuery = '');
                  },
                ),
              if (isQueryReady && !hasExactMatch)
                IconButton(
                  icon: const Icon(Icons.person_add_alt_1),
                  tooltip: l10n.tooltipAddNewUser(cleanedQuery),
                  onPressed: () => _verifyAndAddNewUser(cleanedQuery),
                ),
            ],
          ),
          body: !isQueryReady
              ? Center(
                  child: Text(
                    l10n.minSearchQueryLengthError(kMinUserSearchLength),
                    style: const TextStyle(color: Colors.grey),
                  ),
                )
              : entries.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            l10n.userNotFound,
                            style: const TextStyle(color: Colors.grey),
                          ),
                          const SizedBox(height: 16),
                          ElevatedButton.icon(
                            icon: const Icon(Icons.person_add_alt_1),
                            label: Text(l10n.tooltipAddNewUser(cleanedQuery)),
                            onPressed: () => _verifyAndAddNewUser(cleanedQuery),
                          ),
                        ],
                      ),
                    )
                  : AspectRatioGridView<MapEntry<String, List<TweetItem>>>(
                      scrollController: _scrollController,
                      physics: const AlwaysScrollableScrollPhysics(),
                      columnCount: vm.mainGridColumnCount,
                      padding: const EdgeInsets.all(4),
                      items: entries,
                      getImageUrl: (entry) =>
                          _selectThumbnailItem(entry.value).thumbnailUrl,
                      itemBuilder: (context, entry, index) {
                        final username = entry.key;
                        final userItems = entry.value;
                        final thumbItem = _selectThumbnailItem(userItems);
                        final isPinned = (vm.userPriorities[username] ?? 0) > 0;
                        final hasVideo =
                            (vm.userGistEntries[username]?.hasVideo ?? false) ||
                                userItems.any((i) => i.isVideo);
                        return UserCard(
                          username: username,
                          thumbItem: thumbItem,
                          isFavorite: vm.favoriteUsers.contains(username),
                          isPinned: isPinned,
                          columnCount: vm.mainGridColumnCount,
                          hasVideo: hasVideo,
                          onTap: () =>
                              _openUserGallery(username, scopeUsernames),
                          onFavoriteTap: () => vm.toggleFavorite(username),
                          onLongPress: () => _confirmDeleteUser(username),
                        );
                      },
                    ),
        );
      },
    );
  }
}
