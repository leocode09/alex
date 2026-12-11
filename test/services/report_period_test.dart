import 'package:alex/services/report_period.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTimeRange r(DateTime s, DateTime e) => DateTimeRange(start: s, end: e);

  group('ReportPeriod.range is half-open', () {
    final now = DateTime(2026, 12, 11, 15, 30);

    test('today', () {
      expect(ReportPeriod.today.range(now),
          r(DateTime(2026, 12, 11), DateTime(2026, 12, 12)));
    });

    test('yesterday across a month and year start', () {
      expect(ReportPeriod.yesterday.range(DateTime(2027, 1, 1, 9)),
          r(DateTime(2026, 12, 31), DateTime(2027, 1, 1)));
    });

    test('last 7 days includes today', () {
      expect(ReportPeriod.last7Days.range(now),
          r(DateTime(2026, 12, 5), DateTime(2026, 12, 12)));
    });

    test('this month in December ends at the next year', () {
      expect(ReportPeriod.thisMonth.range(now),
          r(DateTime(2026, 12, 1), DateTime(2027, 1, 1)));
    });

    test('last month in January is the previous December', () {
      expect(ReportPeriod.lastMonth.range(DateTime(2027, 1, 20)),
          r(DateTime(2026, 12, 1), DateTime(2027, 1, 1)));
    });

    test('last month in March covers all of February', () {
      expect(ReportPeriod.lastMonth.range(DateTime(2028, 3, 3)),
          r(DateTime(2028, 2, 1), DateTime(2028, 3, 1)));
    });

    test('this year', () {
      expect(ReportPeriod.thisYear.range(now),
          r(DateTime(2026, 1, 1), DateTime(2027, 1, 1)));
    });

    test('custom uses the picked range, today without one', () {
      final picked = r(DateTime(2026, 12, 1, 22), DateTime(2026, 12, 2, 2));
      expect(ReportPeriod.custom.range(now, custom: picked), picked);
      expect(ReportPeriod.custom.range(now),
          ReportPeriod.today.range(now));
    });
  });

  test('custom ranges include the picked end minute', () {
    final range = ReportPeriod.customRange(
        DateTime(2026, 12, 31, 22), DateTime(2027, 1, 1, 2, 30));
    expect(range.end, DateTime(2027, 1, 1, 2, 31));
    expect(ReportPeriod.contains(range, DateTime(2027, 1, 1, 2, 30, 40)),
        isTrue);
    expect(ReportPeriod.contains(range, DateTime(2027, 1, 1, 2, 31)), isFalse);
  });

  test('contains keeps midnight and the last instant of the day', () {
    final today = ReportPeriod.today.range(DateTime(2026, 12, 11, 8));
    expect(ReportPeriod.contains(today, DateTime(2026, 12, 11)), isTrue);
    expect(
        ReportPeriod.contains(today, DateTime(2026, 12, 11, 23, 59, 59, 999)),
        isTrue);
    expect(ReportPeriod.contains(today, DateTime(2026, 12, 12)), isFalse);
    expect(ReportPeriod.contains(today, DateTime(2026, 12, 10, 23, 59)),
        isFalse);
  });

  test('labels read the same everywhere', () {
    expect(ReportPeriod.last7Days.label, 'Last 7 days');
    expect(ReportPeriod.values.map((p) => p.label).toSet().length,
        ReportPeriod.values.length);
  });
}
