import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// [JA] 接続種別一覧から、Wi-Fi/有線なしのモバイル通信（4G/5G等）かどうかを判定する
/// [EN] Returns true when on cellular mobile data without Wi-Fi or Ethernet
bool isMeteredCellular(List<ConnectivityResult> results) {
  return results.contains(ConnectivityResult.mobile) &&
      !results.contains(ConnectivityResult.wifi) &&
      !results.contains(ConnectivityResult.ethernet);
}

/// [JA] ネットワーク接続種別（Wi-Fi / モバイル通信）を監視するサービス
/// [EN] Service wrapping connectivity_plus for checking and observing network changes
class NetworkMonitorService {
  final Connectivity _connectivity;

  NetworkMonitorService({Connectivity? connectivity})
      : _connectivity = connectivity ?? Connectivity();

  /// [JA] 現在のネットワーク接続種別を取得する（プラグイン未対応環境では Wi-Fi 扱いで安全にフォールバック）
  /// [EN] Checks current connectivity results with safe fallback on unsupported platforms/tests
  Future<List<ConnectivityResult>> checkConnectivity() async {
    try {
      return await _connectivity.checkConnectivity();
    } on MissingPluginException {
      return const [ConnectivityResult.wifi];
    } on PlatformException catch (e) {
      if (kDebugMode) {
        debugPrint('NetworkMonitorService.checkConnectivity error: $e');
      }
      return const [ConnectivityResult.wifi];
    }
  }

  /// [JA] ネットワーク接続種別の変化ストリーム
  /// [EN] Broadcast stream of connectivity changes
  Stream<List<ConnectivityResult>> get onConnectivityChanged {
    try {
      return _connectivity.onConnectivityChanged.handleError((Object e) {
        if (kDebugMode) {
          debugPrint('NetworkMonitorService.onConnectivityChanged error: $e');
        }
      });
    } on MissingPluginException {
      return const Stream.empty();
    } on PlatformException {
      return const Stream.empty();
    }
  }
}
