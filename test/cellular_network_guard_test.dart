import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
import 'package:x_post_gallery/services/gallery_repository.dart';
import 'package:x_post_gallery/services/github_service.dart';
import 'package:x_post_gallery/services/network_monitor_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';
import 'package:x_post_gallery/widgets/cellular_network_guard.dart';

class _FakeNetworkMonitorService extends NetworkMonitorService {
  List<ConnectivityResult> currentResults;
  final StreamController<List<ConnectivityResult>> _controller =
      StreamController<List<ConnectivityResult>>.broadcast();

  _FakeNetworkMonitorService(this.currentResults);

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => currentResults;

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      _controller.stream;

  void emit(List<ConnectivityResult> next) {
    currentResults = next;
    _controller.add(next);
  }

  Future<void> dispose() => _controller.close();
}

Widget _wrapGuard({
  required NetworkMonitorService monitor,
  required Widget child,
  VoidCallback? onExitApp,
  Locale locale = const Locale('ja'),
}) {
  return MaterialApp(
    locale: locale,
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    builder: (context, navChild) => CellularNetworkGuard(
      networkMonitor: monitor,
      onExitApp: onExitApp,
      child: navChild ?? const SizedBox.shrink(),
    ),
    home: child,
  );
}

class _BuildCounterPage extends StatelessWidget {
  final VoidCallback onBuild;

  const _BuildCounterPage({required this.onBuild});

  @override
  Widget build(BuildContext context) {
    onBuild();
    return const Scaffold(body: Center(child: Text('MAIN_CONTENT')));
  }
}

void main() {
  group('isMeteredCellular', () {
    test('detects cellular without Wi-Fi or Ethernet, handles VPN safely', () {
      expect(isMeteredCellular(const [ConnectivityResult.mobile]), isTrue);
      expect(
        isMeteredCellular(
          const [ConnectivityResult.mobile, ConnectivityResult.vpn],
        ),
        isTrue,
      );
      expect(isMeteredCellular(const [ConnectivityResult.wifi]), isFalse);
      expect(
        isMeteredCellular(
          const [ConnectivityResult.wifi, ConnectivityResult.vpn],
        ),
        isFalse,
      );
      expect(
        isMeteredCellular(
          const [ConnectivityResult.wifi, ConnectivityResult.mobile],
        ),
        isFalse,
      );
      expect(isMeteredCellular(const [ConnectivityResult.ethernet]), isFalse);
      expect(isMeteredCellular(const [ConnectivityResult.none]), isFalse);
    });
  });

  group('CellularNetworkGuard widget', () {
    testWidgets('Wi-Fi 起動時は確認なしでメイン画面を表示する', (tester) async {
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.wifi],
      );
      addTearDown(monitor.dispose);
      var buildCount = 0;

      await tester.pumpWidget(
        _wrapGuard(
          monitor: monitor,
          child: _BuildCounterPage(onBuild: () => buildCount++),
        ),
      );
      await tester.pumpAndSettle();

      expect(buildCount, greaterThan(0));
      expect(find.text('MAIN_CONTENT'), findsOneWidget);
      expect(find.text('モバイル通信の確認'), findsNothing);
    });

    testWidgets('4G 起動時は許可するまで子画面をマウントせず、接続するで表示する', (tester) async {
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.mobile],
      );
      addTearDown(monitor.dispose);
      var buildCount = 0;

      await tester.pumpWidget(
        _wrapGuard(
          monitor: monitor,
          child: _BuildCounterPage(onBuild: () => buildCount++),
        ),
      );
      await tester.pumpAndSettle();

      // 許可前は子画面が一度もビルドされない（通信発生防止）
      expect(buildCount, 0);
      expect(find.text('MAIN_CONTENT'), findsNothing);
      expect(find.text('モバイル通信の確認'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('cellular_continue_button')));
      await tester.pumpAndSettle();

      expect(buildCount, greaterThan(0));
      expect(find.text('MAIN_CONTENT'), findsOneWidget);
      expect(find.text('モバイル通信の確認'), findsNothing);
    });

    testWidgets('Wi-Fi 待ち選択後はブロックされ、Wi-Fi 復帰で自動解除される', (tester) async {
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.mobile],
      );
      addTearDown(monitor.dispose);
      var buildCount = 0;
      var exited = false;

      await tester.pumpWidget(
        _wrapGuard(
          monitor: monitor,
          onExitApp: () => exited = true,
          child: _BuildCounterPage(onBuild: () => buildCount++),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('cellular_wait_wifi_button')));
      await tester.pumpAndSettle();

      expect(buildCount, 0);
      expect(find.text('Wi-Fi 接続待ち'), findsOneWidget);
      expect(find.byKey(const ValueKey('waiting_close_app_button')), findsOneWidget);

      // Wi-Fi 復帰イベントで自動解除され子画面がマウントされる
      monitor.emit(const [ConnectivityResult.wifi]);
      await tester.pumpAndSettle();

      expect(buildCount, greaterThan(0));
      expect(find.text('MAIN_CONTENT'), findsOneWidget);
      expect(find.text('Wi-Fi 接続待ち'), findsNothing);
      expect(exited, isFalse);
    });

    testWidgets('アプリ終了ボタンで onExitApp コールバックが呼ばれる', (tester) async {
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.mobile],
      );
      addTearDown(monitor.dispose);
      var exited = false;

      await tester.pumpWidget(
        _wrapGuard(
          monitor: monitor,
          onExitApp: () => exited = true,
          child: _BuildCounterPage(onBuild: () {}),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('cellular_close_app_button')));
      await tester.pumpAndSettle();

      expect(exited, isTrue);
    });

    testWidgets('4G 許可後でも他アプリから resume すると再度確認ポップアップが表示される', (tester) async {
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.mobile],
      );
      addTearDown(monitor.dispose);

      await tester.pumpWidget(
        _wrapGuard(
          monitor: monitor,
          child: _BuildCounterPage(onBuild: () {}),
        ),
      );
      await tester.pumpAndSettle();

      // 1回目は許可
      await tester.tap(find.byKey(const ValueKey('cellular_continue_button')));
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsNothing);

      // 他アプリへ移動 -> 4G のまま復帰 -> 再度ポップアップ表示
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsOneWidget);

      // バックグラウンド中に Wi-Fi へ切り替わってから復帰 -> ポップアップなし
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      monitor.currentResults = const [ConnectivityResult.wifi];
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsNothing);
      expect(find.text('MAIN_CONTENT'), findsOneWidget);
    });

    testWidgets('利用中に Wi-Fi が切れて 4G になるとポップアップが表示され、Wi-Fi 復帰で自動で閉じる', (tester) async {
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.wifi],
      );
      addTearDown(monitor.dispose);

      await tester.pumpWidget(
        _wrapGuard(
          monitor: monitor,
          child: _BuildCounterPage(onBuild: () {}),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('MAIN_CONTENT'), findsOneWidget);
      expect(find.text('モバイル通信の確認'), findsNothing);

      // 利用中に Wi-Fi 切断 → 4G へ切り替わり
      monitor.emit(const [ConnectivityResult.mobile]);
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsOneWidget);

      // Wi-Fi 復帰で自動的にポップアップが閉じる
      monitor.emit(const [ConnectivityResult.wifi]);
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsNothing);
      expect(find.text('MAIN_CONTENT'), findsOneWidget);
    });

    testWidgets('確認なし設定が ON のときは 4G 起動・resume・Wi-Fi 切断でもポップアップを出さない', (tester) async {
      dotenv.loadFromString(envString: 'MASTER_GIST_ID=dummy_master');
      SharedPreferences.setMockInitialValues({
        'gallery_allow_mobile_without_prompt': true,
      });

      final vm = GalleryViewModel(
        repository: GalleryRepository(),
        githubService: GitHubService(token: 'tok'),
      );
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.mobile],
      );
      addTearDown(monitor.dispose);
      var buildCount = 0;

      await tester.pumpWidget(
        ChangeNotifierProvider<GalleryViewModel>.value(
          value: vm,
          child: _wrapGuard(
            monitor: monitor,
            child: _BuildCounterPage(onBuild: () => buildCount++),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 起動時から即座にメイン画面が表示される
      expect(vm.allowMobileWithoutPrompt, isTrue);
      expect(buildCount, greaterThan(0));
      expect(find.text('MAIN_CONTENT'), findsOneWidget);
      expect(find.text('モバイル通信の確認'), findsNothing);

      // resume してもポップアップなし
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsNothing);

      // Wi-Fi -> 4G に切り替わってもポップアップなし
      monitor.emit(const [ConnectivityResult.wifi]);
      await tester.pumpAndSettle();
      monitor.emit(const [ConnectivityResult.mobile]);
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsNothing);
    });

    testWidgets('ハンバーガーメニューから確認なし接続設定をトグルでき、永続化される', (tester) async {
      dotenv.loadFromString(envString: 'MASTER_GIST_ID=dummy_master');
      SharedPreferences.setMockInitialValues({});

      final vm = GalleryViewModel(
        repository: GalleryRepository(),
        githubService: GitHubService(token: 'tok'),
      );
      final monitor = _FakeNetworkMonitorService(
        const [ConnectivityResult.wifi],
      );
      addTearDown(monitor.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<GalleryViewModel>.value(
          value: vm,
          child: _wrapGuard(
            monitor: monitor,
            child: const GalleryPage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 初回 Gist ID ダイアログが表示された場合は閉じる
      if (find.text('キャンセル').evaluate().isNotEmpty) {
        await tester.tap(find.text('キャンセル'));
        await tester.pumpAndSettle();
      } else if (find.byType(AlertDialog).evaluate().isNotEmpty) {
        Navigator.of(tester.element(find.byType(AlertDialog))).pop();
        await tester.pumpAndSettle();
      }

      // デフォルトは false（確認ポップアップあり）
      expect(vm.allowMobileWithoutPrompt, isFalse);

      // ハンバーガーメニューを開いてトグル
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pumpAndSettle();
      final mobileSettingFinder = find.text('モバイル通信時に確認なしで接続');
      expect(mobileSettingFinder, findsOneWidget);
      expect(find.byIcon(Icons.check_box_outline_blank), findsOneWidget);

      await tester.ensureVisible(mobileSettingFinder);
      await tester.pumpAndSettle();
      await tester.tap(mobileSettingFinder);
      await tester.pumpAndSettle();
      expect(vm.allowMobileWithoutPrompt, isTrue);

      // 永続化の確認
      final vm2 = GalleryViewModel(
        repository: GalleryRepository(),
        githubService: GitHubService(token: 'tok'),
      );
      await vm2.loadAllowMobileWithoutPrompt();
      expect(vm2.allowMobileWithoutPrompt, isTrue);

      // ON にしたので Wi-Fi が切れて 4G になってもポップアップが出ない
      monitor.emit(const [ConnectivityResult.mobile]);
      await tester.pumpAndSettle();
      expect(find.text('モバイル通信の確認'), findsNothing);
    });
  });
}
