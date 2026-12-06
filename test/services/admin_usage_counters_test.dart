import 'package:alex/services/admin/usage_counters.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('dayKey is zero padded local date', () {
    expect(UsageCounters.dayKey(DateTime(2026, 3, 7, 23, 59)), '2026-03-07');
  });

  test('add ignores non-positive values', () {
    final b = <String, Map<String, int>>{};
    UsageCounters.add(b, '2026-01-01', {'a': 2, 'b': 0, 'c': -3});
    UsageCounters.add(b, '2026-01-01', {'a': 1});
    expect(b, {
      '2026-01-01': {'a': 3},
    });
  });

  test('subtract keeps events recorded after the flush snapshot', () {
    final pending = <String, Map<String, int>>{};
    UsageCounters.add(pending, '2026-01-01', {'sales': 2, 'opens': 1});
    final flushed = UsageCounters.copy(pending);
    // Recorded while the batch was being built/sent.
    UsageCounters.add(pending, '2026-01-01', {'sales': 1});
    UsageCounters.add(pending, '2026-01-02', {'opens': 1});

    UsageCounters.subtract(pending, flushed);

    expect(pending, {
      '2026-01-01': {'sales': 1},
      '2026-01-02': {'opens': 1},
    });
  });

  test('subtract of everything leaves an empty buffer', () {
    final pending = <String, Map<String, int>>{};
    UsageCounters.add(pending, '2026-01-01', {'sales': 2});
    UsageCounters.subtract(pending, UsageCounters.copy(pending));
    expect(pending, isEmpty);
  });

  test('copy is deep', () {
    final pending = <String, Map<String, int>>{};
    UsageCounters.add(pending, '2026-01-01', {'sales': 2});
    final copy = UsageCounters.copy(pending);
    UsageCounters.add(pending, '2026-01-01', {'sales': 5});
    expect(copy['2026-01-01']!['sales'], 2);
  });

  test('prune drops buckets older than keepDays', () {
    final pending = <String, Map<String, int>>{
      '2025-01-01': {'a': 1},
      '2026-03-01': {'a': 1},
    };
    UsageCounters.prune(pending, now: DateTime(2026, 3, 10));
    expect(pending.keys, ['2026-03-01']);
  });

  test('encode/decode round trip and tolerate garbage', () {
    final pending = <String, Map<String, int>>{
      '2026-01-01': {'a': 1, 'b': 2},
    };
    expect(UsageCounters.decode(UsageCounters.encode(pending)), pending);
    expect(UsageCounters.decode(null), isEmpty);
    expect(UsageCounters.decode('not json'), isEmpty);
    expect(UsageCounters.decode('[1,2]'), isEmpty);
    expect(
      UsageCounters.decode('{"2026-01-01":{"a":"x","b":3,"c":-1},"d":5}'),
      {
        '2026-01-01': {'b': 3},
      },
    );
  });
}
