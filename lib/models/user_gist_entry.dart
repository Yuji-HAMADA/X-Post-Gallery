import 'package:flutter/foundation.dart';

/// [JA] user_gists の各アカウントデータモデル（新旧フォーマット両対応）
/// [EN] Account data model for user_gists (supports both legacy and structured formats)
class UserGistEntry {
  final String gistId;
  final int priorityUpdatedAt;
  final bool isCandidate;
  final bool isUnavailable;
  final bool hasVideo;
  final int lastMediaUpdatedAt;
  final List<String> categories;
  final Map<String, String> categoryThumbs;
  final int? mediaCount;
  final int? postCount;
  final int? xMediaCount;
  final bool isFullFetched;
  final bool isFullClassified;

  const UserGistEntry({
    required this.gistId,
    this.priorityUpdatedAt = 0,
    this.isCandidate = false,
    this.isUnavailable = false,
    this.hasVideo = false,
    this.lastMediaUpdatedAt = 0,
    this.categories = const [],
    this.categoryThumbs = const {},
    this.mediaCount,
    this.postCount,
    this.xMediaCount,
    this.isFullFetched = false,
    this.isFullClassified = false,
  });

  static int? _parseOptionalCount(dynamic raw) {
    if (raw == null) return null;
    if (raw is int) return raw >= 0 ? raw : null;
    if (raw is num) {
      final v = raw.toInt();
      return v >= 0 ? v : null;
    }
    if (raw is String) {
      final v = int.tryParse(raw.trim());
      return (v != null && v >= 0) ? v : null;
    }
    return null;
  }

  static int _parseIntTimestamp(dynamic raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) {
      return int.tryParse(raw) ??
          DateTime.tryParse(raw)?.millisecondsSinceEpoch ??
          0;
    }
    return 0;
  }

  static List<String> _parseCategories(dynamic raw) {
    if (raw is! List) return const [];
    return raw
        .map((e) => e?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }

  static Map<String, String> _parseCategoryThumbs(dynamic raw) {
    if (raw is! Map) return const {};
    final result = <String, String>{};
    raw.forEach((k, v) {
      final key = k?.toString() ?? '';
      final val = v?.toString() ?? '';
      if (key.isNotEmpty && val.isNotEmpty) {
        result[key] = val;
      }
    });
    return Map.unmodifiable(result);
  }

  factory UserGistEntry.fromDynamic(dynamic value) {
    if (value is Map<String, dynamic>) {
      final gistId = (value['gist_id'] ?? '').toString();
      final isCandidate = value['is_candidate'] == true;
      final isUnavailable = value['is_unavailable'] == true;
      final hasVideo = value['has_video'] == true;
      final isFullClassified = value['full_classified'] == true;
      // 後方互換: 分離前に full_classified=true だったアカウントも全件取得済みとして扱う
      final isFullFetched = value['full_fetched'] == true || isFullClassified;
      return UserGistEntry(
        gistId: gistId,
        priorityUpdatedAt: _parseIntTimestamp(value['priority_updated_at']),
        isCandidate: isCandidate,
        isUnavailable: isUnavailable,
        hasVideo: hasVideo,
        lastMediaUpdatedAt: _parseIntTimestamp(value['last_media_updated_at']),
        categories: _parseCategories(value['cats']),
        categoryThumbs: _parseCategoryThumbs(value['cat_thumbs']),
        mediaCount: _parseOptionalCount(value['media_count']),
        postCount: _parseOptionalCount(value['post_count']),
        xMediaCount: _parseOptionalCount(value['x_media_count']),
        isFullFetched: isFullFetched,
        isFullClassified: isFullClassified,
      );
    } else if (value is String) {
      return UserGistEntry(
        gistId: value,
        priorityUpdatedAt: 0,
        isCandidate: false,
        isUnavailable: false,
        hasVideo: false,
        lastMediaUpdatedAt: 0,
      );
    }
    return const UserGistEntry(
      gistId: '',
      priorityUpdatedAt: 0,
      isCandidate: false,
      isUnavailable: false,
      hasVideo: false,
      lastMediaUpdatedAt: 0,
    );
  }

  UserGistEntry copyWith({
    String? gistId,
    int? priorityUpdatedAt,
    bool? isCandidate,
    bool? isUnavailable,
    bool? hasVideo,
    int? lastMediaUpdatedAt,
    List<String>? categories,
    Map<String, String>? categoryThumbs,
    int? mediaCount,
    int? postCount,
    int? xMediaCount,
    bool? isFullFetched,
    bool? isFullClassified,
  }) {
    return UserGistEntry(
      gistId: gistId ?? this.gistId,
      priorityUpdatedAt: priorityUpdatedAt ?? this.priorityUpdatedAt,
      isCandidate: isCandidate ?? this.isCandidate,
      isUnavailable: isUnavailable ?? this.isUnavailable,
      hasVideo: hasVideo ?? this.hasVideo,
      lastMediaUpdatedAt: lastMediaUpdatedAt ?? this.lastMediaUpdatedAt,
      categories: categories ?? this.categories,
      categoryThumbs: categoryThumbs ?? this.categoryThumbs,
      mediaCount: mediaCount ?? this.mediaCount,
      postCount: postCount ?? this.postCount,
      xMediaCount: xMediaCount ?? this.xMediaCount,
      isFullFetched: isFullFetched ?? this.isFullFetched,
      isFullClassified: isFullClassified ?? this.isFullClassified,
    );
  }

  Map<String, dynamic> toJson() => {
    'gist_id': gistId,
    'priority_updated_at': priorityUpdatedAt,
    if (isCandidate) 'is_candidate': true,
    if (isUnavailable) 'is_unavailable': true,
    if (hasVideo) 'has_video': true,
    if (lastMediaUpdatedAt > 0) 'last_media_updated_at': lastMediaUpdatedAt,
    if (categories.isNotEmpty) 'cats': categories,
    if (categoryThumbs.isNotEmpty) 'cat_thumbs': categoryThumbs,
    if (mediaCount != null && mediaCount! > 0) 'media_count': mediaCount,
    if (postCount != null && postCount! > 0) 'post_count': postCount,
    if (xMediaCount != null && xMediaCount! >= 0) 'x_media_count': xMediaCount,
    if (isFullFetched) 'full_fetched': true,
    if (isFullClassified) 'full_classified': true,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UserGistEntry &&
          runtimeType == other.runtimeType &&
          gistId == other.gistId &&
          priorityUpdatedAt == other.priorityUpdatedAt &&
          isCandidate == other.isCandidate &&
          isUnavailable == other.isUnavailable &&
          hasVideo == other.hasVideo &&
          lastMediaUpdatedAt == other.lastMediaUpdatedAt &&
          listEquals(categories, other.categories) &&
          mapEquals(categoryThumbs, other.categoryThumbs) &&
          mediaCount == other.mediaCount &&
          postCount == other.postCount &&
          xMediaCount == other.xMediaCount &&
          isFullFetched == other.isFullFetched &&
          isFullClassified == other.isFullClassified;

  @override
  int get hashCode => Object.hash(
        gistId,
        priorityUpdatedAt,
        isCandidate,
        isUnavailable,
        hasVideo,
        lastMediaUpdatedAt,
        Object.hashAll(categories),
        Object.hashAll(
          categoryThumbs.entries.map((e) => Object.hash(e.key, e.value)),
        ),
        mediaCount,
        postCount,
        xMediaCount,
        isFullFetched,
        isFullClassified,
      );

  @override
  String toString() =>
      'UserGistEntry(gistId: $gistId, priorityUpdatedAt: $priorityUpdatedAt, isCandidate: $isCandidate, isUnavailable: $isUnavailable, hasVideo: $hasVideo, lastMediaUpdatedAt: $lastMediaUpdatedAt, categories: $categories, categoryThumbs: $categoryThumbs, mediaCount: $mediaCount, postCount: $postCount, xMediaCount: $xMediaCount, isFullFetched: $isFullFetched, isFullClassified: $isFullClassified)';
}
