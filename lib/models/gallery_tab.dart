import '../l10n/app_localizations.dart';

/// [JA] メインギャラリーのルートタブ種別
/// [EN] Root gallery tab identifiers
enum GalleryTab {
  pinned('pinned'),
  favorites('favorites'),
  others('others'),
  users('users'),
  candidates('candidates'),
  unavailable('unavailable'),
  catReal('cat_real'),
  catAnime('cat_anime'),
  catOther('cat_other');

  final String key;
  const GalleryTab(this.key);

  /// [JA] 非表示にできない固定表示タブ（Pinned と Favorites は常に表示）
  /// [EN] Whether this tab is always visible and cannot be hidden
  bool get isAlwaysVisible =>
      this == GalleryTab.pinned || this == GalleryTab.favorites;

  /// [JA] 初期状態で非表示とするタブ（取得不可タブ＋画像分類ギャラリー 3 種）
  /// [EN] Whether this tab is hidden by default until explicitly enabled
  bool get isDefaultHidden =>
      this == GalleryTab.unavailable ||
      this == GalleryTab.catReal ||
      this == GalleryTab.catAnime ||
      this == GalleryTab.catOther;

  /// [JA] 初期状態で非表示となるタブ集合
  /// [EN] Set of tabs hidden by default
  static Set<GalleryTab> get defaultHiddenTabs =>
      values.where((tab) => tab.isDefaultHidden).toSet();

  /// [JA] 画像分類タブに対応するカテゴリ識別子 ('real' / 'anime' / 'other')。非分類タブは null
  /// [EN] Media category key ('real' / 'anime' / 'other') for classification tabs, else null
  String? get mediaCategory {
    switch (this) {
      case GalleryTab.catReal:
        return 'real';
      case GalleryTab.catAnime:
        return 'anime';
      case GalleryTab.catOther:
        return 'other';
      default:
        return null;
    }
  }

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
      case GalleryTab.catReal:
        return l10n.tabCatReal;
      case GalleryTab.catAnime:
        return l10n.tabCatAnime;
      case GalleryTab.catOther:
        return l10n.tabCatOther;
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
      case 'real':
      case 'cat_real':
        return GalleryTab.catReal;
      case 'anime':
      case 'cat_anime':
        return GalleryTab.catAnime;
      case 'cat_other':
      case 'other_media':
        return GalleryTab.catOther;
      default:
        return null;
    }
  }
}
