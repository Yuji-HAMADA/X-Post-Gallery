import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import '../../l10n/app_localizations.dart';
import '../../utils/video_http_headers.dart';
import '../../utils/video_wakelock_manager.dart';

/// 動画再生ウィジェット（再生/一時停止、シークバー、消音切り替え対応）
class VideoPlayerItem extends StatefulWidget {
  final String videoUrl;
  final String? thumbnailUrl;
  final bool autoPlay;
  final bool isFirst;
  final ValueNotifier<bool>? muteNotifier;
  final void Function(String failedUrl)? onMediaLoadError;
  final bool hideBrokenImages;

  const VideoPlayerItem({
    super.key,
    required this.videoUrl,
    this.thumbnailUrl,
    this.autoPlay = true,
    this.isFirst = true,
    this.muteNotifier,
    this.onMediaLoadError,
    this.hideBrokenImages = false,
  });

  @override
  State<VideoPlayerItem> createState() => _VideoPlayerItemState();
}

class _VideoPlayerItemState extends State<VideoPlayerItem> {
  VideoPlayerController? _controller;
  bool _isInitialized = false;
  bool _hasError = false;
  late bool _isMuted;
  bool _isDisposed = false;
  bool _wasPlaying = false;
  final Set<String> _reportedErrorUrls = {};

  void _notifyMediaLoadError(String url) {
    final callback = widget.onMediaLoadError;
    if (callback == null || url.isEmpty || !_reportedErrorUrls.add(url)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_isDisposed) {
        callback(url);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _isMuted = widget.muteNotifier?.value ?? true;
    widget.muteNotifier?.addListener(_handleMuteNotifierChanged);
    _initializePlayer();
  }

  @override
  void didUpdateWidget(VideoPlayerItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.muteNotifier != widget.muteNotifier) {
      oldWidget.muteNotifier?.removeListener(_handleMuteNotifierChanged);
      widget.muteNotifier?.addListener(_handleMuteNotifierChanged);
      if (widget.muteNotifier != null) {
        _handleMuteNotifierChanged();
      }
    }
  }

  void _handleMuteNotifierChanged() {
    if (widget.muteNotifier == null) return;
    final muted = widget.muteNotifier!.value;
    if (_isMuted != muted) {
      setState(() {
        _isMuted = muted;
        if (_isInitialized && _controller != null) {
          _controller!.setVolume(_isMuted ? 0.0 : 1.0);
        }
      });
    }
  }

  Future<void> _initializePlayer() async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(widget.videoUrl),
      httpHeaders: buildVideoHttpHeaders(widget.videoUrl),
    );
    _controller = controller;
    try {
      await controller.initialize();
      if (_isDisposed) {
        await controller.dispose();
        return;
      }
      await controller.setVolume(_isMuted ? 0.0 : 1.0);
      await controller.setLooping(true);
      controller.addListener(_onControllerUpdate);
      if (widget.autoPlay) {
        await controller.play();
      }
      if (mounted && !_isDisposed) {
        setState(() {
          _isInitialized = true;
        });
      }
    } catch (e) {
      debugPrint('VideoPlayer initialization error: $e');
      if (e is! UnimplementedError && e is! MissingPluginException) {
        _notifyMediaLoadError(widget.videoUrl);
      }
      if (_isDisposed) {
        await controller.dispose();
        return;
      }
      if (mounted) {
        setState(() {
          _hasError = true;
        });
      }
    }
  }

  void _onControllerUpdate() {
    if (_isDisposed || _controller == null) return;
    final isPlaying = _controller!.value.isPlaying;
    if (_wasPlaying != isPlaying) {
      _wasPlaying = isPlaying;
      VideoWakelockManager.onPlaybackStateChanged(this, isPlaying);
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _controller?.removeListener(_onControllerUpdate);
    VideoWakelockManager.onDisposed(this);
    widget.muteNotifier?.removeListener(_handleMuteNotifierChanged);
    _controller?.dispose();
    _controller = null;
    super.dispose();
  }

  void _togglePlayPause() {
    if (!_isInitialized || _controller == null) return;
    setState(() {
      if (_controller!.value.isPlaying) {
        _controller!.pause();
      } else {
        _controller!.play();
      }
    });
  }

  void _toggleMute() {
    if (!_isInitialized || _controller == null) return;
    final newMuted = !_isMuted;
    if (widget.muteNotifier != null) {
      widget.muteNotifier!.value = newMuted;
    } else {
      setState(() {
        _isMuted = newMuted;
        _controller!.setVolume(_isMuted ? 0.0 : 1.0);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.of(context).size.width;
    final screenHeight = MediaQuery.of(context).size.height;

    if (_hasError) {
      if (widget.hideBrokenImages) {
        return const SizedBox.shrink();
      }
      final l10n = AppLocalizations.of(context);
      final thumb = widget.thumbnailUrl;
      return Container(
        width: screenWidth,
        height: 240,
        color: Colors.black,
        alignment: Alignment.center,
        child: Stack(
          alignment: Alignment.center,
          children: [
            // 動画URL期限切れ・再生不可時のフォールバック用サムネイル表示
            if (thumb != null && thumb.isNotEmpty)
              Positioned.fill(
                child: Image.network(
                  thumb,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) {
                    _notifyMediaLoadError(thumb);
                    return const SizedBox.shrink();
                  },
                ),
              ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.error_outline,
                    color: Colors.redAccent,
                    size: 36,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    l10n.videoLoadFailed,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    if (!_isInitialized || _controller == null) {
      return Container(
        width: screenWidth,
        height: 240,
        color: Colors.black,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (widget.thumbnailUrl != null && widget.thumbnailUrl!.isNotEmpty)
              Image.network(
                widget.thumbnailUrl!,
                fit: BoxFit.contain,
                errorBuilder: (c, e, s) {
                  _notifyMediaLoadError(widget.thumbnailUrl!);
                  return const SizedBox();
                },
              ),
            const Center(
              child: CircularProgressIndicator(
                color: Colors.white70,
                strokeWidth: 2,
              ),
            ),
          ],
        ),
      );
    }

    final controller = _controller!;
    final double videoAspect = controller.value.aspectRatio > 0
        ? controller.value.aspectRatio
        : (16 / 9);

    // 縦長動画の場合に画面高さを超えないように制約
    final double maxVideoHeight = screenHeight * 0.75;
    final double calculatedHeight = screenWidth / videoAspect;
    final double finalHeight = calculatedHeight > maxVideoHeight
        ? maxVideoHeight
        : calculatedHeight;

    return Container(
      width: screenWidth,
      height: finalHeight,
      color: Colors.black,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _togglePlayPause,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Center(
              child: AspectRatio(
                aspectRatio: videoAspect,
                child: VideoPlayer(controller),
              ),
            ),
            // 一時停止時の再生ボタン表示
            if (!controller.value.isPlaying)
              Container(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                padding: const EdgeInsets.all(14),
                child: const Icon(
                  Icons.play_arrow,
                  size: 44,
                  color: Colors.white,
                ),
              ),
            // 右上: 音声ミュートトグル（1枚目の動画はAppBar actionsに配置するため、2枚目以降のみプレイヤー内に表示）
            if (!widget.isFirst)
              Positioned(
                top: 10.0,
                right: 12,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleMute,
                  child: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      _isMuted ? Icons.volume_off : Icons.volume_up,
                      color: Colors.white,
                      size: 20,
                    ),
                  ),
                ),
              ),
            // 下部: シークバー
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: VideoProgressIndicator(
                controller,
                allowScrubbing: true,
                padding: const EdgeInsets.symmetric(vertical: 6),
                colors: const VideoProgressColors(
                  playedColor: Colors.blueAccent,
                  bufferedColor: Colors.white30,
                  backgroundColor: Colors.white10,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
