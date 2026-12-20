import '../l10n/app_localizations.dart';

/// [JA] アカウント一覧ギャラリー向けの X フォロー状態フィルター
/// [EN] X following status filter for account gallery tabs
enum AccountFollowingFilter {
  all,
  following,
  notFollowing,
}

extension AccountFollowingFilterExtension on AccountFollowingFilter {
  /// [JA] 指定アカウントのフォロー状態がこのフィルター条件に一致するかを判定
  /// [EN] Returns true if the account's following state matches this filter
  bool matches({required bool isFollowing}) {
    switch (this) {
      case AccountFollowingFilter.all:
        return true;
      case AccountFollowingFilter.following:
        return isFollowing;
      case AccountFollowingFilter.notFollowing:
        return !isFollowing;
    }
  }

  /// [JA] フィルター選択肢のローカライズ済みラベルを取得
  /// [EN] Localized label for this following filter option
  String localizedLabel(AppLocalizations l10n) {
    switch (this) {
      case AccountFollowingFilter.all:
        return l10n.followingFilterAll;
      case AccountFollowingFilter.following:
        return l10n.followingFilterFollowing;
      case AccountFollowingFilter.notFollowing:
        return l10n.followingFilterNotFollowing;
    }
  }
}
