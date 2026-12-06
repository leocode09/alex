import 'package:alex/services/admin/license_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('transient errors back off from 15 s, doubling, capped at 10 min', () {
    expect(
        licenseRetryDelay(1, code: 'unavailable'), const Duration(seconds: 15));
    expect(licenseRetryDelay(2, code: 'resource-exhausted'),
        const Duration(seconds: 30));
    expect(licenseRetryDelay(3), const Duration(seconds: 60));
    expect(licenseRetryDelay(30), const Duration(minutes: 10));
  });

  test('permission-denied starts at one minute', () {
    expect(licenseRetryDelay(1, code: 'permission-denied'),
        const Duration(minutes: 1));
    expect(licenseRetryDelay(2, code: 'permission-denied'),
        const Duration(minutes: 2));
    expect(licenseRetryDelay(9, code: 'permission-denied'),
        const Duration(minutes: 10));
  });
}
