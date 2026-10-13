import 'package:alex/services/admin/device_report_gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 10, 13, 12);
  final fp = DeviceReportGate.fingerprint(
    uid: 'u1',
    shopId: 's1',
    shopName: 'Shop',
    deviceName: 'Ann',
    appVersion: '1.0.10+11',
  );

  test('first report always goes out', () {
    expect(
      DeviceReportGate.shouldReport(
        fingerprint: fp,
        lastFingerprint: null,
        lastReportedAt: null,
        now: now,
      ),
      isTrue,
    );
  });

  test('unchanged identity waits 12 hours', () {
    bool check(Duration ago) => DeviceReportGate.shouldReport(
          fingerprint: fp,
          lastFingerprint: fp,
          lastReportedAt: now.subtract(ago),
          now: now,
        );
    expect(check(const Duration(hours: 1)), isFalse);
    expect(check(const Duration(hours: 11, minutes: 59)), isFalse);
    expect(check(const Duration(hours: 12)), isTrue);
  });

  test('any identity change reports immediately', () {
    for (final changed in [
      DeviceReportGate.fingerprint(
          uid: 'u2',
          shopId: 's1',
          shopName: 'Shop',
          deviceName: 'Ann',
          appVersion: '1.0.10+11'),
      DeviceReportGate.fingerprint(
          uid: 'u1',
          shopId: null,
          shopName: null,
          deviceName: 'Ann',
          appVersion: '1.0.10+11'),
      DeviceReportGate.fingerprint(
          uid: 'u1',
          shopId: 's1',
          shopName: 'Shop 2',
          deviceName: 'Ann',
          appVersion: '1.0.10+11'),
      DeviceReportGate.fingerprint(
          uid: 'u1',
          shopId: 's1',
          shopName: 'Shop',
          deviceName: 'Bob',
          appVersion: '1.0.10+11'),
      DeviceReportGate.fingerprint(
          uid: 'u1',
          shopId: 's1',
          shopName: 'Shop',
          deviceName: 'Ann',
          appVersion: '1.0.11+12'),
    ]) {
      expect(changed, isNot(fp));
      expect(
        DeviceReportGate.shouldReport(
          fingerprint: changed,
          lastFingerprint: fp,
          lastReportedAt: now.subtract(const Duration(minutes: 1)),
          now: now,
        ),
        isTrue,
      );
    }
  });

  test('a clock moved backwards re-reports', () {
    expect(
      DeviceReportGate.shouldReport(
        fingerprint: fp,
        lastFingerprint: fp,
        lastReportedAt: now.add(const Duration(days: 1)),
        now: now,
      ),
      isTrue,
    );
  });
}
