import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'package:x_post_gallery/l10n/app_localizations.dart';
import 'package:x_post_gallery/screens/gallery/gallery_page.dart';
import 'package:x_post_gallery/services/network_monitor_service.dart';
import 'package:x_post_gallery/viewmodels/gallery_viewmodel.dart';
import 'package:x_post_gallery/widgets/cellular_network_guard.dart';

/// [JA] アプリケーションのエントリポイント
/// [EN] Application entry point
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await dotenv.load(fileName: ".env");
  } catch (e) {
    debugPrint("dotenv load warning: $e");
  }

  runApp(const ReViewGallery());
}

/// [JA] メインアプリケーションウィジェット（ダークテーマ・多言語化設定・LMK対策ライフサイクル監視）
/// [EN] Main application widget (dark theme, localization & LMK defense lifecycle observer)
class ReViewGallery extends StatefulWidget {
  final NetworkMonitorService? networkMonitor;
  final VoidCallback? onExitApp;

  const ReViewGallery({
    super.key,
    this.networkMonitor,
    this.onExitApp,
  });

  @override
  State<ReViewGallery> createState() => _ReViewGalleryState();
}

class _ReViewGalleryState extends State<ReViewGallery>
    with WidgetsBindingObserver {
  bool _isInBackground = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // [JA] バックグラウンド移行時に画像キャッシュを1回だけ解放し、Android OSのLMKによるKillと重複実行を防ぐ
    // [EN] Flush image cache once when moving to background to prevent OS LMK kill without duplicate clears
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (!_isInBackground) {
        _isInBackground = true;
        debugPrint(
          '[Lifecycle] App moved to background: clearing image cache to avoid LMK kill',
        );
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
      }
    } else if (state == AppLifecycleState.resumed) {
      _isInBackground = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (_) => GalleryViewModel(),
      child: MaterialApp(
        title: 'ReViewGallery',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: Colors.indigo,
            brightness: Brightness.dark,
          ),
        ),
        // [JA] システム言語追従のためのローカライゼーション設定
        // [EN] Localization setup for automatic system language following
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => CellularNetworkGuard(
          networkMonitor: widget.networkMonitor,
          onExitApp: widget.onExitApp,
          child: child ?? const SizedBox.shrink(),
        ),
        home: const GalleryPage(),
      ),
    );
  }
}
