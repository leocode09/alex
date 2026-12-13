import 'package:flutter/material.dart' show DateTimeRange;

import '../utils/date_ranges.dart';

/// The period a report covers.
///
/// Every range is half-open, `[start, end)` (the [DayRange] convention):
/// `end` is the first instant that is *not* included, so a sale at
/// 23:59:59.999 is inside "Today" and one at the next midnight is not.
/// Test membership with [ReportPeriod.contains].
enum ReportPeriod {
  today('Today'),
  yesterday('Yesterday'),
  last7Days('Last 7 days'),
  thisMonth('This month'),
  lastMonth('Last month'),
  thisYear('This year'),
  custom('Custom range');

  const ReportPeriod(this.label);

  /// Menu and caption text, the same everywhere.
  final String label;

  /// The range this period covers on the day of [now]. [custom] is the
  /// picked range for [ReportPeriod.custom] (today when none was picked).
  DateTimeRange range(DateTime now, {DateTimeRange? custom}) {
    switch (this) {
      case ReportPeriod.today:
        return _of(DayRange.today(now: now));
      case ReportPeriod.yesterday:
        return _of(DayRange.yesterday(now: now));
      case ReportPeriod.last7Days:
        return _of(DayRange.lastDays(7, now: now));
      case ReportPeriod.thisMonth:
        return _month(now.year, now.month);
      case ReportPeriod.lastMonth:
        return _month(now.year, now.month - 1);
      case ReportPeriod.thisYear:
        return _of(DayRange.days(
          firstDay: DateTime(now.year, 1, 1),
          lastDay: DateTime(now.year, 12, 31),
        ));
      case ReportPeriod.custom:
        return custom ?? _of(DayRange.today(now: now));
    }
  }

  /// A custom range from the pickers: the end minute is included (picking
  /// "until 18:30" keeps sales made at 18:30:40).
  static DateTimeRange customRange(DateTime start, DateTime endMinute) {
    final end = endMinute.add(const Duration(minutes: 1));
    return DateTimeRange(
      start: start,
      end: end.isAfter(start) ? end : start.add(const Duration(minutes: 1)),
    );
  }

  /// Whether [instant] is inside the half-open [range].
  static bool contains(DateTimeRange range, DateTime instant) =>
      !instant.isBefore(range.start) && instant.isBefore(range.end);

  static DateTimeRange _of(DayRange days) =>
      DateTimeRange(start: days.start, end: days.end);

  // DateTime normalises month 0 to December of the previous year.
  static DateTimeRange _month(int year, int month) => _of(DayRange.days(
        firstDay: DateTime(year, month, 1),
        lastDay: DateTime(year, month + 1, 0),
      ));
}
