import 'package:alex/services/admin/admin_data_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 10, 13, 9, 30);

  test('extends from the current expiry while it is in the future', () {
    expect(
      AdminDataService.extendedExpiry(
        DateTime(2026, 11, 1, 23, 59, 59),
        days: 30,
        now: now,
      ),
      DateTime(2026, 12, 1, 23, 59, 59),
    );
  });

  test('extends from today when expired or unset', () {
    final fromToday = DateTime(2026, 11, 12, 23, 59, 59);
    expect(
      AdminDataService.extendedExpiry(DateTime(2026, 1, 1), days: 30, now: now),
      fromToday,
    );
    expect(
      AdminDataService.extendedExpiry(null, days: 30, now: now),
      fromToday,
    );
  });

  test('a year extension crosses year boundaries', () {
    expect(
      AdminDataService.extendedExpiry(
        DateTime(2026, 12, 31, 23, 59, 59),
        days: 365,
        now: now,
      ),
      DateTime(2027, 12, 31, 23, 59, 59),
    );
  });
}
