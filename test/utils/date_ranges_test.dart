import 'package:flutter_test/flutter_test.dart';

import 'package:alex/utils/date_ranges.dart';

void main() {
  final noon = DateTime(2026, 3, 15, 12);

  test('a day includes midnight and its last millisecond, not the next day',
      () {
    final day = DayRange.day(noon);
    expect(day.contains(DateTime(2026, 3, 15)), isTrue);
    expect(day.contains(DateTime(2026, 3, 15, 23, 59, 59, 999)), isTrue);
    expect(day.contains(DateTime(2026, 3, 16)), isFalse);
    expect(day.contains(DateTime(2026, 3, 14, 23, 59, 59, 999)), isFalse);
    expect(day.dayCount, 1);
  });

  test('lastDays includes today and the days before it', () {
    final week = DayRange.lastDays(7, now: noon);
    expect(week.start, DateTime(2026, 3, 9));
    expect(week.end, DateTime(2026, 3, 16));
    expect(week.dayCount, 7);
    expect(DayRange.lastDays(0, now: noon), DayRange.today(now: noon));
  });

  test('previous is the same number of days right before', () {
    final week = DayRange.lastDays(7, now: noon);
    final before = week.previous();
    expect(before.end, week.start);
    expect(before.dayCount, 7);
    expect(
        DayRange.today(now: noon).previous(), DayRange.yesterday(now: noon));
  });

  test('days() reorders swapped bounds and spans month ends', () {
    final range = DayRange.days(
      firstDay: DateTime(2026, 3, 2, 8),
      lastDay: DateTime(2026, 2, 27, 20),
    );
    expect(range.start, DateTime(2026, 2, 27));
    expect(range.end, DateTime(2026, 3, 3));
    expect(range.dayCount, 4);
  });

  test('yesterday crosses a year boundary', () {
    expect(DayRange.yesterday(now: DateTime(2026, 1, 1, 0, 30)).start,
        DateTime(2025, 12, 31));
  });
}
