import 'dart:convert';

/// Day key (`yyyy-MM-dd`, local time) → counter name → count.
typedef UsageBuckets = Map<String, Map<String, int>>;

/// Pure helpers for the buffered usage counters kept by `UsageRecorder`.
/// Free of Firebase imports so they are unit testable.
class UsageCounters {
  const UsageCounters._();

  /// Buckets older than this many days are dropped (never flushed) so an
  /// install that never gets approved can't grow its buffer forever.
  static const int keepDays = 31;

  static String dayKey(DateTime at) {
    final y = at.year.toString().padLeft(4, '0');
    final m = at.month.toString().padLeft(2, '0');
    final d = at.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  /// Adds [counters] to the [day] bucket of [into]. Non-positive values are
  /// ignored.
  static void add(UsageBuckets into, String day, Map<String, int> counters) {
    counters.forEach((name, value) {
      if (value <= 0) return;
      final bucket = into.putIfAbsent(day, () => <String, int>{});
      bucket[name] = (bucket[name] ?? 0) + value;
    });
  }

  static void addAll(UsageBuckets into, UsageBuckets other) {
    other.forEach((day, counters) => add(into, day, counters));
  }

  /// Subtracts exactly [flushed] from [from], dropping counters and days
  /// that reach zero. Events recorded after the flush snapshot was taken
  /// stay in [from].
  static void subtract(UsageBuckets from, UsageBuckets flushed) {
    flushed.forEach((day, counters) {
      final bucket = from[day];
      if (bucket == null) return;
      counters.forEach((name, value) {
        final remaining = (bucket[name] ?? 0) - value;
        if (remaining > 0) {
          bucket[name] = remaining;
        } else {
          bucket.remove(name);
        }
      });
      if (bucket.isEmpty) {
        from.remove(day);
      }
    });
  }

  static UsageBuckets copy(UsageBuckets source) => {
        for (final e in source.entries) e.key: Map<String, int>.of(e.value),
      };

  /// Drops buckets older than [keepDays] relative to [now].
  static void prune(UsageBuckets buckets, {required DateTime now}) {
    final cutoff = dayKey(now.subtract(const Duration(days: keepDays)));
    buckets.removeWhere((day, _) => day.compareTo(cutoff) < 0);
  }

  static String encode(UsageBuckets buckets) => jsonEncode(buckets);

  /// Tolerant decode: anything malformed is skipped.
  static UsageBuckets decode(String? raw) {
    final result = <String, Map<String, int>>{};
    if (raw == null || raw.isEmpty) return result;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return result;
      decoded.forEach((day, counters) {
        if (day is! String || counters is! Map) return;
        final parsed = <String, int>{};
        counters.forEach((name, value) {
          if (name is String && value is num && value > 0) {
            parsed[name] = value.toInt();
          }
        });
        if (parsed.isNotEmpty) result[day] = parsed;
      });
    } catch (_) {
      // Corrupt buffer: start over rather than crash.
    }
    return result;
  }
}
