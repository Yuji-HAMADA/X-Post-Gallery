import '../l10n/app_localizations.dart';
import 'user_gist_entry.dart';

/// [JA] アカウント一覧ギャラリー向けのバッジ状態フィルター
/// [EN] Badge status filter for account gallery tabs
enum AccountBadgeFilter {
  all,
  green,
  orange,
  none,
}

extension AccountBadgeFilterExtension on AccountBadgeFilter {
  /// [JA] 指定アカウントのエントリがこのフィルター条件に一致するかを判定
  /// [EN] Returns true if the given account entry matches this badge filter
  bool matches(UserGistEntry? entry) {
    final isFullClassified = entry?.isFullClassified ?? false;
    final isFullFetched = (entry?.isFullFetched ?? false) || isFullClassified;
    switch (this) {
      case AccountBadgeFilter.all:
        return true;
      case AccountBadgeFilter.green:
        return isFullClassified;
      case AccountBadgeFilter.orange:
        return isFullFetched && !isFullClassified;
      case AccountBadgeFilter.none:
        return !isFullFetched;
    }
  }

  /// [JA] フィルター選択肢のローカライズ済みラベルを取得
  /// [EN] Localized label for this badge filter option
  String localizedLabel(AppLocalizations l10n) {
    switch (this) {
      case AccountBadgeFilter.all:
        return l10n.badgeFilterAll;
      case AccountBadgeFilter.green:
        return l10n.badgeFilterGreen;
      case AccountBadgeFilter.orange:
        return l10n.badgeFilterOrange;
      case AccountBadgeFilter.none:
        return l10n.badgeFilterNone;
    }
  }
}
