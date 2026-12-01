import '../utils/date_helper.dart';
import 'tweet_item.dart';

/// [JA] ランダム表示の期間フィルタ種別
/// [EN] Date filter type for random gallery view
enum RandomDateFilterType {
  all,
  recentDays,
  customRange,
}

/// [JA] ランダム表示用の期間フィルタ条件（全期間 / 直近N日 / 日付範囲指定）
/// [EN] Date filter configuration for random view (all / recent N days / custom date range)
class RandomDateFilter {
  static const List<int> presetRecentDays = [7, 30, 90];

  final RandomDateFilterType type;
  final int? recentDays;
  final DateTime? startDate; // JST date-only (year/month/day)
  final DateTime? endDate; // JST date-only (year/month/day)

  const RandomDateFilter._({
    required this.type,
    this.recentDays,
    this.startDate,
    this.endDate,
  });

  const RandomDateFilter.all() : this._(type: RandomDateFilterType.all);

  factory RandomDateFilter.recentDays(int days) {
    final normalized = days < 1 ? 1 : days;
    return RandomDateFilter._(
      type: RandomDateFilterType.recentDays,
      recentDays: normalized,
    );
  }

  factory RandomDateFilter.customRange(DateTime start, DateTime end) {
    final s = DateTime.utc(start.year, start.month, start.day);
    final e = DateTime.utc(end.year, end.month, end.day);
    final orderedStart = s.isAfter(e) ? e : s;
    final orderedEnd = s.isAfter(e) ? s : e;
    return RandomDateFilter._(
      type: RandomDateFilterType.customRange,
      startDate: orderedStart,
      endDate: orderedEnd,
    );
  }

  bool get isActive => type != RandomDateFilterType.all;

  /// [JA] JST 基準の開始・終了境界（parseToJstDateTime と同じ UTC表現の JST 時刻）を返す
  /// [EN] Resolves inclusive JST start/end bounds matching parseToJstDateTime representation
  ({DateTime? start, DateTime? end}) resolveBoundsJst({DateTime? nowUtc}) {
    switch (type) {
      case RandomDateFilterType.all:
        return (start: null, end: null);
      case RandomDateFilterType.recentDays:
        final days = recentDays ?? 30;
        final jstNow = (nowUtc ?? DateTime.now().toUtc()).add(
          const Duration(hours: 9),
        );
        final jstWallNow = DateTime.utc(
          jstNow.year,
          jstNow.month,
          jstNow.day,
          jstNow.hour,
          jstNow.minute,
          jstNow.second,
        );
        return (
          start: jstWallNow.subtract(Duration(days: days)),
          end: null,
        );
      case RandomDateFilterType.customRange:
        if (startDate == null || endDate == null) {
          return (start: null, end: null);
        }
        return (
          start: DateTime.utc(
            startDate!.year,
            startDate!.month,
            startDate!.day,
            0,
            0,
            0,
          ),
          end: DateTime.utc(
            endDate!.year,
            endDate!.month,
            endDate!.day,
            23,
            59,
            59,
          ),
        );
    }
  }

  /// [JA] 指定ツイートが期間フィルタ条件に合致するか判定（期間指定有効時は日時不明を除外）
  /// [EN] Checks whether the tweet falls within the active date filter (excludes unknown dates)
  bool matchesTweet(TweetItem item, {DateTime? nowUtc}) {
    if (!isActive) return true;
    final dt = parseToJstDateTime(item.createdAt);
    if (dt == null) return false;
    final bounds = resolveBoundsJst(nowUtc: nowUtc);
    if (bounds.start != null && dt.isBefore(bounds.start!)) return false;
    if (bounds.end != null && dt.isAfter(bounds.end!)) return false;
    return true;
  }

  /// [JA] マスターGistの最新投稿日時から、子Gistフェッチ前に明らかに期間外なアカウントを除外する判定
  /// [EN] Pre-filters accounts using their Master Gist latest timestamp before fetching child Gists
  bool mightAccountHaveMatchingPost(
    TweetItem latestAccountItem, {
    DateTime? nowUtc,
  }) {
    if (!isActive) return true;
    final latestDt = parseToJstDateTime(latestAccountItem.createdAt);
    if (latestDt == null) return true;
    final bounds = resolveBoundsJst(nowUtc: nowUtc);
    if (bounds.start != null && latestDt.isBefore(bounds.start!)) {
      return false;
    }
    return true;
  }

  static String formatYmd(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}/${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')}';

  Map<String, dynamic> toJson() => {
    'type': type.name,
    if (recentDays != null) 'recent_days': recentDays,
    if (startDate != null)
      'start_date':
          '${startDate!.year.toString().padLeft(4, '0')}-${startDate!.month.toString().padLeft(2, '0')}-${startDate!.day.toString().padLeft(2, '0')}',
    if (endDate != null)
      'end_date':
          '${endDate!.year.toString().padLeft(4, '0')}-${endDate!.month.toString().padLeft(2, '0')}-${endDate!.day.toString().padLeft(2, '0')}',
  };

  factory RandomDateFilter.fromJson(Map<String, dynamic> json) {
    final typeName = json['type']?.toString();
    if (typeName == RandomDateFilterType.recentDays.name) {
      final rawDays = json['recent_days'];
      final days = rawDays is int ? rawDays : int.tryParse('$rawDays');
      if (days != null && days >= 1) {
        return RandomDateFilter.recentDays(days);
      }
    } else if (typeName == RandomDateFilterType.customRange.name) {
      final s = DateTime.tryParse(json['start_date']?.toString() ?? '');
      final e = DateTime.tryParse(json['end_date']?.toString() ?? '');
      if (s != null && e != null) {
        return RandomDateFilter.customRange(s, e);
      }
    }
    return const RandomDateFilter.all();
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RandomDateFilter &&
          type == other.type &&
          recentDays == other.recentDays &&
          startDate == other.startDate &&
          endDate == other.endDate;

  @override
  int get hashCode => Object.hash(type, recentDays, startDate, endDate);
}
