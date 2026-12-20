import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// [JA] アプリ内多言語化文字列を提供するローカライゼーションクラス
/// [EN] Localization class providing multi-language strings for the application
class AppLocalizations {
  final Locale locale;

  AppLocalizations(this.locale);

  static const List<Locale> supportedLocales = [
    Locale('ja'),
    Locale('en'),
  ];

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// [JA] BuildContext から AppLocalizations のインスタンスを取得（未設定時はデフォルト英語フォールバック）
  /// [EN] Obtains the AppLocalizations instance from BuildContext (falls back to English if null)
  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations) ??
        AppLocalizations(const Locale('en'));
  }

  /// [JA] システム設定言語に基づくデフォルトの AppLocalizations インスタンスを取得
  /// [EN] Obtains default AppLocalizations based on system locale
  static AppLocalizations get current {
    try {
      final locale = WidgetsBinding.instance.platformDispatcher.locale;
      return AppLocalizations(locale);
    } catch (_) {
      return AppLocalizations(const Locale('en'));
    }
  }

  bool get isJapanese => locale.languageCode == 'ja';

  // --- Common Actions & Buttons [JA: 共通アクション・ボタン / EN: Common Actions & Buttons] ---

  String get ok => isJapanese ? 'OK' : 'OK';
  String get cancel => isJapanese ? 'キャンセル' : 'Cancel';
  String get close => isJapanese ? '閉じる' : 'Close';
  String get delete => isJapanese ? '削除' : 'Delete';
  String get execute => isJapanese ? '実行' : 'Execute';
  String get reload => isJapanese ? '再読み込み' : 'Reload';
  String get add => isJapanese ? '追加' : 'Add';
  String get load => isJapanese ? '読込' : 'Load';
  String get fetchImages => isJapanese ? '画像取得' : 'Fetch images';
  String get refreshMediaUrls => isJapanese ? 'URLを更新' : 'Refresh URLs';
  String get refreshMediaUrlsConfirmTitle =>
      isJapanese ? 'URL更新を予約' : 'Queue URL Refresh';
  String refreshMediaUrlsConfirmMessage(String target, int accountCount) =>
      isJapanese
          ? '$target（$accountCount件のアカウント）の期限切れメディアURL更新をキューに登録します。次回のクロール実行時に反映されます。'
          : 'Queue expired media URL refresh for $target ($accountCount account${accountCount == 1 ? '' : 's'}). Updates will be applied on the next crawl.';
  String refreshMediaUrlsQueued(int accountCount) => isJapanese
      ? '$accountCount件のアカウントのURL更新をキューに登録しました（次回クロールで反映）'
      : 'Queued URL refresh for $accountCount account${accountCount == 1 ? '' : 's'} (applied on next crawl)';
  String get refreshMediaUrlsNoTargets =>
      isJapanese ? '更新対象のアカウントがありません' : 'No accounts to refresh';
  String userFetchUnsupported(String source) => isJapanese
      ? '$source では個別取得に非対応です'
      : 'Individual fetch is not supported on $source';
  String get gridColumnsLabel => isJapanese ? '列数' : 'Columns';
  String columnsCount(int count) =>
      isJapanese ? '$count列' : '$count Column${count > 1 ? 's' : ''}';
  String get rowHeightStandardLabel =>
      isJapanese ? '行の高さ基準' : 'Row Height Basis';
  String get rowHeightShortest =>
      isJapanese ? '最小縦幅' : 'Minimum Height';
  String get rowHeightTallest =>
      isJapanese ? '最大縦幅' : 'Maximum Height';
  String get randomViewModeLabel =>
      isJapanese ? 'ランダム表示形式' : 'Random View Mode';
  String get randomViewModeHorizontal =>
      isJapanese ? '横スワイプ（従来）' : 'Horizontal Swipe';
  String get randomViewModeVertical =>
      isJapanese ? '縦スクロール（1列）' : 'Vertical Scroll (1 Column)';
  String get tooltipSwitchRandomViewMode =>
      isJapanese ? '表示形式を切り替え' : 'Switch view mode';
  String get randomDateFilterLabel =>
      isJapanese ? 'ランダム期間' : 'Random Date Range';
  String get randomDateFilterAll => isJapanese ? '全期間' : 'All time';
  String randomDateFilterRecentDays(int days) =>
      isJapanese ? '直近$days日' : 'Last $days day${days == 1 ? '' : 's'}';
  String get randomDateFilterCustomDays =>
      isJapanese ? '直近日数を指定...' : 'Custom recent days...';
  String get randomDateFilterCustomDaysTitle =>
      isJapanese ? '直近日数を指定' : 'Custom Recent Days';
  String get randomDateFilterCustomDaysHint =>
      isJapanese ? '日数（例: 14）' : 'Days (e.g. 14)';
  String get randomDateFilterCustomDaysError =>
      isJapanese ? '1以上の整数を入力してください' : 'Enter a positive integer (1 or more)';
  String get randomDateFilterCustomRange =>
      isJapanese ? '期間を指定...' : 'Select date range...';
  String get noPostsInSelectedDateRange => isJapanese
      ? '指定期間内の投稿が見つかりませんでした'
      : 'No posts found in the selected date range';
  String get changeDateRange => isJapanese ? '期間を変更' : 'Change date range';
  String get back => isJapanese ? '戻る' : 'Back';
  String get show => isJapanese ? '表示' : 'Show';
  String get unlock => isJapanese ? '解除' : 'Unlock';

  // --- Tooltips [JA: ツールチップ / EN: Tooltips] ---

  String get tooltipSwitchToHorizontal =>
      isJapanese ? '横方向レイアウトに切り替え' : 'Switch to horizontal layout';
  String get tooltipToggleGap =>
      isJapanese ? '画像の隙間を切り替え' : 'Toggle image gap';
  String get tooltipPinToTop => isJapanese ? '一番上に移動' : 'Pin to top';
  String get tooltipUnpin => isJapanese ? 'ピン留めを解除' : 'Unpin from top';
  String get tooltipFollowingBadge => isJapanese ? 'フォロー中' : 'Following';
  String get tooltipFullFetchedBadge =>
      isJapanese ? '全件取得済み' : 'All posts fetched';
  String get tooltipFullClassifiedBadge => isJapanese
      ? '全件取得・分類済み'
      : 'All posts fetched & classified';
  String get tooltipBadgeFilter =>
      isJapanese ? 'バッジで絞り込み' : 'Filter by badge';
  String get badgeFilterAll => isJapanese ? 'すべて' : 'All';
  String get badgeFilterGreen =>
      isJapanese ? '全件取得・分類済み' : 'Fetched & classified';
  String get badgeFilterOrange =>
      isJapanese ? '全件取得済み' : 'All posts fetched';
  String get badgeFilterNone => isJapanese ? 'バッジなし' : 'No badge';
  String get noAccountsMatchingBadgeFilter => isJapanese
      ? '選択中のバッジ条件に一致するアカウントはありません'
      : 'No accounts match the selected badge filter';
  String get followingFilterLabel =>
      isJapanese ? 'フォロー状態' : 'Following Filter';
  String get followingFilterAll => isJapanese ? 'すべて' : 'All';
  String get followingFilterFollowing =>
      isJapanese ? 'フォロー中のみ' : 'Following only';
  String get followingFilterNotFollowing =>
      isJapanese ? '未フォローのみ' : 'Not following';
  String get noAccountsMatchingFollowingFilter => isJapanese
      ? 'フォロー中のアカウントはありません'
      : 'No followed accounts found';
  String get noAccountsMatchingNotFollowingFilter => isJapanese
      ? '未フォローのアカウントはありません'
      : 'No unfollowed accounts found';
  String get noAccountsMatchingFilters => isJapanese
      ? '現在のフィルター条件に一致するアカウントはありません'
      : 'No accounts match the active filters';
  String get tooltipStatusPinned => isJapanese
      ? 'ピン留め中（タップでお気に入り解除・長押しでピン解除）'
      : 'Pinned (tap to unfavorite, long-press to unpin)';
  String get tooltipStatusFavorite => isJapanese
      ? 'お気に入り（タップで解除・長押しでピン留め）'
      : 'Favorite (tap to remove, long-press to pin)';
  String get tooltipStatusNotFavorite => isJapanese
      ? 'お気に入りに追加（長押しでピン留め）'
      : 'Add to favorites (long-press to pin)';
  String get tooltipSaveToGist => isJapanese ? 'Gistに保存' : 'Save to Gist';
  String get tooltipLoadFromGist => isJapanese ? 'Gistから読込' : 'Load from Gist';
  String get tooltipDeleteUser => isJapanese ? 'ユーザーを削除' : 'Delete user';
  String get tooltipOpenOriginalPost =>
      isJapanese ? '元の投稿を開く' : 'Open original post';
  String postedAt(String dateStr) =>
      isJapanese ? '投稿日時: $dateStr' : 'Posted: $dateStr';
  String get viewOriginalPost =>
      isJapanese ? '元の投稿を見る' : 'View original post';
  String get tooltipMute => isJapanese ? '消音' : 'Mute';
  String get tooltipUnmute => isJapanese ? '消音解除' : 'Unmute';

  // --- Gallery & Navigation [JA: ギャラリー・ナビゲーション / EN: Gallery & Navigation] ---

  String get tabPinned => isJapanese ? 'ピン留め' : 'Pinned';
  String get tabFavorites => isJapanese ? 'お気に入り' : 'Favorites';
  String get tabOthers => isJapanese ? 'その他' : 'Others';
  String get tabUsers => isJapanese ? 'ユーザー' : 'Users';
  String get tabCandidate => isJapanese ? '候補' : 'Candidates';
  String get tabUnavailable => isJapanese ? '取得不可' : 'Unavailable';
  String get tabCatReal => isJapanese ? '実写人物' : 'Real People';
  String get tabCatAnime => isJapanese ? 'アニメ人物' : 'Anime Characters';
  String get tabCatOther => isJapanese ? 'その他(画像)' : 'Other Media';
  String get selectAll => isJapanese ? 'すべて選択' : 'Select all';
  String get visibleGalleriesLabel =>
      isJapanese ? '表示するギャラリー' : 'Visible galleries';
  String get alwaysVisibleLabel => isJapanese ? '常に表示' : 'Always visible';
  String get latestFeedAll =>
      isJapanese ? '最新順（すべて）' : 'Latest (All)';
  String get latestFeedVideos =>
      isJapanese ? '最新順（動画のみ）' : 'Latest (Videos)';
  String get randomSelectionAll =>
      isJapanese ? 'ランダム選択（すべて）' : 'Random selection (All)';
  String get randomSelectionVideos =>
      isJapanese ? 'ランダム選択（動画のみ）' : 'Random selection (Videos)';
  String get userSearch => isJapanese ? 'ユーザー検索' : 'User Search';
  String get noPinnedFavoritesYet => isJapanese
      ? 'ピン留めされたお気に入りはまだありません\nアカウントのピンアイコンをタップして追加'
      : 'No pinned favorites yet\nTap the pin icon on a favorite account to add';
  String get noFavoritesYet =>
      isJapanese ? 'お気に入りはまだありません\nユーザーカードのハートをタップして追加' : 'No favorites yet\nTap the heart icon on a user card to add';
  String get noCandidatesYet =>
      isJapanese ? '候補はまだありません' : 'No candidates yet';
  String get noOthersYet =>
      isJapanese ? '該当するアカウントはありません' : 'No other accounts yet';
  String get noUnavailableYet =>
      isJapanese ? '取得不可のアカウントはありません' : 'No unavailable accounts';
  String get noCategoryPostsYet => isJapanese
      ? 'このカテゴリに分類されたアカウントはまだありません'
      : 'No classified accounts in this category yet';
  String get clearUnavailable => isJapanese ? '取得不可を解除' : 'Clear unavailable';
  String clearedUnavailableSuccess(String username) => isJapanese
      ? '@$username の取得不可を解除しました'
      : 'Cleared unavailable status for @$username';
  String get noPostsFound =>
      isJapanese ? 'ポストが見つかりませんでした' : 'No posts found';
  String get noVideosFound =>
      isJapanese ? '動画が見つかりませんでした' : 'No videos found';
  String get noPinnedFavoriteUsersRegistered => isJapanese
      ? 'ピン留めされたお気に入りユーザーが登録されていません'
      : 'No pinned favorite users registered';
  String get noFavoriteUsersRegistered =>
      isJapanese ? 'お気に入りユーザーが登録されていません' : 'No favorite users registered';
  String get userNotFound => isJapanese ? 'ユーザーが見つかりません' : 'User not found';

  String selectedCount(int count) =>
      isJapanese ? '$count 件選択中' : '$count selected';
  String deletedCount(int count) =>
      isJapanese ? '$count 件を削除しました' : '$count item(s) deleted';
  String accountMediaSummary(
    int mediaCount,
    int postCount, {
    int? xMediaCount,
  }) {
    if (xMediaCount != null) {
      return isJapanese
          ? '$mediaCount件 ($postCount / $xMediaCount投稿)'
          : '$mediaCount media ($postCount / $xMediaCount posts)';
    }
    return isJapanese
        ? '$mediaCount件 ($postCount投稿)'
        : '$mediaCount media ($postCount posts)';
  }

  // --- Toast Notifications & SnackBars [JA: 通知・スナックバー / EN: Toast Notifications & SnackBars] ---

  String pinnedToTop(String username) =>
      isJapanese ? '@$username を一番上に移動しました' : 'Pinned @$username to top';
  String unpinnedFromTop(String username) =>
      isJapanese ? '@$username のピン留めを解除しました' : 'Unpinned @$username';
  String addedToQueue(String username) =>
      isJapanese ? 'キューに追加しました: @$username' : 'Added to fetch queue: @$username';
  String get failedToAddToQueue =>
      isJapanese ? 'キューへの追加に失敗しました' : 'Failed to add to queue';
  String deletedUserSuccess(String username) =>
      isJapanese ? '@$username を削除しました' : 'Deleted user @$username';
  String deleteFailed(String error) =>
      isJapanese ? '削除失敗: $error' : 'Failed to delete: $error';
  String get deleteFailedGeneric =>
      isJapanese ? '削除に失敗しました' : 'Failed to delete';
  String linkOpenError(String error) =>
      isJapanese ? 'リンクを開けませんでした: $error' : 'Failed to open link: $error';
  String get failedToLoadImagesCheckUser => isJapanese
      ? '画像を読み込めませんでした。\n対象ユーザーが存在するか確認してください。'
      : 'Failed to load images.\nPlease check if the target user exists.';

  // --- Dialogs [JA: ダイアログ / EN: Dialogs] ---

  String get deleteConfirmTitle =>
      isJapanese ? '削除確認' : 'Confirm Delete';
  String deleteImagesConfirmMessage(int count) =>
      isJapanese ? '$count 件の画像を削除しますか？' : 'Delete $count image(s)?';
  String get deleteAllDataWarning =>
      isJapanese ? '全てのデータが削除されます' : 'All data will be deleted';
  String get deleteUserTitle =>
      isJapanese ? 'ユーザー削除' : 'Delete User';
  String deleteUserConfirmTitle(String username) =>
      isJapanese ? 'ユーザー @$username を削除しますか？' : 'Delete user @$username?';
  String deleteUserConfirmMessage(String username) => isJapanese
      ? 'ユーザー @$username と、そのすべてのポストをマスターGistおよびローカルキャッシュから完全に削除しますか？\n(Gist自体の削除ではなく、インデックスからの除外です)'
      : 'Permanently remove @$username and all posts from Master Gist and local cache?\n(Removes from gallery index; does not delete the Gist itself)';

  String get userSearchHint =>
      isJapanese ? 'ユーザーIDを検索 (2文字以上)' : 'Search user ID (2+ chars)';
  String minSearchQueryLengthError(int minLength) => isJapanese
      ? '$minLength文字以上入力してください'
      : 'Please enter at least $minLength characters';
  String tooltipAddNewUser(String username) =>
      isJapanese ? '@$username を新規追加' : 'Add new user @$username';
  String get unlockGalleryTitle =>
      isJapanese ? 'ギャラリーのロック解除' : 'Unlock Gallery';
  String get enterGistIdPrompt =>
      isJapanese ? 'Gist IDを入力してください:' : 'Please enter Gist ID:';
  String get enterGistIdError =>
      isJapanese ? 'Gist IDを入力してください' : 'Please enter Gist ID';
  String get gistIdLabel => 'Gist ID';
  String get waitingForAuthentication =>
      isJapanese ? '認証待ち...' : 'Waiting for authentication...';

  String get appendConfigTitle =>
      isJapanese ? '追加設定' : 'Fetch Settings';
  String get fetchCountLabel =>
      isJapanese ? '取得件数' : 'Fetch Count';
  String get stopOnExistingLabel =>
      isJapanese ? 'ストップオン' : 'Stop on Existing';
  String get skipExistingLabel =>
      isJapanese ? 'スキップ' : 'Skip Existing';
  String get fromScratchLabel =>
      isJapanese ? '初めから' : 'From Scratch';
  String get fetchAllLabel =>
      isJapanese ? '全件取得' : 'Fetch All';
  String get fetchAllDisabledTooltip => isJapanese
      ? '全件取得・分類済みのため選択不可'
      : 'Disabled (already fetched & classified)';
  String get fetchAllHint => isJapanese
      ? '初回ポストまで全件取得（既存のGistデータは保持）'
      : 'Fetch all posts from the first post (keeps saved Gist posts)';

  // --- Gist & Auth [JA: Gist・認証関連 / EN: Gist & Authentication] ---

  String get pleaseLoginWithMasterGist =>
      isJapanese ? 'マスターGist IDでログインしてください' : 'Please log in with Master Gist ID';
  String get savingToGist =>
      isJapanese ? 'Gistに保存中...' : 'Saving to Gist...';
  String get saveCompleted =>
      isJapanese ? '保存完了' : 'Save Completed';
  String get saveFailed =>
      isJapanese ? 'Gistへの保存に失敗しました' : 'Failed to save to Gist';
  String get saveGistIdNote => isJapanese
      ? 'Gist IDをメモしておくと再インストール後に復元できます：'
      : 'Save this Gist ID to restore your favorites after reinstallation:';
  String autoUnfavoritedSyncedNotice(int count) => isJapanese
      ? '自動解除済みの $count 件は上書きせず、アプリ側からもお気に入り解除しました'
      : 'Kept $count auto-unfavorited account${count == 1 ? '' : 's'} removed and synced locally';
  String get loadFromGistTitle =>
      isJapanese ? 'Gistから読込' : 'Load from Gist';
  String get loadingFromGist =>
      isJapanese ? '読込中...' : 'Loading from Gist...';
  String get loadedFavoritesSuccess =>
      isJapanese ? 'お気に入りを読み込みました' : 'Loaded favorites successfully';
  String get loadFailedCheckId =>
      isJapanese ? '読込に失敗しました。Gist IDを確認してください' : 'Load failed. Please check Gist ID';
  String get deletingProgress =>
      isJapanese ? '削除中...' : 'Deleting...';
  String get videoLoadFailed =>
      isJapanese ? '動画の読み込みに失敗しました' : 'Failed to load video';

  // --- GitHub API & Rate Limit [JA: GitHub API & レート制限 / EN: GitHub API & Rate Limiting] ---

  String get rateLimitExceeded =>
      isJapanese ? 'GitHub APIのレート制限に達しました' : 'GitHub API rate limit exceeded';

  String rateLimitResetTime(String timeStr, int? minutes) {
    if (isJapanese) {
      return minutes != null
          ? ' (解除予定: $timeStr頃、約$minutes分後)'
          : ' (解除予定: $timeStr頃)';
    } else {
      return minutes != null
          ? ' (Resets at ~$timeStr, in ~$minutes min)'
          : ' (Resets at ~$timeStr)';
    }
  }

  String rateLimitRetryAfter(int minutes) =>
      isJapanese ? ' (約$minutes分後に再試行可能)' : ' (Retry in ~$minutes min)';

  String get githubAuthFailed => isJapanese
      ? 'GitHubの認証に失敗しました。トークンを確認してください。'
      : 'GitHub authentication failed. Please check your token.';

  String githubAccessDenied(String? detail) {
    final d = detail != null && detail.isNotEmpty ? ' ($detail)' : '';
    return isJapanese
        ? 'GitHub APIのアクセスが拒否されました(HTTP 403)$d'
        : 'GitHub API access denied (HTTP 403)$d';
  }

  String get gistNotFound =>
      isJapanese ? '指定されたGistが見つかりません。' : 'Specified Gist was not found.';

  String networkError(String error) =>
      isJapanese ? '通信エラーが発生しました: $error' : 'Network error: $error';

  String masterGistUpdateFailed(String? detail) {
    final d = detail != null && detail.isNotEmpty ? ': $detail' : '';
    return isJapanese ? 'マスターGistの更新に失敗しました$d' : 'Failed to update Master Gist$d';
  }

  String gistUpdateFailed(String? detail) {
    final d = detail != null && detail.isNotEmpty ? ': $detail' : '';
    return isJapanese ? 'Gist の更新に失敗しました$d' : 'Failed to update Gist$d';
  }

  String get masterGistIdNotSet => isJapanese
      ? 'マスターGist IDが設定されていません'
      : 'Master Gist ID is not set';

  String get invalidGistIdError =>
      isJapanese ? '無効なパスワード（Gist ID）です' : 'Invalid Password (ID)';

  String get networkOrInvalidIdError => isJapanese
      ? '通信エラーまたは無効なIDです'
      : 'Network error or invalid ID';

  String failedToLoadUserGallery(String gistId) => isJapanese
      ? 'ユーザーギャラリーの読み込みに失敗しました ($gistId)'
      : 'Failed to load user gallery ($gistId)';

  String failedToLoadGist(String gistId) => isJapanese
      ? 'Gistの読み込みに失敗しました ($gistId)'
      : 'Failed to load gist ($gistId)';

  String failedToFetchBatchGist(String gistId) => isJapanese
      ? 'バッチGistの取得に失敗しました ($gistId)'
      : 'Failed to fetch batch gist ($gistId)';

  // --- データ取得元切替 (X / Instagram / TikTok) ---
  String get tooltipSwitchDataSource => isJapanese
      ? '取得元を切り替え (X / Instagram / TikTok)'
      : 'Switch source (X / Instagram / TikTok)';
  String verifyingOnSource(String source) =>
      isJapanese ? '$sourceで確認中...' : 'Verifying on $source...';
  String userNotFoundOnSource(String username, String source) => isJapanese
      ? '@$username は$sourceで見つかりませんでした'
      : '@$username was not found on $source';
  String switchedDataSource(String source) =>
      isJapanese ? '取得元を $source に切り替えました' : 'Switched source to $source';

  // --- モバイル通信（非Wi-Fi）確認ガード ---
  String get cellularConfirmTitle =>
      isJapanese ? 'モバイル通信の確認' : 'Mobile Data Confirmation';
  String get cellularConfirmMessage => isJapanese
      ? 'Wi-Fi に接続されていません（4G/5G 等のモバイル通信）。パケット通信量が発生しますが、接続してよろしいですか？'
      : 'Not connected to Wi-Fi (using mobile data such as 4G/5G). Data charges may apply. Do you want to continue?';
  String get cellularContinue => isJapanese ? '接続する' : 'Continue';
  String get cellularWaitForWifi => isJapanese ? 'Wi-Fi を待つ' : 'Wait for Wi-Fi';
  String get cellularCloseApp => isJapanese ? 'アプリ終了' : 'Close app';
  String get cellularWaitingTitle =>
      isJapanese ? 'Wi-Fi 接続待ち' : 'Waiting for Wi-Fi';
  String get cellularWaitingMessage => isJapanese
      ? 'パケット通信量節約のため通信を一時停止しています。Wi-Fi に接続されると自動で再開します。'
      : 'Network access is paused to save mobile data. The app will resume automatically once connected to Wi-Fi.';
  String get allowMobileWithoutPromptLabel => isJapanese
      ? 'モバイル通信時に確認なしで接続'
      : 'Connect on mobile data without prompt';
}

/// [JA] AppLocalizations のローダーデリゲート（システム言語自動追従）
/// [EN] LocalizationsDelegate for AppLocalizations (automatically follows system language)
class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) {
    return ['ja', 'en'].contains(locale.languageCode);
  }

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(AppLocalizations(locale));
  }

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}
