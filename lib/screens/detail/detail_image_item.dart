import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:http/http.dart' as http;
import 'package:linkify/linkify.dart' as linkify_pkg;
import 'package:url_launcher/url_launcher.dart';
import '../../l10n/app_localizations.dart';
import '../../models/tweet_item.dart';
import '../../utils/url_security.dart';
import 'video_player_item.dart';

class DetailImageItem extends StatefulWidget {
  final TweetItem item;
  final Function(bool) onZoomChanged;
  final ValueNotifier<bool>? muteNotifier;
  final void Function(String failedUrl)? onImageLoadError;
  final bool hideBrokenImages;

  const DetailImageItem({
    super.key,
    required this.item,
    required this.onZoomChanged,
    this.muteNotifier,
    this.onImageLoadError,
    this.hideBrokenImages = false,
  });

  @override
  State<DetailImageItem> createState() => _DetailImageItemState();
}

class _DetailImageItemState extends State<DetailImageItem>
    with SingleTickerProviderStateMixin {
  late AnimationController _animationController;
  Animation<Matrix4>? _animation;
  VoidCallback? _activeAnimationListener;
  TapDownDetails? _doubleTapDetails;
  bool _isZoomed = false;

  late List<String> _effectiveVideoUrls;
  final Map<int, double> _resolvedRatios = {};
  final List<GestureRecognizer> _urlRecognizers = [];
  final List<ImageStreamListener> _streamListeners = [];
  final List<ImageStream> _imageStreams = [];
  final Set<String> _reportedErrorUrls = {};

  void _notifyImageLoadError(String url) {
    final callback = widget.onImageLoadError;
    if (callback == null || url.isEmpty || !_reportedErrorUrls.add(url)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        callback(url);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _effectiveVideoUrls = List<String>.from(widget.item.videoUrls);
    _animationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
    );

    _checkAndFetchMissingVideos();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final urls = widget.item.origUrls;
      for (int i = 0; i < urls.length; i++) {
        _resolveImageSize(i, urls[i]);
      }
    });
  }

  /// [JA] 既存Gistで video_urls が欠落している複数動画ポストに対し、Syndication API から欠落動画を補完取得
  /// [EN] Fallback to Syndication API to fetch missing video URLs for posts with multiple videos
  Future<void> _checkAndFetchMissingVideos() async {
    final hasMultipleVideoThumbs = widget.item.mediaUrls
            .where((u) => u.contains('video_thumb'))
            .length >
        1;
    if (_effectiveVideoUrls.length < 2 &&
        hasMultipleVideoThumbs &&
        widget.item.id.isNotEmpty) {
      try {
        final uri = Uri.parse(
            'https://cdn.syndication.twimg.com/tweet-result?id=${widget.item.id}&token=anon');
        final resp = await http.get(uri);
        if (resp.statusCode == 200) {
          final data = json.decode(resp.body);
          final mediaDetails = (data['mediaDetails'] as List?) ?? [];
          final List<String> fetchedUrls = [];
          for (final md in mediaDetails) {
            if (md is Map && md['type'] == 'video') {
              final variants = (md['video_info']?['variants'] as List?) ?? [];
              final mp4Variants = variants
                  .where((v) =>
                      v is Map &&
                      (v['content_type'] == 'video/mp4' ||
                          v['type'] == 'video/mp4'))
                  .toList();
              if (mp4Variants.isNotEmpty) {
                mp4Variants.sort((a, b) {
                  final bitA = (a['bitrate'] as num?)?.toInt() ?? 0;
                  final bitB = (b['bitrate'] as num?)?.toInt() ?? 0;
                  return bitB.compareTo(bitA);
                });
                final url = mp4Variants.first['url']?.toString() ??
                    mp4Variants.first['src']?.toString();
                if (url != null &&
                    url.isNotEmpty &&
                    !fetchedUrls.contains(url)) {
                  fetchedUrls.add(url);
                }
              }
            }
          }
          if (fetchedUrls.length > _effectiveVideoUrls.length && mounted) {
            setState(() {
              _effectiveVideoUrls = fetchedUrls;
            });
          }
        }
      } catch (e) {
        debugPrint('Failed to fallback fetch missing videos: $e');
      }
    }
  }

  @override
  void dispose() {
    for (int i = 0; i < _imageStreams.length; i++) {
      _imageStreams[i].removeListener(_streamListeners[i]);
    }
    _imageStreams.clear();
    _streamListeners.clear();

    for (var controller in _controllers.values) {
      controller.dispose();
    }
    _controllers.clear();

    for (var r in _urlRecognizers) {
      r.dispose();
    }
    _urlRecognizers.clear();

    _animationController.dispose();

    super.dispose();
  }

  void _resolveImageSize(int index, String url) {
    if (_resolvedRatios.containsKey(index)) return;
    final ImageProvider provider = NetworkImage(url);
    final stream = provider.resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        if (mounted) {
          setState(() {
            _resolvedRatios[index] = info.image.width / info.image.height;
          });
        }
      },
      onError: (dynamic exception, StackTrace? stackTrace) {
        _notifyImageLoadError(url);
      },
    );
    stream.addListener(listener);
    _streamListeners.add(listener);
    _imageStreams.add(stream);
  }

  void _updateZoomState(bool zoomed) {
    if (_isZoomed != zoomed) {
      setState(() => _isZoomed = zoomed);
      widget.onZoomChanged(zoomed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<String> videoUrls = _effectiveVideoUrls;
    final List<String> imageUrls = videoUrls.isNotEmpty
        ? widget.item.pureImageUrls
        : widget.item.origUrls;

    // 動画が含まれる場合（複数動画・または静止画と動画の混在投稿）
    if (videoUrls.isNotEmpty) {
      return SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.zero,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 全動画プレイヤーを縦並びで表示
            for (int vi = 0; vi < videoUrls.length; vi++)
              Padding(
                padding: const EdgeInsets.only(bottom: 4.0),
                child: VideoPlayerItem(
                  key: ValueKey('${widget.item.id}_video_$vi'),
                  videoUrl: videoUrls[vi],
                  thumbnailUrl: vi < widget.item.mediaUrls.length
                      ? widget.item.mediaUrls[vi]
                      : widget.item.thumbnailUrl,
                  autoPlay: vi == 0,
                  isFirst: vi == 0,
                  muteNotifier: vi == 0 ? widget.muteNotifier : null,
                  hideBrokenImages: widget.hideBrokenImages,
                  onMediaLoadError: _notifyImageLoadError,
                ),
              ),
            // 静止画が含まれている場合、静止画も縦並びで表示（混在メディア対応）
            for (int ii = 0; ii < imageUrls.length; ii++)
              Padding(
                padding: const EdgeInsets.only(bottom: 4.0),
                child: _buildSimpleImage(imageUrls[ii], ii),
              ),
            _buildTextDetail(),
          ],
        ),
      );
    }

    return SingleChildScrollView(
      physics: _isZoomed
          ? const NeverScrollableScrollPhysics()
          : const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildImageSlider(imageUrls),
          Visibility(
            visible: !_isZoomed,
            maintainSize: true,
            maintainAnimation: true,
            maintainState: true,
            child: _buildTextDetail(),
          ),
        ],
      ),
    );
  }

  /// [JA] 混在メディア表示用のシンプルな画像描画ウィジェット
  /// [EN] Simple image rendering widget for mixed-media display
  Widget _buildSimpleImage(String url, int index) {
    final double screenWidth = MediaQuery.of(context).size.width;
    final double ratio = _resolvedRatios[index] ?? 1.0;

    return Container(
      width: screenWidth,
      constraints: BoxConstraints(
        minHeight: 0,
        maxHeight: screenWidth / ratio,
      ),
      color: Colors.black,
      child: Image.network(
        url,
        fit: BoxFit.contain,
        alignment: Alignment.center,
        errorBuilder: (context, error, stackTrace) {
          _notifyImageLoadError(url);
          if (widget.hideBrokenImages) {
            return const SizedBox.shrink();
          }
          return const Center(
            child: Icon(Icons.broken_image, color: Colors.grey, size: 40),
          );
        },
      ),
    );
  }

  Widget _buildImageSlider(List<String> imageUrls) {
    final double screenWidth = MediaQuery.of(context).size.width;

    return Column(
      children: imageUrls.asMap().entries.map((entry) {
        final int i = entry.key;
        final String url = entry.value;
        final double ratio = _resolvedRatios[i] ?? 1.0;

        return Padding(
          padding: const EdgeInsets.only(bottom: 4.0),
          child: Container(
            width: screenWidth,
            constraints: BoxConstraints(
              minHeight: 0,
              maxHeight: _isZoomed
                  ? math.max(
                      MediaQuery.of(context).size.height,
                      screenWidth / ratio,
                    )
                  : screenWidth / ratio,
            ),
            child: _buildZoomableImage(url, widget.item.id, i),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildZoomableImage(String url, String itemId, int index) {
    final controller = _getController(index);

    return InteractiveViewer(
      transformationController: controller,
      boundaryMargin: EdgeInsets.zero,
      clipBehavior: Clip.none,
      minScale: 1.0,
      maxScale: 5.0,
      scaleEnabled: _isZoomed,
      panEnabled: _isZoomed,
      alignment: Alignment.topLeft,
      onInteractionEnd: (details) {
        final currentScale = controller.value.getMaxScaleOnAxis();
        _updateZoomState(currentScale > 1.0);
      },
      child: GestureDetector(
        onDoubleTapDown: (details) => _doubleTapDetails = details,
        onDoubleTap: () {
          if (controller.value.getMaxScaleOnAxis() > 1.0) {
            _runAnimationForIndex(index, Matrix4.identity());
            _updateZoomState(false);
          } else {
            _resetOtherZooms(index);

            final position = _doubleTapDetails!.localPosition;
            const double scale = 2.0;

            final Matrix4 result = Matrix4.identity()
              ..translate(position.dx, position.dy)
              ..scale(scale, scale)
              ..translate(-position.dx, -position.dy);
            _runAnimationForIndex(index, result);
            _updateZoomState(true);
          }
        },
        child: Image.network(
          url,
          fit: BoxFit.contain,
          alignment: Alignment.topLeft,
          errorBuilder: (context, error, stackTrace) {
            _notifyImageLoadError(url);
            if (widget.hideBrokenImages) {
              return const SizedBox.shrink();
            }
            return const Center(
              child: Icon(Icons.broken_image, color: Colors.grey, size: 40),
            );
          },
        ),
      ),
    );
  }

  final Map<int, TransformationController> _controllers = {};

  TransformationController _getController(int index) {
    return _controllers.putIfAbsent(index, () => TransformationController());
  }

  void _runAnimationForIndex(int index, Matrix4 targetMatrix) {
    final controller = _getController(index);

    _animationController.stop();
    if (_activeAnimationListener != null) {
      _animationController.removeListener(_activeAnimationListener!);
    }

    _animation = Matrix4Tween(begin: controller.value, end: targetMatrix)
        .animate(
          CurvedAnimation(parent: _animationController, curve: Curves.easeOut),
        );

    _activeAnimationListener = () {
      if (mounted && _animation != null) {
        controller.value = _animation!.value;
      }
    };
    _animationController.addListener(_activeAnimationListener!);

    _animationController.forward(from: 0);
  }

  void _resetOtherZooms(int activeIndex) {
    for (var entry in _controllers.entries) {
      if (entry.key != activeIndex) {
        entry.value.value = Matrix4.identity();
      }
    }
  }

  Widget _buildTextDetail() {
    for (var r in _urlRecognizers) {
      r.dispose();
    }
    _urlRecognizers.clear();

    final text = widget.item.fullText;
    final elements = linkify_pkg.linkify(
      text,
      linkifiers: [
        const UrlLinkifier(),
        UserTagLinkifier(),
        HashtagLinkifier(),
      ],
      options: const LinkifyOptions(humanize: false),
    );

    const defaultStyle = TextStyle(
      color: Colors.white,
      fontSize: 16,
      height: 1.6,
    );
    const linkStyle = TextStyle(
      color: Colors.blueAccent,
      fontWeight: FontWeight.bold,
      fontSize: 16,
      height: 1.6,
    );

    final spans = <InlineSpan>[];
    for (final element in elements) {
      if (element is UrlElement) {
        final isTag =
            element.url.startsWith('@') || element.url.startsWith('#');
        if (isTag) {
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: GestureDetector(
                onTap: () => _onTagTap(element.url),
                child: Text(element.text, style: linkStyle),
              ),
            ),
          );
        } else {
          final recognizer = TapGestureRecognizer()
            ..onTap = () => _onUrlTap(element.url);
          _urlRecognizers.add(recognizer);
          spans.add(
            TextSpan(
              text: element.text,
              style: const TextStyle(
                color: Colors.blueAccent,
                fontWeight: FontWeight.bold,
              ),
              recognizer: recognizer,
            ),
          );
        }
      } else {
        spans.add(TextSpan(text: element.text));
      }
    }

    final l10n = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 30.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text.rich(TextSpan(children: spans), style: defaultStyle),
          const SizedBox(height: 40),
          Text(
            l10n.postedAt(widget.item.formattedCreatedAt),
            style: const TextStyle(color: Colors.grey, fontSize: 13),
          ),
          if (widget.item.postUrl != null) ...[
            const SizedBox(height: 8),
            GestureDetector(
              onTap: () => _onUrlTap(widget.item.postUrl!),
              child: Text(
                l10n.viewOriginalPost,
                style: const TextStyle(
                  color: Colors.blueAccent,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
          const SizedBox(height: 100),
        ],
      ),
    );
  }

  /// ハッシュタグ・ユーザー名タップ → 対象プラットフォーム（X / Instagram / TikTok）を外部ブラウザで開く
  void _onTagTap(String tag) async {
    final postUrl = widget.item.postUrl ?? '';
    final isInstagram =
        postUrl.contains('instagram.com') ||
        widget.item.mediaUrls.any((u) => u.contains('cdninstagram.com'));
    final isTikTok =
        postUrl.contains('tiktok.com') ||
        widget.item.mediaUrls.any((u) => u.contains('tiktokcdn.com'));
    final String url;
    if (tag.startsWith('#')) {
      final cleaned = tag.substring(1);
      if (isInstagram) {
        url = 'https://www.instagram.com/explore/tags/${Uri.encodeComponent(cleaned)}/';
      } else if (isTikTok) {
        url = 'https://www.tiktok.com/tag/${Uri.encodeComponent(cleaned)}';
      } else {
        url = 'https://x.com/search?q=${Uri.encodeComponent(tag)}&src=typed_query&f=media';
      }
    } else if (tag.startsWith('@')) {
      final handle = Uri.encodeComponent(tag.substring(1));
      if (isInstagram) {
        url = 'https://www.instagram.com/$handle/';
      } else if (isTikTok) {
        url = 'https://www.tiktok.com/@$handle';
      } else {
        url = 'https://x.com/$handle';
      }
    } else {
      return;
    }
    final uri = Uri.tryParse(url);
    if (!UrlSecurity.isSafeHttpUrl(uri)) return;
    if (await canLaunchUrl(uri!)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  /// 通常URLタップ → 外部ブラウザで開く（http/https のみ許可）
  void _onUrlTap(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (!UrlSecurity.isSafeHttpUrl(uri)) return;
    if (await canLaunchUrl(uri!)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } else {
      debugPrint("Could not launch $url");
    }
  }
}

// ハッシュタグ用 Linkifier
class HashtagLinkifier extends Linkifier {
  @override
  List<LinkifyElement> parse(
    List<LinkifyElement> elements,
    LinkifyOptions options,
  ) {
    final list = <LinkifyElement>[];
    final regExp = RegExp(r"#[^\s#]+");

    for (var element in elements) {
      if (element is TextElement) {
        final matches = regExp.allMatches(element.text);
        if (matches.isEmpty) {
          list.add(element);
          continue;
        }

        int lastIndex = 0;
        for (var match in matches) {
          if (match.start > lastIndex) {
            list.add(
              TextElement(element.text.substring(lastIndex, match.start)),
            );
          }
          list.add(UrlElement(match.group(0)!, match.group(0)!));
          lastIndex = match.end;
        }
        if (lastIndex < element.text.length) {
          list.add(TextElement(element.text.substring(lastIndex)));
        }
      } else {
        list.add(element);
      }
    }
    return list;
  }
}

// カスタムLinkifier: @から始まる英数字とアンダースコアを抽出
class UserTagLinkifier extends Linkifier {
  @override
  List<LinkifyElement> parse(
    List<LinkifyElement> elements,
    LinkifyOptions options,
  ) {
    final list = <LinkifyElement>[];
    final regExp = RegExp(r"(@[a-zA-Z0-9_]+)", dotAll: true);

    for (var element in elements) {
      if (element is TextElement) {
        final matches = regExp.allMatches(element.text);
        if (matches.isEmpty) {
          list.add(element);
          continue;
        }

        int lastIndex = 0;
        for (var match in matches) {
          if (match.start > lastIndex) {
            list.add(
              TextElement(element.text.substring(lastIndex, match.start)),
            );
          }
          list.add(UrlElement(match.group(0)!, match.group(0)!));
          lastIndex = match.end;
        }
        if (lastIndex < element.text.length) {
          list.add(TextElement(element.text.substring(lastIndex)));
        }
      } else {
        list.add(element);
      }
    }
    return list;
  }
}
