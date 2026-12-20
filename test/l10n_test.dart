import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';

void main() {
  group('AppLocalizations Tests', () {
    test('Japanese locale returns accurate Japanese strings', () {
      final l10n = AppLocalizations(const Locale('ja'));

      expect(l10n.isJapanese, isTrue);
      expect(l10n.cancel, 'キャンセル');
      expect(l10n.delete, '削除');
      expect(l10n.fetchImages, '画像取得');
      expect(l10n.refreshMediaUrls, 'URLを更新');
      expect(l10n.refreshMediaUrlsConfirmTitle, 'URL更新を予約');
      expect(
        l10n.refreshMediaUrlsConfirmMessage('Favorites', 3),
        'Favorites（3件のアカウント）の期限切れメディアURL更新をキューに登録します。次回のクロール実行時に反映されます。',
      );
      expect(
        l10n.refreshMediaUrlsQueued(3),
        '3件のアカウントのURL更新をキューに登録しました（次回クロールで反映）',
      );
      expect(l10n.refreshMediaUrlsNoTargets, '更新対象のアカウントがありません');
      expect(
        l10n.userFetchUnsupported('TikTok'),
        'TikTok では個別取得に非対応です',
      );
      expect(l10n.rowHeightStandardLabel, '行の高さ基準');
      expect(l10n.rowHeightShortest, '最小縦幅');
      expect(l10n.rowHeightTallest, '最大縦幅');
      expect(l10n.randomViewModeLabel, 'ランダム表示形式');
      expect(l10n.randomViewModeHorizontal, '横スワイプ（従来）');
      expect(l10n.randomViewModeVertical, '縦スクロール（1列）');
      expect(l10n.tooltipSwitchRandomViewMode, '表示形式を切り替え');
      expect(l10n.randomDateFilterLabel, 'ランダム期間');
      expect(l10n.randomDateFilterAll, '全期間');
      expect(l10n.randomDateFilterRecentDays(30), '直近30日');
      expect(l10n.randomDateFilterCustomDays, '直近日数を指定...');
      expect(l10n.randomDateFilterCustomDaysTitle, '直近日数を指定');
      expect(l10n.randomDateFilterCustomRange, '期間を指定...');
      expect(l10n.noPostsInSelectedDateRange, '指定期間内の投稿が見つかりませんでした');
      expect(l10n.changeDateRange, '期間を変更');
      expect(l10n.tooltipSwitchToHorizontal, '横方向レイアウトに切り替え');
      expect(l10n.tooltipToggleGap, '画像の隙間を切り替え');
      expect(l10n.tooltipPinToTop, '一番上に移動');
      expect(l10n.tooltipUnpin, 'ピン留めを解除');
      expect(l10n.tooltipFollowingBadge, 'フォロー中');
      expect(l10n.tooltipFullFetchedBadge, '全件取得済み');
      expect(l10n.tooltipFullClassifiedBadge, '全件取得・分類済み');
      expect(l10n.tooltipBadgeFilter, 'バッジで絞り込み');
      expect(l10n.badgeFilterAll, 'すべて');
      expect(l10n.badgeFilterGreen, '全件取得・分類済み');
      expect(l10n.badgeFilterOrange, '全件取得済み');
      expect(l10n.badgeFilterNone, 'バッジなし');
      expect(
        l10n.noAccountsMatchingBadgeFilter,
        '選択中のバッジ条件に一致するアカウントはありません',
      );
      expect(l10n.followingFilterLabel, 'フォロー状態');
      expect(l10n.followingFilterAll, 'すべて');
      expect(l10n.followingFilterFollowing, 'フォロー中のみ');
      expect(l10n.followingFilterNotFollowing, '未フォローのみ');
      expect(
        l10n.noAccountsMatchingFollowingFilter,
        'フォロー中のアカウントはありません',
      );
      expect(
        l10n.noAccountsMatchingNotFollowingFilter,
        '未フォローのアカウントはありません',
      );
      expect(
        l10n.noAccountsMatchingFilters,
        '現在のフィルター条件に一致するアカウントはありません',
      );
      expect(
        l10n.tooltipStatusPinned,
        'ピン留め中（タップでお気に入り解除・長押しでピン解除）',
      );
      expect(
        l10n.tooltipStatusFavorite,
        'お気に入り（タップで解除・長押しでピン留め）',
      );
      expect(
        l10n.tooltipStatusNotFavorite,
        'お気に入りに追加（長押しでピン留め）',
      );
      expect(l10n.selectedCount(3), '3 件選択中');
      expect(l10n.pinnedToTop('user1'), '@user1 を一番上に移動しました');
      expect(l10n.unpinnedFromTop('user1'), '@user1 のピン留めを解除しました');
      expect(l10n.appendConfigTitle, '追加設定');
      expect(l10n.fetchCountLabel, '取得件数');
      expect(l10n.stopOnExistingLabel, 'ストップオン');
      expect(l10n.skipExistingLabel, 'スキップ');
      expect(l10n.fromScratchLabel, '初めから');
      expect(l10n.fetchAllLabel, '全件取得');
      expect(l10n.fetchAllDisabledTooltip, '全件取得・分類済みのため選択不可');
      expect(l10n.fetchAllHint, '初回ポストまで全件取得（既存のGistデータは保持）');
      expect(l10n.load, '読込');
      expect(
        l10n.autoUnfavoritedSyncedNotice(2),
        '自動解除済みの 2 件は上書きせず、アプリ側からもお気に入り解除しました',
      );
      expect(l10n.saveGistIdNote, 'Gist IDをメモしておくと再インストール後に復元できます：');
      expect(l10n.rateLimitExceeded, 'GitHub APIのレート制限に達しました');
      expect(l10n.rateLimitResetTime('18:30', 10), ' (解除予定: 18:30頃、約10分後)');
      expect(l10n.githubAuthFailed, 'GitHubの認証に失敗しました。トークンを確認してください。');
      expect(l10n.githubAccessDenied(null), 'GitHub APIのアクセスが拒否されました(HTTP 403)');
      expect(l10n.gistNotFound, '指定されたGistが見つかりません。');
      expect(l10n.unlock, '解除');
      expect(l10n.unlockGalleryTitle, 'ギャラリーのロック解除');
      expect(l10n.enterGistIdPrompt, 'Gist IDを入力してください:');
      expect(l10n.enterGistIdError, 'Gist IDを入力してください');
      expect(l10n.gistIdLabel, 'Gist ID');
      expect(l10n.execute, '実行');
      expect(l10n.reload, '再読み込み');
      expect(l10n.gridColumnsLabel, '列数');
      expect(l10n.randomDateFilterCustomDaysHint, '日数（例: 14）');
      expect(l10n.randomDateFilterCustomDaysError, '1以上の整数を入力してください');
      expect(l10n.show, '表示');
      expect(l10n.tooltipDeleteUser, 'ユーザーを削除');
      expect(l10n.tabFavorites, 'お気に入り');
      expect(l10n.tabUsers, 'ユーザー');
      expect(l10n.tabCandidate, '候補');
      expect(
        l10n.noFavoritesYet,
        'お気に入りはまだありません\nユーザーカードのハートをタップして追加',
      );
      expect(l10n.noCandidatesYet, '候補はまだありません');
      expect(l10n.noPostsFound, 'ポストが見つかりませんでした');
      expect(l10n.noFavoriteUsersRegistered, 'お気に入りユーザーが登録されていません');
      expect(l10n.deletedCount(3), '3 件を削除しました');
      expect(l10n.accountMediaSummary(248, 120), '248件 (120投稿)');
      expect(
        l10n.accountMediaSummary(248, 120, xMediaCount: 850),
        '248件 (120 / 850投稿)',
      );
      expect(l10n.addedToQueue('user1'), 'キューに追加しました: @user1');
      expect(l10n.failedToAddToQueue, 'キューへの追加に失敗しました');
      expect(l10n.deletedUserSuccess('user1'), '@user1 を削除しました');
      expect(l10n.deleteConfirmTitle, '削除確認');
      expect(l10n.deleteImagesConfirmMessage(2), '2 件の画像を削除しますか？');
      expect(l10n.deleteUserTitle, 'ユーザー削除');
      expect(
        l10n.deleteUserConfirmMessage('user1'),
        'ユーザー @user1 と、そのすべてのポストをマスターGistおよびローカルキャッシュから完全に削除しますか？\n(Gist自体の削除ではなく、インデックスからの除外です)',
      );
      expect(l10n.pleaseLoginWithMasterGist, 'マスターGist IDでログインしてください');
      expect(l10n.savingToGist, 'Gistに保存中...');
      expect(l10n.saveCompleted, '保存完了');
      expect(l10n.saveFailed, 'Gistへの保存に失敗しました');
      expect(l10n.loadFromGistTitle, 'Gistから読込');
      expect(l10n.loadingFromGist, '読込中...');
      expect(l10n.loadedFavoritesSuccess, 'お気に入りを読み込みました');
      expect(l10n.loadFailedCheckId, '読込に失敗しました。Gist IDを確認してください');
      expect(l10n.deletingProgress, '削除中...');
      expect(l10n.rateLimitRetryAfter(5), ' (約5分後に再試行可能)');
      expect(l10n.waitingForAuthentication, '認証待ち...');
      expect(l10n.deleteAllDataWarning, '全てのデータが削除されます');
      expect(l10n.deleteFailedGeneric, '削除に失敗しました');
      expect(l10n.deleteUserConfirmTitle('user1'), 'ユーザー @user1 を削除しますか？');
      expect(l10n.linkOpenError('err'), 'リンクを開けませんでした: err');
      expect(
        l10n.failedToLoadImagesCheckUser,
        '画像を読み込めませんでした。\n対象ユーザーが存在するか確認してください。',
      );
      expect(l10n.tooltipMute, '消音');
      expect(l10n.tooltipUnmute, '消音解除');
      expect(l10n.tooltipOpenOriginalPost, '元の投稿を開く');
      expect(l10n.tooltipSaveToGist, 'Gistに保存');
      expect(l10n.tooltipLoadFromGist, 'Gistから読込');
      expect(l10n.postedAt('2026-11-30 10:00'), '投稿日時: 2026-11-30 10:00');
      expect(l10n.viewOriginalPost, '元の投稿を見る');
      expect(l10n.videoLoadFailed, '動画の読み込みに失敗しました');
      expect(l10n.latestFeedAll, '最新順（すべて）');
      expect(l10n.latestFeedVideos, '最新順（動画のみ）');
      expect(l10n.randomSelectionAll, 'ランダム選択（すべて）');
      expect(l10n.randomSelectionVideos, 'ランダム選択（動画のみ）');
      expect(l10n.noVideosFound, '動画が見つかりませんでした');
      expect(l10n.invalidGistIdError, '無効なパスワード（Gist ID）です');
      expect(l10n.networkOrInvalidIdError, '通信エラーまたは無効なIDです');
      expect(l10n.gistUpdateFailed(null), 'Gist の更新に失敗しました');
      expect(l10n.gistUpdateFailed('timeout'), 'Gist の更新に失敗しました: timeout');
      expect(l10n.masterGistIdNotSet, 'マスターGist IDが設定されていません');
      expect(l10n.failedToLoadUserGallery('g1'), 'ユーザーギャラリーの読み込みに失敗しました (g1)');
      expect(l10n.failedToLoadGist('g1'), 'Gistの読み込みに失敗しました (g1)');
      expect(l10n.failedToFetchBatchGist('g1'), 'バッチGistの取得に失敗しました (g1)');
      expect(l10n.columnsCount(2), '2列');
      expect(l10n.networkError('err'), '通信エラーが発生しました: err');
      expect(l10n.masterGistUpdateFailed(null), 'マスターGistの更新に失敗しました');
      expect(
        l10n.tooltipSwitchDataSource,
        '取得元を切り替え (X / Instagram / TikTok)',
      );
      expect(l10n.verifyingOnSource('Instagram'), 'Instagramで確認中...');
      expect(
        l10n.userNotFoundOnSource('user1', 'Instagram'),
        '@user1 はInstagramで見つかりませんでした',
      );
      expect(
        l10n.switchedDataSource('Instagram'),
        '取得元を Instagram に切り替えました',
      );
      expect(l10n.userSearchHint, 'ユーザーIDを検索 (2文字以上)');
      expect(l10n.minSearchQueryLengthError(2), '2文字以上入力してください');
      expect(l10n.tabOthers, 'その他');
      expect(l10n.noOthersYet, '該当するアカウントはありません');
      expect(l10n.tabPinned, 'ピン留め');
      expect(l10n.noPinnedFavoritesYet, 'ピン留めされたお気に入りはまだありません\nアカウントのピンアイコンをタップして追加');
      expect(l10n.noPinnedFavoriteUsersRegistered, 'ピン留めされたお気に入りユーザーが登録されていません');
      expect(l10n.tabUnavailable, '取得不可');
      expect(l10n.tabCatReal, '実写人物');
      expect(l10n.tabCatAnime, 'アニメ人物');
      expect(l10n.tabCatOther, 'その他(画像)');
      expect(l10n.selectAll, 'すべて選択');
      expect(l10n.noCategoryPostsYet, 'このカテゴリに分類されたアカウントはまだありません');
      expect(l10n.visibleGalleriesLabel, '表示するギャラリー');
      expect(l10n.alwaysVisibleLabel, '常に表示');
      expect(l10n.close, '閉じる');
      expect(l10n.cellularConfirmTitle, 'モバイル通信の確認');
      expect(
        l10n.cellularConfirmMessage,
        'Wi-Fi に接続されていません（4G/5G 等のモバイル通信）。パケット通信量が発生しますが、接続してよろしいですか？',
      );
      expect(l10n.cellularContinue, '接続する');
      expect(l10n.cellularWaitForWifi, 'Wi-Fi を待つ');
      expect(l10n.cellularCloseApp, 'アプリ終了');
      expect(l10n.cellularWaitingTitle, 'Wi-Fi 接続待ち');
      expect(
        l10n.cellularWaitingMessage,
        'パケット通信量節約のため通信を一時停止しています。Wi-Fi に接続されると自動で再開します。',
      );
      expect(l10n.allowMobileWithoutPromptLabel, 'モバイル通信時に確認なしで接続');
      expect(l10n.noUnavailableYet, '取得不可のアカウントはありません');
      expect(l10n.clearUnavailable, '取得不可を解除');
      expect(
        l10n.clearedUnavailableSuccess('sample'),
        '@sample の取得不可を解除しました',
      );
      expect(l10n.tooltipAddNewUser('aro'), '@aro を新規追加');
    });

    test('English locale returns accurate English strings', () {
      final l10n = AppLocalizations(const Locale('en'));

      expect(l10n.isJapanese, isFalse);
      expect(l10n.cancel, 'Cancel');
      expect(l10n.delete, 'Delete');
      expect(l10n.fetchImages, 'Fetch images');
      expect(l10n.refreshMediaUrls, 'Refresh URLs');
      expect(l10n.refreshMediaUrlsConfirmTitle, 'Queue URL Refresh');
      expect(
        l10n.refreshMediaUrlsConfirmMessage('Favorites', 3),
        'Queue expired media URL refresh for Favorites (3 accounts). Updates will be applied on the next crawl.',
      );
      expect(
        l10n.refreshMediaUrlsConfirmMessage('@sample', 1),
        'Queue expired media URL refresh for @sample (1 account). Updates will be applied on the next crawl.',
      );
      expect(
        l10n.refreshMediaUrlsQueued(1),
        'Queued URL refresh for 1 account (applied on next crawl)',
      );
      expect(l10n.refreshMediaUrlsNoTargets, 'No accounts to refresh');
      expect(
        l10n.userFetchUnsupported('TikTok'),
        'Individual fetch is not supported on TikTok',
      );
      expect(l10n.rowHeightStandardLabel, 'Row Height Basis');
      expect(l10n.rowHeightShortest, 'Minimum Height');
      expect(l10n.rowHeightTallest, 'Maximum Height');
      expect(l10n.randomViewModeLabel, 'Random View Mode');
      expect(l10n.randomViewModeHorizontal, 'Horizontal Swipe');
      expect(l10n.randomViewModeVertical, 'Vertical Scroll (1 Column)');
      expect(l10n.tooltipSwitchRandomViewMode, 'Switch view mode');
      expect(l10n.randomDateFilterLabel, 'Random Date Range');
      expect(l10n.randomDateFilterAll, 'All time');
      expect(l10n.randomDateFilterRecentDays(1), 'Last 1 day');
      expect(l10n.randomDateFilterRecentDays(30), 'Last 30 days');
      expect(l10n.randomDateFilterCustomDays, 'Custom recent days...');
      expect(l10n.randomDateFilterCustomDaysTitle, 'Custom Recent Days');
      expect(l10n.randomDateFilterCustomRange, 'Select date range...');
      expect(
        l10n.noPostsInSelectedDateRange,
        'No posts found in the selected date range',
      );
      expect(l10n.changeDateRange, 'Change date range');
      expect(l10n.tooltipSwitchToHorizontal, 'Switch to horizontal layout');
      expect(l10n.tooltipToggleGap, 'Toggle image gap');
      expect(l10n.tooltipPinToTop, 'Pin to top');
      expect(l10n.tooltipUnpin, 'Unpin from top');
      expect(l10n.tooltipFollowingBadge, 'Following');
      expect(l10n.tooltipFullFetchedBadge, 'All posts fetched');
      expect(
        l10n.tooltipFullClassifiedBadge,
        'All posts fetched & classified',
      );
      expect(l10n.tooltipBadgeFilter, 'Filter by badge');
      expect(l10n.badgeFilterAll, 'All');
      expect(l10n.badgeFilterGreen, 'Fetched & classified');
      expect(l10n.badgeFilterOrange, 'All posts fetched');
      expect(l10n.badgeFilterNone, 'No badge');
      expect(
        l10n.noAccountsMatchingBadgeFilter,
        'No accounts match the selected badge filter',
      );
      expect(l10n.followingFilterLabel, 'Following Filter');
      expect(l10n.followingFilterAll, 'All');
      expect(l10n.followingFilterFollowing, 'Following only');
      expect(l10n.followingFilterNotFollowing, 'Not following');
      expect(
        l10n.noAccountsMatchingFollowingFilter,
        'No followed accounts found',
      );
      expect(
        l10n.noAccountsMatchingNotFollowingFilter,
        'No unfollowed accounts found',
      );
      expect(
        l10n.noAccountsMatchingFilters,
        'No accounts match the active filters',
      );
      expect(
        l10n.tooltipStatusPinned,
        'Pinned (tap to unfavorite, long-press to unpin)',
      );
      expect(
        l10n.tooltipStatusFavorite,
        'Favorite (tap to remove, long-press to pin)',
      );
      expect(
        l10n.tooltipStatusNotFavorite,
        'Add to favorites (long-press to pin)',
      );
      expect(l10n.selectedCount(3), '3 selected');
      expect(l10n.pinnedToTop('user1'), 'Pinned @user1 to top');
      expect(l10n.unpinnedFromTop('user1'), 'Unpinned @user1');
      expect(l10n.appendConfigTitle, 'Fetch Settings');
      expect(l10n.fetchCountLabel, 'Fetch Count');
      expect(l10n.stopOnExistingLabel, 'Stop on Existing');
      expect(l10n.skipExistingLabel, 'Skip Existing');
      expect(l10n.fromScratchLabel, 'From Scratch');
      expect(l10n.fetchAllLabel, 'Fetch All');
      expect(
        l10n.fetchAllDisabledTooltip,
        'Disabled (already fetched & classified)',
      );
      expect(
        l10n.fetchAllHint,
        'Fetch all posts from the first post (keeps saved Gist posts)',
      );
      expect(l10n.load, 'Load');
      expect(l10n.saveGistIdNote, 'Save this Gist ID to restore your favorites after reinstallation:');
      expect(
        l10n.autoUnfavoritedSyncedNotice(1),
        'Kept 1 auto-unfavorited account removed and synced locally',
      );
      expect(
        l10n.autoUnfavoritedSyncedNotice(3),
        'Kept 3 auto-unfavorited accounts removed and synced locally',
      );
      expect(l10n.rateLimitExceeded, 'GitHub API rate limit exceeded');
      expect(l10n.rateLimitResetTime('18:30', 10), ' (Resets at ~18:30, in ~10 min)');
      expect(l10n.githubAuthFailed, 'GitHub authentication failed. Please check your token.');
      expect(l10n.githubAccessDenied(null), 'GitHub API access denied (HTTP 403)');
      expect(l10n.gistNotFound, 'Specified Gist was not found.');
      expect(l10n.unlock, 'Unlock');
      expect(l10n.unlockGalleryTitle, 'Unlock Gallery');
      expect(l10n.enterGistIdPrompt, 'Please enter Gist ID:');
      expect(l10n.enterGistIdError, 'Please enter Gist ID');
      expect(l10n.gistIdLabel, 'Gist ID');
      expect(l10n.execute, 'Execute');
      expect(l10n.reload, 'Reload');
      expect(l10n.gridColumnsLabel, 'Columns');
      expect(l10n.randomDateFilterCustomDaysHint, 'Days (e.g. 14)');
      expect(
        l10n.randomDateFilterCustomDaysError,
        'Enter a positive integer (1 or more)',
      );
      expect(l10n.show, 'Show');
      expect(l10n.tooltipDeleteUser, 'Delete user');
      expect(l10n.tabFavorites, 'Favorites');
      expect(l10n.tabUsers, 'Users');
      expect(l10n.tabCandidate, 'Candidates');
      expect(
        l10n.noFavoritesYet,
        'No favorites yet\nTap the heart icon on a user card to add',
      );
      expect(l10n.noCandidatesYet, 'No candidates yet');
      expect(l10n.noPostsFound, 'No posts found');
      expect(l10n.noFavoriteUsersRegistered, 'No favorite users registered');
      expect(l10n.deletedCount(3), '3 item(s) deleted');
      expect(l10n.accountMediaSummary(248, 120), '248 media (120 posts)');
      expect(
        l10n.accountMediaSummary(248, 120, xMediaCount: 850),
        '248 media (120 / 850 posts)',
      );
      expect(l10n.addedToQueue('user1'), 'Added to fetch queue: @user1');
      expect(l10n.failedToAddToQueue, 'Failed to add to queue');
      expect(l10n.deletedUserSuccess('user1'), 'Deleted user @user1');
      expect(l10n.deleteConfirmTitle, 'Confirm Delete');
      expect(l10n.deleteImagesConfirmMessage(2), 'Delete 2 image(s)?');
      expect(l10n.deleteUserTitle, 'Delete User');
      expect(
        l10n.deleteUserConfirmMessage('user1'),
        'Permanently remove @user1 and all posts from Master Gist and local cache?\n(Removes from gallery index; does not delete the Gist itself)',
      );
      expect(
        l10n.pleaseLoginWithMasterGist,
        'Please log in with Master Gist ID',
      );
      expect(l10n.savingToGist, 'Saving to Gist...');
      expect(l10n.saveCompleted, 'Save Completed');
      expect(l10n.saveFailed, 'Failed to save to Gist');
      expect(l10n.loadFromGistTitle, 'Load from Gist');
      expect(l10n.loadingFromGist, 'Loading from Gist...');
      expect(l10n.loadedFavoritesSuccess, 'Loaded favorites successfully');
      expect(l10n.loadFailedCheckId, 'Load failed. Please check Gist ID');
      expect(l10n.deletingProgress, 'Deleting...');
      expect(l10n.rateLimitRetryAfter(5), ' (Retry in ~5 min)');
      expect(l10n.waitingForAuthentication, 'Waiting for authentication...');
      expect(l10n.deleteAllDataWarning, 'All data will be deleted');
      expect(l10n.deleteFailedGeneric, 'Failed to delete');
      expect(l10n.deleteUserConfirmTitle('user1'), 'Delete user @user1?');
      expect(l10n.linkOpenError('err'), 'Failed to open link: err');
      expect(
        l10n.failedToLoadImagesCheckUser,
        'Failed to load images.\nPlease check if the target user exists.',
      );
      expect(l10n.tooltipMute, 'Mute');
      expect(l10n.tooltipUnmute, 'Unmute');
      expect(l10n.tooltipOpenOriginalPost, 'Open original post');
      expect(l10n.tooltipSaveToGist, 'Save to Gist');
      expect(l10n.tooltipLoadFromGist, 'Load from Gist');
      expect(l10n.postedAt('2026-11-30 10:00'), 'Posted: 2026-11-30 10:00');
      expect(l10n.viewOriginalPost, 'View original post');
      expect(l10n.videoLoadFailed, 'Failed to load video');
      expect(l10n.latestFeedAll, 'Latest (All)');
      expect(l10n.latestFeedVideos, 'Latest (Videos)');
      expect(l10n.randomSelectionAll, 'Random selection (All)');
      expect(l10n.randomSelectionVideos, 'Random selection (Videos)');
      expect(l10n.noVideosFound, 'No videos found');
      expect(l10n.invalidGistIdError, 'Invalid Password (ID)');
      expect(l10n.networkOrInvalidIdError, 'Network error or invalid ID');
      expect(l10n.gistUpdateFailed(null), 'Failed to update Gist');
      expect(l10n.gistUpdateFailed('timeout'), 'Failed to update Gist: timeout');
      expect(l10n.masterGistIdNotSet, 'Master Gist ID is not set');
      expect(l10n.failedToLoadUserGallery('g1'), 'Failed to load user gallery (g1)');
      expect(l10n.failedToLoadGist('g1'), 'Failed to load gist (g1)');
      expect(l10n.failedToFetchBatchGist('g1'), 'Failed to fetch batch gist (g1)');
      expect(l10n.columnsCount(1), '1 Column');
      expect(l10n.columnsCount(2), '2 Columns');
      expect(l10n.networkError('err'), 'Network error: err');
      expect(l10n.masterGistUpdateFailed(null), 'Failed to update Master Gist');
      expect(
        l10n.tooltipSwitchDataSource,
        'Switch source (X / Instagram / TikTok)',
      );
      expect(l10n.verifyingOnSource('Instagram'), 'Verifying on Instagram...');
      expect(
        l10n.userNotFoundOnSource('user1', 'Instagram'),
        '@user1 was not found on Instagram',
      );
      expect(
        l10n.switchedDataSource('Instagram'),
        'Switched source to Instagram',
      );
      expect(l10n.userSearchHint, 'Search user ID (2+ chars)');
      expect(l10n.minSearchQueryLengthError(2), 'Please enter at least 2 characters');
      expect(l10n.tabOthers, 'Others');
      expect(l10n.noOthersYet, 'No other accounts yet');
      expect(l10n.tabPinned, 'Pinned');
      expect(
        l10n.noPinnedFavoritesYet,
        'No pinned favorites yet\nTap the pin icon on a favorite account to add',
      );
      expect(
        l10n.noPinnedFavoriteUsersRegistered,
        'No pinned favorite users registered',
      );
      expect(l10n.tabUnavailable, 'Unavailable');
      expect(l10n.tabCatReal, 'Real People');
      expect(l10n.tabCatAnime, 'Anime Characters');
      expect(l10n.tabCatOther, 'Other Media');
      expect(l10n.selectAll, 'Select all');
      expect(
        l10n.noCategoryPostsYet,
        'No classified accounts in this category yet',
      );
      expect(l10n.visibleGalleriesLabel, 'Visible galleries');
      expect(l10n.alwaysVisibleLabel, 'Always visible');
      expect(l10n.close, 'Close');
      expect(l10n.cellularConfirmTitle, 'Mobile Data Confirmation');
      expect(
        l10n.cellularConfirmMessage,
        'Not connected to Wi-Fi (using mobile data such as 4G/5G). Data charges may apply. Do you want to continue?',
      );
      expect(l10n.cellularContinue, 'Continue');
      expect(l10n.cellularWaitForWifi, 'Wait for Wi-Fi');
      expect(l10n.cellularCloseApp, 'Close app');
      expect(l10n.cellularWaitingTitle, 'Waiting for Wi-Fi');
      expect(
        l10n.cellularWaitingMessage,
        'Network access is paused to save mobile data. The app will resume automatically once connected to Wi-Fi.',
      );
      expect(
        l10n.allowMobileWithoutPromptLabel,
        'Connect on mobile data without prompt',
      );
      expect(l10n.noUnavailableYet, 'No unavailable accounts');
      expect(l10n.clearUnavailable, 'Clear unavailable');
      expect(
        l10n.clearedUnavailableSuccess('sample'),
        'Cleared unavailable status for @sample',
      );
      expect(l10n.tooltipAddNewUser('aro'), 'Add new user @aro');
    });

    testWidgets('AppLocalizations.delegate automatically resolves system language', (tester) async {
      late AppLocalizations resolvedJa;
      late AppLocalizations resolvedEn;

      // 日本語環境
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ja'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              resolvedJa = AppLocalizations.of(context);
              return const SizedBox();
            },
          ),
        ),
      );
      expect(resolvedJa.isJapanese, isTrue);
      expect(resolvedJa.back, '戻る');

      // 英語環境
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              resolvedEn = AppLocalizations.of(context);
              return const SizedBox();
            },
          ),
        ),
      );
      expect(resolvedEn.isJapanese, isFalse);
      expect(resolvedEn.back, 'Back');
    });

    testWidgets('Hamburger menu displays localized items based on system locale', (tester) async {
      // 英語環境でのハンバーガーメニュー表示テスト
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            appBar: AppBar(
              actions: [
                Builder(
                  builder: (context) {
                    final l10n = AppLocalizations.of(context);
                    return PopupMenuButton<String>(
                      icon: const Icon(Icons.menu),
                      itemBuilder: (context) => [
                        CheckedPopupMenuItem<String>(
                          value: 'random',
                          checked: false,
                          child: Text(l10n.randomSelectionAll),
                        ),
                        PopupMenuItem(
                          value: 'search',
                          child: ListTile(
                            leading: const Icon(Icons.person_search),
                            title: Text(l10n.userSearch),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      );

      // ハンバーガーアイコンをタップ
      final menuButton = find.byIcon(Icons.menu);
      expect(menuButton, findsOneWidget);
      await tester.tap(menuButton);
      await tester.pumpAndSettle();

      // 英語のメニュー項目が表示されていること
      expect(find.text('Random selection (All)'), findsOneWidget);
      expect(find.text('User Search'), findsOneWidget);
      expect(find.text('ランダム選択（すべて）'), findsNothing);
      expect(find.text('ユーザー検索'), findsNothing);
    });
  });
}
