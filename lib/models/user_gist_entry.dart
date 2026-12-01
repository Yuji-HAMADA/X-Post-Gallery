/// [JA] user_gists の各アカウントデータモデル（新旧フォーマット両対応）
/// [EN] Account data model for user_gists (supports both legacy and structured formats)
class UserGistEntry {
  final String gistId;
  final int priorityUpdatedAt;
  final bool isCandidate;
  final bool isUnavailable;
  final bool hasVideo;
  final int lastMediaUpdatedAt;

  const UserGistEntry({
    required this.gistId,
    this.priorityUpdatedAt = 0,
    this.isCandidate = false,
    this.isUnavailable = false,
    this.hasVideo = false,
    this.lastMediaUpdatedAt = 0,
  });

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

  factory UserGistEntry.fromDynamic(dynamic value) {
    if (value is Map<String, dynamic>) {
      final gistId = (value['gist_id'] ?? '').toString();
      final isCandidate = value['is_candidate'] == true;
      final isUnavailable = value['is_unavailable'] == true;
      final hasVideo = value['has_video'] == true;
      return UserGistEntry(
        gistId: gistId,
        priorityUpdatedAt: _parseIntTimestamp(value['priority_updated_at']),
        isCandidate: isCandidate,
        isUnavailable: isUnavailable,
        hasVideo: hasVideo,
        lastMediaUpdatedAt: _parseIntTimestamp(value['last_media_updated_at']),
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
  }) {
    return UserGistEntry(
      gistId: gistId ?? this.gistId,
      priorityUpdatedAt: priorityUpdatedAt ?? this.priorityUpdatedAt,
      isCandidate: isCandidate ?? this.isCandidate,
      isUnavailable: isUnavailable ?? this.isUnavailable,
      hasVideo: hasVideo ?? this.hasVideo,
      lastMediaUpdatedAt: lastMediaUpdatedAt ?? this.lastMediaUpdatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'gist_id': gistId,
    'priority_updated_at': priorityUpdatedAt,
    if (isCandidate) 'is_candidate': true,
    if (isUnavailable) 'is_unavailable': true,
    if (hasVideo) 'has_video': true,
    if (lastMediaUpdatedAt > 0) 'last_media_updated_at': lastMediaUpdatedAt,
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
          lastMediaUpdatedAt == other.lastMediaUpdatedAt;

  @override
  int get hashCode => Object.hash(
        gistId,
        priorityUpdatedAt,
        isCandidate,
        isUnavailable,
        hasVideo,
        lastMediaUpdatedAt,
      );

  @override
  String toString() =>
      'UserGistEntry(gistId: $gistId, priorityUpdatedAt: $priorityUpdatedAt, isCandidate: $isCandidate, isUnavailable: $isUnavailable, hasVideo: $hasVideo, lastMediaUpdatedAt: $lastMediaUpdatedAt)';
}
