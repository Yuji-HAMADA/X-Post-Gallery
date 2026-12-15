import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../l10n/app_localizations.dart';
import '../../../models/data_source.dart';
import '../../../models/gallery_tab.dart';
import '../../../models/random_date_filter.dart';
import '../../../models/tweet_item.dart';
import '../../../services/gallery_repository.dart';
import '../../../utils/url_security.dart';
import '../../../viewmodels/gallery_viewmodel.dart';
import 'append_config_dialog.dart';

/// [JA] 進捗表示ダイアログを表示する
/// [EN] Displays a progress dialog with a message
void showProgressDialog(BuildContext context, {String? message}) {
  final l10n = AppLocalizations.of(context);
  showDialog(
    context: context,
    barrierDismissible: false,
    builder: (_) => AlertDialog(
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(message ?? l10n.deletingProgress),
        ],
      ),
    ),
  );
}

/// [JA] 削除確認ダイアログを表示する（true = 確認、false/null = キャンセル）
/// [EN] Displays a delete confirmation dialog (true = confirmed, false/null = cancelled)
Future<bool> showDeleteConfirmDialog(BuildContext context, int count) async {
  final l10n = AppLocalizations.of(context);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l10n.deleteConfirmTitle),
      content: Text(l10n.deleteImagesConfirmMessage(count)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(l10n.cancel),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
          onPressed: () => Navigator.pop(context, true),
          child: Text(l10n.delete),
        ),
      ],
    ),
  );
  return confirmed == true;
}

/// [JA] エラー SnackBar を表示する
/// [EN] Displays an error SnackBar
void showErrorSnackBar(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message), backgroundColor: Colors.redAccent),
  );
}

/// [JA] 成功 SnackBar を表示する
/// [EN] Displays a success SnackBar
void showSuccessSnackBar(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message), backgroundColor: Colors.green),
  );
}

/// [JA] 単一ポスト削除の確認ダイアログ〜削除実行〜結果通知までの共通フロー
/// [EN] Shared flow to confirm, delete a single post, and display the result SnackBar
Future<int?> confirmAndDeleteSingleTweet(
  BuildContext context,
  TweetItem item, {
  String? username,
  String? gistId,
  List<TweetItem>? allUserItems,
}) async {
  final l10n = AppLocalizations.of(context);
  final vm = context.read<GalleryViewModel?>();
  if (vm == null) return null;

  if (!await showDeleteConfirmDialog(context, 1) || !context.mounted) {
    return null;
  }

  showProgressDialog(context);
  final remainingCount = await vm.deleteSingleTweetItem(
    item,
    username: username,
    gistId: gistId,
    allUserItems: allUserItems,
  );
  if (context.mounted) Navigator.pop(context);

  if (!context.mounted) return remainingCount;
  if (remainingCount != null) {
    showSuccessSnackBar(context, l10n.deletedCount(1));
  } else {
    showErrorSnackBar(context, vm.errorMessage);
  }
  return remainingCount;
}

/// [JA] ユーザー削除の確認ダイアログ〜削除実行〜結果通知までの共通フロー
/// [EN] Shared flow to confirm, delete a user, and display the result SnackBar
Future<bool> confirmAndDeleteUser(BuildContext context, String username) async {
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
  if (confirmed != true || !context.mounted) return false;

  showProgressDialog(context);
  final success = await context.read<GalleryViewModel>().deleteUser(username);
  if (context.mounted) Navigator.pop(context);
  if (!context.mounted) return success;

  if (success) {
    showSuccessSnackBar(context, l10n.deletedUserSuccess(username));
  } else {
    showErrorSnackBar(context, l10n.deleteFailedGeneric);
  }
  return success;
}

/// [JA] 画面下部からスッとせり出すトースト通知を表示する（2〜3秒で自動消去）
/// [EN] Displays a slide-in toast notification from the bottom (auto-dismissed in 2-3s)
void showToastNotification(
  BuildContext context,
  String message, {
  IconData icon = Icons.vertical_align_top,
  Duration duration = const Duration(milliseconds: 2500),
}) {
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: Colors.white, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
      ),
      backgroundColor: const Color(0xE6212121), // 90% 不透明なダークグレー / 90% opaque dark grey
      elevation: 6,
      margin: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
      duration: duration,
    ),
  );
}

/// [JA] アカウントのピン留め状態をトグルし、スライドイントースト通知を表示する共通アクション
/// [EN] Common action to toggle account pin state and show a toast notification
Future<void> togglePinAccount(
  BuildContext context,
  GalleryViewModel vm,
  String username,
) async {
  final l10n = AppLocalizations.of(context);
  final wasPinned = vm.isPinned(username);
  await vm.togglePin(username);
  if (context.mounted) {
    if (wasPinned) {
      showToastNotification(
        context,
        l10n.unpinnedFromTop(username),
        icon: Icons.push_pin_outlined,
      );
    } else {
      showToastNotification(
        context,
        l10n.pinnedToTop(username),
        icon: Icons.push_pin,
      );
    }
  }
}

/// [JA] 後方互換用: アカウントのピン留めアクション
/// [EN] Backward compatibility: Pin account action
Future<void> pinAccountToTop(
  BuildContext context,
  GalleryViewModel vm,
  String username,
) =>
    togglePinAccount(context, vm, username);

/// [JA] お気に入り排他ルールを踏襲しつつピン留め状態をトグルする共通アクション
///      （非お気に入りからピン留めする場合は自動でお気に入りにも追加する）
/// [EN] Toggles pin state while respecting the favorite-exclusive pin rule
///      (auto-adds to favorites when pinning a non-favorite account)
Future<void> togglePinAccountWithFavorite(
  BuildContext context,
  GalleryViewModel vm,
  String username,
) async {
  final isFav = vm.isFavorite(username);
  final effectivePinned = isFav && vm.isPinned(username);
  if (effectivePinned) {
    await togglePinAccount(context, vm, username);
    return;
  }
  if (!isFav) {
    await vm.toggleFavorite(username);
  }
  if (!context.mounted) return;
  if (!vm.isPinned(username)) {
    await togglePinAccount(context, vm, username);
  } else {
    final l10n = AppLocalizations.of(context);
    showToastNotification(
      context,
      l10n.pinnedToTop(username),
      icon: Icons.push_pin,
    );
  }
}

/// [JA] 外部URLをブラウザ/外部アプリで開く共通ヘルパー（http/https のみ許可）
/// [EN] Shared helper to launch an external http/https URL and report errors via SnackBar
Future<void> launchExternalUrl(BuildContext context, String urlStr) async {
  if (urlStr.isEmpty) return;
  final url = Uri.tryParse(urlStr.trim());
  if (!UrlSecurity.isSafeHttpUrl(url)) return;
  try {
    if (await canLaunchUrl(url!)) {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    }
  } catch (e) {
    if (context.mounted) {
      showErrorSnackBar(
        context,
        AppLocalizations.of(context).linkOpenError(e.toString()),
      );
    }
  }
}

/// [JA] 取得設定ダイアログを表示し、認証確認のうえユーザーをフェッチキューへ追加する共通フロー
/// [EN] Shared flow: show append config dialog, check admin auth, and enqueue user fetch
Future<bool> queueUserWithConfigDialog(
  BuildContext context,
  String username, {
  bool registerOnSuccess = false,
}) async {
  if (username.isEmpty) return false;
  final vm = context.read<GalleryViewModel>();
  if (!vm.currentSource.supportsUserFetch) return false;

  final isFullClassified =
      vm.getUserGistEntry(username)?.isFullClassified ?? false;
  final result = await AppendConfigDialog.show(
    context,
    disableFetchAll: isFullClassified,
  );
  if (result == null || !context.mounted) return false;

  final l10n = AppLocalizations.of(context);
  if (!await vm.isAdminAuthenticated()) {
    if (context.mounted) {
      showErrorSnackBar(context, l10n.pleaseLoginWithMasterGist);
    }
    return false;
  }

  final success = await vm.queueUserForFetch(
    username,
    count: result.count,
    stopOnExisting: result.stopOnExisting,
    fromScratch: result.fromScratch,
    fetchAll: result.fetchAll,
  );
  if (success && registerOnSuccess) {
    await vm.registerUser(username);
  }
  if (context.mounted) {
    if (success) {
      showSuccessSnackBar(context, l10n.addedToQueue(username));
    } else {
      showErrorSnackBar(context, l10n.failedToAddToQueue);
    }
  }
  return success;
}

/// [JA] 期限切れメディア URL 更新の確認ダイアログ〜認証確認〜キュー登録までの共通フロー
/// [EN] Shared flow: confirm, check admin auth, and enqueue expired media URL refresh jobs
Future<bool> confirmAndQueueUrlRefresh(
  BuildContext context, {
  required String targetLabel,
  required List<String> usernames,
}) async {
  final l10n = AppLocalizations.of(context);
  final vm = context.read<GalleryViewModel>();
  if (!vm.currentSource.supportsUrlRefresh) return false;

  final uniqueUsers = <String>[];
  final seen = <String>{};
  for (final raw in usernames) {
    final u = raw.trim();
    if (u.isEmpty) continue;
    if (seen.add(u.toLowerCase())) {
      uniqueUsers.add(u);
    }
  }
  if (uniqueUsers.isEmpty) {
    showErrorSnackBar(context, l10n.refreshMediaUrlsNoTargets);
    return false;
  }

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(l10n.refreshMediaUrlsConfirmTitle),
      content: Text(
        l10n.refreshMediaUrlsConfirmMessage(targetLabel, uniqueUsers.length),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: Text(l10n.cancel),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(l10n.execute),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;

  if (!await vm.isAdminAuthenticated()) {
    if (context.mounted) {
      showErrorSnackBar(context, l10n.pleaseLoginWithMasterGist);
    }
    return false;
  }

  final success = await vm.queueUsersForUrlRefresh(uniqueUsers);
  if (context.mounted) {
    if (success) {
      showSuccessSnackBar(
        context,
        l10n.refreshMediaUrlsQueued(uniqueUsers.length),
      );
    } else {
      showErrorSnackBar(context, l10n.failedToAddToQueue);
    }
  }
  return success;
}

/// [JA] ラジオボタン選択ダイアログの共通ヘルパー
/// [EN] Shared radio selection dialog helper
Future<void> _showRadioSelectionDialog<T>(
  BuildContext context, {
  required String title,
  required T currentValue,
  required List<({T value, String label})> options,
  required void Function(T value) onSelected,
}) async {
  final l10n = AppLocalizations.of(context);
  await showDialog<void>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        title: Text(title),
        contentPadding: const EdgeInsets.symmetric(vertical: 16),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: options.map((opt) {
            return RadioListTile<T>(
              title: Text(opt.label),
              value: opt.value,
              groupValue: currentValue,
              onChanged: (val) {
                if (val != null) {
                  onSelected(val);
                  Navigator.pop(dialogContext);
                }
              },
            );
          }).toList(),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(l10n.cancel),
          ),
        ],
      );
    },
  );
}

/// [JA] 列数選択ダイアログ（ラジオボタン）を表示する
/// [EN] Displays a dialog with radio buttons to select the grid column count
Future<void> showGridColumnsDialog(
  BuildContext context, {
  bool isAccountGallery = false,
}) async {
  final l10n = AppLocalizations.of(context);
  final vm = context.read<GalleryViewModel>();
  final current =
      isAccountGallery ? vm.accountGridColumnCount : vm.mainGridColumnCount;

  await _showRadioSelectionDialog<int>(
    context,
    title: l10n.gridColumnsLabel,
    currentValue: current,
    options: [
      for (final count in [1, 2, 3])
        (value: count, label: l10n.columnsCount(count)),
    ],
    onSelected: (val) {
      if (isAccountGallery) {
        vm.setAccountGridColumnCount(val);
      } else {
        vm.setMainGridColumnCount(val);
      }
    },
  );
}

/// [JA] 行の高さ基準選択ダイアログ（ラジオボタン）を表示する
/// [EN] Displays a dialog with radio buttons to select row height basis
Future<void> showRowHeightDialog(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  final vm = context.read<GalleryViewModel>();

  await _showRadioSelectionDialog<String>(
    context,
    title: l10n.rowHeightStandardLabel,
    currentValue: vm.rowHeightMode,
    options: [
      (value: 'shortest', label: l10n.rowHeightShortest),
      (value: 'tallest', label: l10n.rowHeightTallest),
    ],
    onSelected: vm.setRowHeightMode,
  );
}

/// [JA] ランダム表示形式選択ダイアログ（横スワイプ / 縦スクロール）を表示する
/// [EN] Displays a dialog with radio buttons to select random gallery view mode
Future<void> showRandomViewModeDialog(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  final vm = context.read<GalleryViewModel>();

  await _showRadioSelectionDialog<String>(
    context,
    title: l10n.randomViewModeLabel,
    currentValue: vm.randomViewMode,
    options: [
      (
        value: GalleryRepository.randomViewModeHorizontal,
        label: l10n.randomViewModeHorizontal,
      ),
      (
        value: GalleryRepository.randomViewModeVertical,
        label: l10n.randomViewModeVertical,
      ),
    ],
    onSelected: vm.setRandomViewMode,
  );
}

PopupMenuItem<String> _buildIconMenuItem({
  required String value,
  required IconData icon,
  required String label,
}) {
  return PopupMenuItem<String>(
    value: value,
    child: Row(
      children: [
        Icon(icon),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
  );
}

/// [JA] 列数選択用メニュー項目
/// [EN] Menu item to select grid column count
PopupMenuItem<String> buildGridColumnsMenuItem(BuildContext context) {
  final l10n = AppLocalizations.of(context);
  return _buildIconMenuItem(
    value: 'grid_columns',
    icon: Icons.grid_view,
    label: l10n.gridColumnsLabel,
  );
}

/// [JA] 行の高さ基準選択用メニュー項目
/// [EN] Menu item to select row height basis
PopupMenuItem<String> buildRowHeightMenuItem(BuildContext context) {
  final l10n = AppLocalizations.of(context);
  return _buildIconMenuItem(
    value: 'row_height',
    icon: Icons.height,
    label: l10n.rowHeightStandardLabel,
  );
}

/// [JA] ランダム期間フィルタの表示用サマリー文字列を返す
/// [EN] Formats a concise localized summary for a RandomDateFilter
String formatRandomDateFilterSummary(
  RandomDateFilter filter,
  AppLocalizations l10n,
) {
  switch (filter.type) {
    case RandomDateFilterType.all:
      return l10n.randomDateFilterAll;
    case RandomDateFilterType.recentDays:
      return l10n.randomDateFilterRecentDays(filter.recentDays ?? 30);
    case RandomDateFilterType.customRange:
      if (filter.startDate != null && filter.endDate != null) {
        return '${RandomDateFilter.formatYmd(filter.startDate!)} - '
            '${RandomDateFilter.formatYmd(filter.endDate!)}';
      }
      return l10n.randomDateFilterAll;
  }
}

class _CustomRecentDaysDialog extends StatefulWidget {
  final int? initialDays;

  const _CustomRecentDaysDialog({this.initialDays});

  @override
  State<_CustomRecentDaysDialog> createState() =>
      _CustomRecentDaysDialogState();
}

class _CustomRecentDaysDialogState extends State<_CustomRecentDaysDialog> {
  late final TextEditingController _controller;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: widget.initialDays != null ? '${widget.initialDays}' : '',
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final l10n = AppLocalizations.of(context);
    final parsed = int.tryParse(_controller.text.trim());
    if (parsed == null || parsed < 1) {
      setState(() => _errorText = l10n.randomDateFilterCustomDaysError);
      return;
    }
    Navigator.pop(context, parsed);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(l10n.randomDateFilterCustomDaysTitle),
      content: TextField(
        controller: _controller,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: InputDecoration(
          hintText: l10n.randomDateFilterCustomDaysHint,
          errorText: _errorText,
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        ElevatedButton(
          onPressed: _submit,
          child: Text(l10n.ok),
        ),
      ],
    );
  }
}

Future<int?> _showCustomRecentDaysInputDialog(
  BuildContext context, {
  int? initialDays,
}) {
  return showDialog<int>(
    context: context,
    builder: (_) => _CustomRecentDaysDialog(initialDays: initialDays),
  );
}

/// [JA] ランダム期間フィルタ設定ダイアログを表示する（変更時 true を返す）
/// [EN] Displays the random date filter dialog and returns true if the filter changed
Future<bool> showRandomDateFilterDialog(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  final vm = context.read<GalleryViewModel>();
  final current = vm.randomDateFilter;

  String currentKey;
  if (current.type == RandomDateFilterType.all) {
    currentKey = 'all';
  } else if (current.type == RandomDateFilterType.recentDays) {
    final days = current.recentDays ?? 30;
    currentKey = RandomDateFilter.presetRecentDays.contains(days)
        ? 'recent_$days'
        : 'custom_days';
  } else {
    currentKey = 'custom_range';
  }

  final customDaysSubtitle =
      currentKey == 'custom_days' && current.recentDays != null
          ? l10n.randomDateFilterRecentDays(current.recentDays!)
          : null;
  final customRangeSubtitle =
      current.type == RandomDateFilterType.customRange &&
              current.startDate != null &&
              current.endDate != null
          ? '${RandomDateFilter.formatYmd(current.startDate!)} - '
              '${RandomDateFilter.formatYmd(current.endDate!)}'
          : null;

  final selectedKey = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(l10n.randomDateFilterLabel),
      contentPadding: const EdgeInsets.symmetric(vertical: 12),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            RadioListTile<String>(
              title: Text(l10n.randomDateFilterAll),
              value: 'all',
              groupValue: currentKey,
              onChanged: (val) => Navigator.pop(dialogContext, val),
            ),
            for (final days in RandomDateFilter.presetRecentDays)
              RadioListTile<String>(
                title: Text(l10n.randomDateFilterRecentDays(days)),
                value: 'recent_$days',
                groupValue: currentKey,
                onChanged: (val) => Navigator.pop(dialogContext, val),
              ),
            RadioListTile<String>(
              title: Text(l10n.randomDateFilterCustomDays),
              subtitle:
                  customDaysSubtitle != null ? Text(customDaysSubtitle) : null,
              value: 'custom_days',
              groupValue: currentKey,
              toggleable: true,
              onChanged: (_) => Navigator.pop(dialogContext, 'custom_days'),
            ),
            RadioListTile<String>(
              title: Text(l10n.randomDateFilterCustomRange),
              subtitle: customRangeSubtitle != null
                  ? Text(customRangeSubtitle)
                  : null,
              value: 'custom_range',
              groupValue: currentKey,
              toggleable: true,
              onChanged: (_) => Navigator.pop(dialogContext, 'custom_range'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: Text(l10n.cancel),
        ),
      ],
    ),
  );

  if (selectedKey == null || !context.mounted) return false;

  RandomDateFilter? nextFilter;
  if (selectedKey == 'all') {
    nextFilter = const RandomDateFilter.all();
  } else if (selectedKey.startsWith('recent_')) {
    final days = int.tryParse(selectedKey.substring('recent_'.length));
    if (days != null) {
      nextFilter = RandomDateFilter.recentDays(days);
    }
  } else if (selectedKey == 'custom_days') {
    final days = await _showCustomRecentDaysInputDialog(
      context,
      initialDays: current.type == RandomDateFilterType.recentDays
          ? current.recentDays
          : null,
    );
    if (days != null) {
      nextFilter = RandomDateFilter.recentDays(days);
    }
  } else if (selectedKey == 'custom_range') {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final initialRange = current.type == RandomDateFilterType.customRange &&
            current.startDate != null &&
            current.endDate != null
        ? DateTimeRange(
            start: DateTime(
              current.startDate!.year,
              current.startDate!.month,
              current.startDate!.day,
            ),
            end: DateTime(
              current.endDate!.year,
              current.endDate!.month,
              current.endDate!.day,
            ),
          )
        : null;
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2006, 1, 1),
      lastDate: today,
      initialDateRange: initialRange,
    );
    if (picked != null) {
      nextFilter = RandomDateFilter.customRange(picked.start, picked.end);
    }
  }

  if (nextFilter == null || nextFilter == current) return false;
  await vm.setRandomDateFilter(nextFilter);
  return true;
}

/// [JA] ランダム表示形式選択用メニュー項目
/// [EN] Menu item to select random gallery view mode
PopupMenuItem<String> buildRandomViewModeMenuItem(BuildContext context) {
  final l10n = AppLocalizations.of(context);
  return _buildIconMenuItem(
    value: 'random_view_mode',
    icon: Icons.view_day_outlined,
    label: l10n.randomViewModeLabel,
  );
}

/// [JA] ランダム期間選択用メニュー項目（有効時は現在の期間条件を併記）
/// [EN] Menu item to select random gallery date range filter
PopupMenuItem<String> buildRandomDateFilterMenuItem(BuildContext context) {
  final l10n = AppLocalizations.of(context);
  final filter = context.read<GalleryViewModel>().randomDateFilter;
  final label = filter.isActive
      ? '${l10n.randomDateFilterLabel} (${formatRandomDateFilterSummary(filter, l10n)})'
      : l10n.randomDateFilterLabel;
  return _buildIconMenuItem(
    value: 'random_date_filter',
    icon: Icons.date_range,
    label: label,
  );
}

/// [JA] 表示するギャラリータブ選択用メニュー項目
/// [EN] Menu item to open the visible gallery tabs dialog
PopupMenuItem<String> buildVisibleGalleriesMenuItem(BuildContext context) {
  final l10n = AppLocalizations.of(context);
  return _buildIconMenuItem(
    value: 'visible_galleries',
    icon: Icons.tab,
    label: l10n.visibleGalleriesLabel,
  );
}

/// [JA] モバイル通信時の確認スキップ設定トグル用メニュー項目
/// [EN] Menu item to toggle connecting on mobile data without prompt
PopupMenuItem<String> buildAllowMobileWithoutPromptMenuItem(
  BuildContext context,
) {
  final l10n = AppLocalizations.of(context);
  final enabled = context.read<GalleryViewModel>().allowMobileWithoutPrompt;
  return PopupMenuItem<String>(
    value: 'allow_mobile_without_prompt',
    child: Row(
      children: [
        const Icon(Icons.signal_cellular_alt),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            l10n.allowMobileWithoutPromptLabel,
            overflow: TextOverflow.ellipsis,
            maxLines: 2,
          ),
        ),
        const SizedBox(width: 8),
        Icon(
          enabled ? Icons.check_box : Icons.check_box_outline_blank,
          color: enabled ? Theme.of(context).colorScheme.primary : null,
        ),
      ],
    ),
  );
}

/// [JA] 表示するギャラリータブをチェックボックスで選択するダイアログを表示する
///      Favorites のみ選択不可（常に表示）とする
/// [EN] Shows a checkbox dialog to toggle visible gallery tabs
///      (Favorites is disabled and always visible)
Future<void> showVisibleGalleriesDialog(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  await showDialog<void>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        title: Text(l10n.visibleGalleriesLabel),
        contentPadding: const EdgeInsets.only(top: 12, bottom: 4),
        content: Consumer<GalleryViewModel>(
          builder: (_, vm, _) => SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: GalleryTab.values.map((tab) {
                final isFixed = tab.isAlwaysVisible;
                return CheckboxListTile(
                  key: ValueKey('visible_tab_checkbox_${tab.key}'),
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(tab.localizedTitle(l10n)),
                  subtitle: isFixed ? Text(l10n.alwaysVisibleLabel) : null,
                  value: isFixed ? true : vm.isGalleryTabVisible(tab),
                  onChanged: isFixed
                      ? null
                      : (checked) {
                          if (checked != null) {
                            vm.setGalleryTabVisible(tab, checked);
                          }
                        },
                );
              }).toList(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(l10n.close),
          ),
        ],
      );
    },
  );
}

