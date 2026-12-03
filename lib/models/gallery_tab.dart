import '../l10n/app_localizations.dart';

/// [JA] メインギャラリーのルートタブ種別
/// [EN] Root gallery tab identifiers
enum GalleryTab {
  pinned('pinned'),
  favorites('favorites'),
  others('others'),
  users('users'),
  candidates('candidates'),
  unavailable('unavailable');

  final String key;
  const GalleryTab(this.key);

  /// [JA] 非表示にできない固定表示タブ（Pinned と Favorites は常に表示）
  /// [EN] Whether this tab is always visible and cannot be hidden
  bool get isAlwaysVisible =>
      this == GalleryTab.pinned || this == GalleryTab.favorites;

  /// [JA] タブの表示タイトル（ローカライズ済み）を返す
  /// [EN] Returns the localized display title for this tab
  String localizedTitle(AppLocalizations l10n) {
    switch (this) {
      case GalleryTab.pinned:
        return l10n.tabPinned;
      case GalleryTab.favorites:
        return l10n.tabFavorites;
      case GalleryTab.others:
        return l10n.tabOthers;
      case GalleryTab.users:
        return l10n.tabUsers;
      case GalleryTab.candidates:
        return l10n.tabCandidate;
      case GalleryTab.unavailable:
        return l10n.tabUnavailable;
    }
  }

  /// [JA] 永続化キーから GalleryTab を復元する
  /// [EN] Parses a GalleryTab from its persisted key
  static GalleryTab? fromKey(String key) {
    for (final tab in GalleryTab.values) {
      if (tab.key == key) return tab;
    }
    return null;
  }

  /// [JA] URL クエリパラメータ `?t=...` から GalleryTab を解決する
  /// [EN] Resolves a GalleryTab from the URL query parameter `?t=...`
  static GalleryTab? fromQueryParam(String value) {
    switch (value.toLowerCase()) {
      case 'pin':
      case 'pinned':
        return GalleryTab.pinned;
      case 'favorite':
      case 'favorites':
        return GalleryTab.favorites;
      case 'other':
      case 'others':
        return GalleryTab.others;
      case 'user':
      case 'users':
        return GalleryTab.users;
      case 'candidate':
      case 'candidates':
        return GalleryTab.candidates;
      case 'unavailable':
        return GalleryTab.unavailable;
      default:
        return null;
    }
  }
}
