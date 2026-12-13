import 'package:alex/services/time_tamper_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const hour = 3600 * 1000;
  final base = DateTime.utc(2026, 12, 10, 8).millisecondsSinceEpoch;

  String? check({required int wallDelta, int elapsedDelta = hour}) =>
      TimeTamperService.driftReason(
        lastWallMs: base,
        lastElapsedMs: 1000,
        wallNowMs: base + wallDelta,
        elapsedNowMs: 1000 + elapsedDelta,
      );

  test('a clock running normally is fine', () {
    expect(check(wallDelta: hour), isNull);
    expect(check(wallDelta: hour - 60 * 1000), isNull); // small drift
  });

  test('a clock moved back is flagged', () {
    expect(check(wallDelta: hour - 3 * hour), contains('moved back'));
    expect(check(wallDelta: hour - 24 * hour), contains('moved back'));
  });

  test('moving forward (network correction of a slow clock) is not', () {
    expect(check(wallDelta: hour + 6 * hour), isNull);
  });

  test('time zone and daylight-saving changes do not move UTC', () {
    // Epoch milliseconds are UTC: a zone change leaves them untouched.
    expect(check(wallDelta: hour), isNull);
  });

  test('a reboot (monotonic clock restarted) is not flagged', () {
    expect(check(wallDelta: -5 * hour, elapsedDelta: -500), isNull);
  });

  test('missing samples are not flagged', () {
    expect(
      TimeTamperService.driftReason(
        lastWallMs: null,
        lastElapsedMs: null,
        wallNowMs: base,
        elapsedNowMs: 5,
      ),
      isNull,
    );
  });
}
