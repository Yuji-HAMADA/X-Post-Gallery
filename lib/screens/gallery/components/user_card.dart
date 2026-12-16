import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../models/tweet_item.dart';
import '../../../viewmodels/gallery_viewmodel.dart';
import 'account_status_actions.dart';
import 'aspect_ratio_grid_view.dart';
import 'thumbnail_video_player.dart';

/// [JA] ユーザーのツイート一覧からサムネイル付きの代表アイテムを選択する共通ヘルパー
/// [EN] Shared helper to pick the representative thumbnail tweet for a user
TweetItem selectThumbnailTweetItem(List<TweetItem> userItems) {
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

/// [JA] UserCard グリッドの共通レンダラー（メイン4タブ・検索結果共通）
/// [EN] Shared AspectRatioGridView renderer for user cards across main tabs and search results
class UserCardsGrid extends StatelessWidget {
  final List<MapEntry<String, List<TweetItem>>> entries;
  final ScrollController scrollController;
  final Set<String> favoriteUsers;
  final Map<String, int> userPriorities;
  final bool forceFavorite;
  final void Function(String username, List<String> scopeUsernames) onUserTap;
  final void Function(String username) onUserLongPress;

  const UserCardsGrid({
    super.key,
    required this.entries,
    required this.scrollController,
    required this.favoriteUsers,
    required this.userPriorities,
    this.forceFavorite = false,
    required this.onUserTap,
    required this.onUserLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final scopeUsernames = entries.map((e) => e.key).toList();
    final vm = context.watch<GalleryViewModel>();
    final columnCount = vm.mainGridColumnCount;

    return AspectRatioGridView<MapEntry<String, List<TweetItem>>>(
      scrollController: scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      columnCount: columnCount,
      padding: const EdgeInsets.all(4),
      items: entries,
      getImageUrl: (entry) =>
          selectThumbnailTweetItem(entry.value).thumbnailUrl,
      itemBuilder: (context, entry, index) {
        final username = entry.key;
        final userItems = entry.value;
        final thumbItem = selectThumbnailTweetItem(userItems);
        final isFav = forceFavorite || favoriteUsers.contains(username);
        // ピンマークはお気に入りアカウントに限定されるため、非お気に入りでは排他的に無効化
        final isPinned = isFav && (userPriorities[username] ?? 0) > 0;
        final userEntry = vm.getUserGistEntry(username);
        final hasVideo = (userEntry?.hasVideo ?? false) ||
            userItems.any((i) => i.isVideo);
        return UserCard(
          username: username,
          thumbItem: thumbItem,
          isFavorite: isFav,
          isPinned: isPinned,
          isFollowing: vm.isFollowing(username),
          isFullFetched: userEntry?.isFullFetched ?? false,
          isFullClassified: userEntry?.isFullClassified ?? false,
          mediaCount: userEntry?.mediaCount,
          columnCount: columnCount,
          hasVideo: hasVideo,
          onTap: () => onUserTap(username, scopeUsernames),
          onFavoriteTap: () => vm.toggleFavorite(username),
          onLongPress: () => onUserLongPress(username),
        );
      },
    );
  }
}

/// ユーザーグリッド上のカードウィジェット
class UserCard extends StatelessWidget {
  final String username;
  final TweetItem thumbItem;
  final bool isFavorite;
  final bool isPinned;
  final bool isFollowing;
  final bool isFullFetched;
  final bool isFullClassified;
  final int? mediaCount;
  final int? columnCount;
  final bool? hasVideo;
  final VoidCallback onTap;
  final VoidCallback onFavoriteTap;
  final VoidCallback? onLongPress;

  const UserCard({
    super.key,
    required this.username,
    required this.thumbItem,
    required this.isFavorite,
    this.isPinned = false,
    this.isFollowing = false,
    this.isFullFetched = false,
    this.isFullClassified = false,
    this.mediaCount,
    this.columnCount,
    this.hasVideo,
    required this.onTap,
    required this.onFavoriteTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveColumnCount = columnCount ??
        context.watch<GalleryViewModel?>()?.mainGridColumnCount ??
        2;

    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            color: Colors.grey[900],
            child: thumbItem.isVideo && thumbItem.videoUrl != null
                ? ThumbnailVideoPlayer(
                    videoUrl: thumbItem.videoUrl!,
                    thumbnailUrl: thumbItem.thumbnailUrl,
                    bottomOffset: effectiveColumnCount == 1 ? 28.0 : 24.0, // 下部ユーザー名バー（＋進捗バー）の上に配置
                    progressBarBottomOffset: 18.0, // @username バーの直上に配置
                    enableAutoplay: effectiveColumnCount == 1,
                  )
                : (thumbItem.thumbnailUrl.isNotEmpty
                    ? Image.network(
                        thumbItem.thumbnailUrl,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        errorBuilder: (c, e, s) => const Center(
                          child: Icon(Icons.broken_image, color: Colors.grey),
                        ),
                      )
                    : const Center(
                        child: Icon(Icons.broken_image, color: Colors.grey),
                      )),
          ),
          // 左上: 全件取得・分類済みバッジ（isFullClassified=緑 / isFullFetchedのみ=オレンジ）
          if (isFullFetched || isFullClassified)
            Positioned(
              top: 2,
              left: 2,
              child: Container(
                key: ValueKey('full_fetched_badge_$username'),
                padding: const EdgeInsets.all(3),
                decoration: const BoxDecoration(
                  color: Colors.black38,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.verified,
                  color: fullFetchedBadgeColor(
                    isFullClassified: isFullClassified,
                  ),
                  size: 16,
                ),
              ),
            ),
          // 右上: ピンマーク／お気に入り／両方なし の3パターン排他表示（短押しでお気に入りトグル）
          Positioned(
            top: 2,
            right: 2,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onFavoriteTap,
              child: Container(
                key: ValueKey('top_right_status_badge_$username'),
                padding: const EdgeInsets.all(3),
                decoration: const BoxDecoration(
                  color: Colors.black38,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isPinned
                      ? Icons.push_pin
                      : (isFavorite ? Icons.favorite : Icons.favorite_border),
                  color: isPinned
                      ? Colors.amber
                      : (isFavorite ? Colors.redAccent : Colors.white70),
                  size: 16,
                ),
              ),
            ),
          ),
          // 左下: フォロー中マーク（X フォロー中アカウントのみ表示）
          if (isFollowing)
            Positioned(
              bottom: 22,
              left: 2,
              child: Container(
                key: ValueKey('following_badge_$username'),
                padding: const EdgeInsets.all(3),
                decoration: const BoxDecoration(
                  color: Colors.black38,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.how_to_reg,
                  color: Colors.lightBlueAccent,
                  size: 16,
                ),
              ),
            ),
          // 右下: ギャラリー内総メディア数バッジ（静止画＋動画の合計枚数）
          if (mediaCount != null && mediaCount! > 0)
            Positioned(
              bottom: 22,
              right: 2,
              child: Container(
                key: ValueKey('media_count_badge_$username'),
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '$mediaCount',
                  style: const TextStyle(
                    fontSize: 10,
                    color: Colors.white,
                    fontWeight: FontWeight.w500,
                    height: 1.1,
                  ),
                ),
              ),
            ),
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: Container(
              color: Colors.black54,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '@$username',
                      style: const TextStyle(fontSize: 10, color: Colors.white),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if ((hasVideo ?? false) || thumbItem.isVideo) ...[
                    const SizedBox(width: 2),
                    const Icon(Icons.play_arrow,
                        size: 12, color: Colors.white70),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
