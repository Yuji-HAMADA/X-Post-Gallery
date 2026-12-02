import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../l10n/app_localizations.dart';
import '../services/network_monitor_service.dart';
import '../viewmodels/gallery_viewmodel.dart';

/// [JA] 起動時・resume時・利用中の Wi-Fi 切断時にモバイル通信（4G/5G等）を検知し、
///      接続確認ポップアップおよび Wi-Fi 接続待ちガードを表示するルートウィジェット
/// [EN] Root guard that prompts on metered cellular connections at startup,
///      on app resume, and when Wi-Fi drops mid-session
class CellularNetworkGuard extends StatefulWidget {
  final Widget child;
  final NetworkMonitorService? networkMonitor;
  final VoidCallback? onExitApp;

  const CellularNetworkGuard({
    super.key,
    required this.child,
    this.networkMonitor,
    this.onExitApp,
  });

  @override
  State<CellularNetworkGuard> createState() => _CellularNetworkGuardState();
}

class _CellularNetworkGuardState extends State<CellularNetworkGuard>
    with WidgetsBindingObserver {
  late final NetworkMonitorService _monitor;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;

  bool _initialCheckDone = false;
  bool _isChecking = true;
  bool _hasMountedChild = false;
  bool _isCellular = false;
  bool _cellularAllowed = false;
  bool _waitingForWifi = false;
  bool _wasBackgrounded = false;

  @override
  void initState() {
    super.initState();
    _monitor = widget.networkMonitor ?? NetworkMonitorService();
    WidgetsBinding.instance.addObserver(this);
    _connectivitySub = _monitor.onConnectivityChanged.listen(
      _handleConnectivityEvent,
    );
    _checkCurrentConnectivity(isStartup: true);
  }

  @override
  void dispose() {
    _connectivitySub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // 他アプリ移行後はフォアグラウンド復帰時に必ず再確認する
      _wasBackgrounded = true;
      if (_cellularAllowed) {
        setState(() => _cellularAllowed = false);
      }
    } else if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      setState(() {
        _isChecking = true;
        _cellularAllowed = false;
        _waitingForWifi = false;
      });
      _checkCurrentConnectivity(isStartup: false);
    }
  }

  GalleryViewModel? _tryReadViewModel({required bool listen}) {
    try {
      return Provider.of<GalleryViewModel>(context, listen: listen);
    } on ProviderNotFoundException {
      return null;
    }
  }

  Future<void> _checkCurrentConnectivity({required bool isStartup}) async {
    final vm = _tryReadViewModel(listen: false);
    if (isStartup && vm != null) {
      await vm.loadAllowMobileWithoutPrompt();
    }
    final results = await _monitor.checkConnectivity();
    if (!mounted) return;
    _applyConnectivity(
      results,
      isStartup: isStartup,
      allowWithoutPrompt: vm?.allowMobileWithoutPrompt ?? false,
    );
  }

  void _handleConnectivityEvent(List<ConnectivityResult> results) {
    if (!mounted) return;
    final allowWithoutPrompt =
        _tryReadViewModel(listen: false)?.allowMobileWithoutPrompt ?? false;
    _applyConnectivity(
      results,
      isStartup: !_initialCheckDone,
      allowWithoutPrompt: allowWithoutPrompt,
    );
  }

  void _applyConnectivity(
    List<ConnectivityResult> results, {
    required bool isStartup,
    required bool allowWithoutPrompt,
  }) {
    final nowCellular = isMeteredCellular(results);
    setState(() {
      _initialCheckDone = true;
      _isChecking = false;
      _isCellular = nowCellular;
      if (!nowCellular || allowWithoutPrompt) {
        // Wi-Fi 復帰時（または確認スキップ設定 ON 時）は自動解除する
        if (!nowCellular) {
          _cellularAllowed = false;
        }
        _waitingForWifi = false;
        _hasMountedChild = true;
      } else if (isStartup) {
        _cellularAllowed = false;
      }
    });
  }

  void _allowCellular() {
    setState(() {
      _cellularAllowed = true;
      _waitingForWifi = false;
      _hasMountedChild = true;
    });
  }

  void _waitForWifi() {
    setState(() {
      _cellularAllowed = false;
      _waitingForWifi = true;
    });
  }

  void _exitApp() {
    final exitCallback = widget.onExitApp;
    if (exitCallback != null) {
      exitCallback();
    } else {
      SystemNavigator.pop();
    }
  }

  Widget _buildConfirmOverlay(AppLocalizations l10n) {
    return Positioned.fill(
      child: PopScope(
        canPop: false,
        child: ColoredBox(
          color: Colors.black87,
          child: Center(
            child: AlertDialog(
              icon: const Icon(
                Icons.signal_cellular_alt,
                color: Colors.amber,
                size: 32,
              ),
              title: Text(l10n.cellularConfirmTitle),
              content: Text(l10n.cellularConfirmMessage),
              actions: [
                TextButton(
                  key: const ValueKey('cellular_close_app_button'),
                  onPressed: _exitApp,
                  child: Text(l10n.cellularCloseApp),
                ),
                TextButton(
                  key: const ValueKey('cellular_wait_wifi_button'),
                  onPressed: _waitForWifi,
                  child: Text(l10n.cellularWaitForWifi),
                ),
                FilledButton(
                  key: const ValueKey('cellular_continue_button'),
                  onPressed: _allowCellular,
                  child: Text(l10n.cellularContinue),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWaitingForWifiOverlay(AppLocalizations l10n) {
    return Positioned.fill(
      child: PopScope(
        canPop: false,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.wifi_off,
                      color: Colors.amber,
                      size: 56,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      l10n.cellularWaitingTitle,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      l10n.cellularWaitingMessage,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 14,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 24),
                    Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      alignment: WrapAlignment.center,
                      children: [
                        FilledButton(
                          key: const ValueKey('waiting_continue_button'),
                          onPressed: _allowCellular,
                          child: Text(l10n.cellularContinue),
                        ),
                        OutlinedButton(
                          key: const ValueKey('waiting_close_app_button'),
                          onPressed: _exitApp,
                          child: Text(l10n.cellularCloseApp),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final allowWithoutPrompt =
        _tryReadViewModel(listen: true)?.allowMobileWithoutPrompt ?? false;
    final shouldMountChild =
        _hasMountedChild || (_initialCheckDone && allowWithoutPrompt);
    final showPrompt = !allowWithoutPrompt &&
        _initialCheckDone &&
        !_isChecking &&
        _isCellular &&
        !_cellularAllowed &&
        !_waitingForWifi;
    final showWaiting = !allowWithoutPrompt &&
        _initialCheckDone &&
        !_isChecking &&
        _isCellular &&
        !_cellularAllowed &&
        _waitingForWifi;

    return Stack(
      children: [
        if (shouldMountChild)
          widget.child
        else
          const Scaffold(backgroundColor: Colors.black),
        if (!_initialCheckDone)
          const Positioned.fill(
            child: Scaffold(backgroundColor: Colors.black),
          ),
        if (showPrompt) _buildConfirmOverlay(l10n),
        if (showWaiting) _buildWaitingForWifiOverlay(l10n),
      ],
    );
  }
}
