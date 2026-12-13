/// A span of whole local calendar days as a half-open interval
/// `[start, end)`: [start] is midnight of the first day and [end] is
/// midnight after the last day, so every instant of every included day is
/// inside (23:59:59.999 included) and nothing of the next day is (its
/// 00:00:00.000 excluded).
///
/// Use this instead of `isAfter(start) && isBefore(endOfDay 23:59:59)`,
/// which drops sales made at exactly midnight and in the last second of the
/// day.
class DayRange {
  DayRange._(this.start, this.end);

  /// The single day containing [day].
  factory DayRange.day(DateTime day) =>
      DayRange.days(firstDay: day, lastDay: day);

  /// Every day from [firstDay] through [lastDay], both included (only the
  /// calendar date of each argument matters). Swapped arguments are
  /// reordered.
  factory DayRange.days({
    required DateTime firstDay,
    required DateTime lastDay,
  }) {
    var first = startOfDay(firstDay);
    var last = startOfDay(lastDay);
    if (last.isBefore(first)) {
      final swap = first;
      first = last;
      last = swap;
    }
    return DayRange._(first, _addDays(last, 1));
  }

  /// The [count] days ending with the day of [now] (default: today), so
  /// `lastDays(7)` is "the last 7 days including today".
  factory DayRange.lastDays(int count, {DateTime? now}) {
    final today = startOfDay(now ?? DateTime.now());
    final span = count < 1 ? 1 : count;
    return DayRange._(_addDays(today, -(span - 1)), _addDays(today, 1));
  }

  /// Today (or the day of [now]).
  factory DayRange.today({DateTime? now}) =>
      DayRange.day(now ?? DateTime.now());

  /// Yesterday (relative to [now], default today).
  factory DayRange.yesterday({DateTime? now}) =>
      DayRange.day(_addDays(startOfDay(now ?? DateTime.now()), -1));

  /// Midnight at the start of the first day (included).
  final DateTime start;

  /// Midnight after the last day (excluded).
  final DateTime end;

  /// Whether [instant] falls on one of the days.
  bool contains(DateTime instant) =>
      !instant.isBefore(start) && instant.isBefore(end);

  /// Number of calendar days covered.
  int get dayCount {
    var days = 0;
    for (var d = start; d.isBefore(end); d = _addDays(d, 1)) {
      days++;
    }
    return days;
  }

  /// The same number of days immediately before this range.
  DayRange previous() {
    final days = dayCount;
    return DayRange._(_addDays(start, -days), start);
  }

  /// Local midnight at the start of [instant]'s day.
  static DateTime startOfDay(DateTime instant) =>
      DateTime(instant.year, instant.month, instant.day);

  // Calendar arithmetic (not Duration), so DST changes never shift a day.
  static DateTime _addDays(DateTime day, int days) =>
      DateTime(day.year, day.month, day.day + days);

  @override
  bool operator ==(Object other) =>
      other is DayRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'DayRange[$start, $end)';
}
