import 'package:flutter/material.dart';
import '../../../l10n/app_localizations.dart';
import '../../../viewmodels/gallery_viewmodel.dart';
import 'dialog_helpers.dart';

/// [JA] 全件取得・分類済みバッジの共通カラー（分類済み=緑 / 全件取得のみ=オレンジ）
/// [EN] Shared badge color for full-fetched / full-classified status
Color fullFetchedBadgeColor({required bool isFullClassified}) =>
    isFullClassified ? Colors.greenAccent : Colors.orangeAccent;

/// [JA] アカウント画面 AppBar 用の共通ステータスアクション
///      （フォロー中アイコン ＋ 全件取得・分類済み verified バッジ ＋ 排他ピン/お気に入りボタン）
/// [EN] Shared AppBar actions for account galleries: following badge,
///      full-fetched/classified badge, and exclusive pin/favorite toggle button
class AccountStatusActions extends StatelessWidget {
  final GalleryViewModel vm;
  final String username;

  const AccountStatusActions({
    super.key,
    required this.vm,
    required this.username,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final entry = vm.getUserGistEntry(username);
    final isFollowing = vm.isFollowing(username);
    final isFullClassified = entry?.isFullClassified ?? false;
    final isFullFetched = (entry?.isFullFetched ?? false) || isFullClassified;
    final isFav = vm.isFavorite(username);
    // UserCard と統一: ピン留めはお気に入りアカウントのみ排他表示
    final isPinned = isFav && vm.isPinned(username);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isFollowing)
          Tooltip(
            message: l10n.tooltipFollowingBadge,
            triggerMode: TooltipTriggerMode.tap,
            child: Padding(
              key: ValueKey('account_following_badge_$username'),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
              child: const Icon(
                Icons.how_to_reg,
                color: Colors.lightBlueAccent,
                size: 20,
              ),
            ),
          ),
        if (isFullFetched)
          Tooltip(
            message: isFullClassified
                ? l10n.tooltipFullClassifiedBadge
                : l10n.tooltipFullFetchedBadge,
            triggerMode: TooltipTriggerMode.tap,
            child: Padding(
              key: ValueKey('account_full_fetched_badge_$username'),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
              child: Icon(
                Icons.verified,
                color: fullFetchedBadgeColor(
                  isFullClassified: isFullClassified,
                ),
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
            onLongPress: () =>
                togglePinAccountWithFavorite(context, vm, username),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Icon(
                isPinned
                    ? Icons.push_pin
                    : (isFav ? Icons.favorite : Icons.favorite_border),
                color: isPinned
                    ? Colors.amber
                    : (isFav ? Colors.redAccent : null),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
