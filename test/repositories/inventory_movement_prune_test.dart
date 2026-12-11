import 'package:alex/models/inventory_movement.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef Repo = InventoryMovementRepository;

void main() {
  final now = DateTime(2026, 12, 11, 12);

  /// [count] movements, newest first, one every [step] back from [now].
  List<InventoryMovement> log(int count, Duration step) => [
        for (var i = 0; i < count; i++)
          InventoryMovement(
            id: 'm$i',
            productId: 'p',
            productName: 'P',
            delta: -1,
            stockBefore: 1,
            stockAfter: 0,
            reason: 'sale',
            createdAt: now.subtract(step * i),
          ),
      ];

  group('prune', () {
    test('a small log is never pruned, however old', () {
      final items = log(Repo.minEntries, const Duration(days: 3));
      expect(Repo.prune(items, now), isFalse);
      expect(items, hasLength(Repo.minEntries));
    });

    test('a busy shop keeps every movement of the retention window', () {
      // 300 movements a day for 60 days: far more than the old 2000 cap.
      final items = log(300 * 60, const Duration(minutes: 4, seconds: 48));
      expect(Repo.prune(items, now), isTrue);
      final cutoff = now.subtract(const Duration(days: Repo.retentionDays));
      expect(items.last.createdAt.isBefore(cutoff), isFalse);
      // Capped by the hard ceiling, never beyond.
      expect(items.length, lessThanOrEqualTo(Repo.maxEntries));
      expect(items.length, greaterThan(Repo.minEntries));
    });

    test('old movements beyond the minimum are dropped, oldest first', () {
      final items = log(Repo.minEntries + 500, const Duration(days: 1));
      expect(Repo.prune(items, now), isTrue);
      expect(items, hasLength(Repo.minEntries));
      expect(items.first.id, 'm0');
      expect(items.last.id, 'm${Repo.minEntries - 1}');
    });

    test('the hard ceiling bounds even a log entirely in the window', () {
      final items = log(Repo.maxEntries + 100, const Duration(seconds: 10));
      expect(Repo.prune(items, now), isTrue);
      expect(items, hasLength(Repo.maxEntries));
      expect(items.first.id, 'm0');
    });
  });

  group('historyStart', () {
    test('is null while the log is below the minimum (nothing dropped)', () {
      expect(Repo.historyStart(log(10, const Duration(days: 1))), isNull);
    });

    test('is the oldest kept movement once pruning may have run', () {
      final items = log(Repo.minEntries, const Duration(hours: 1));
      expect(Repo.historyStart(items), items.last.createdAt);
    });
  });

  test('writes prune the stored log by age', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final repo = InventoryMovementRepository();
    final old = [
      for (var i = 0; i < Repo.minEntries + 10; i++)
        InventoryMovement(
          id: 'old$i',
          productId: 'p',
          productName: 'P',
          delta: 1,
          stockBefore: 0,
          stockAfter: 1,
          reason: 'restock',
          createdAt: DateTime.now().subtract(Duration(days: 100, minutes: i)),
        ),
    ];
    await repo.replaceAllMovements(old);
    await repo.addMovement(InventoryMovement(
      id: 'fresh',
      productId: 'p',
      productName: 'P',
      delta: 1,
      stockBefore: 1,
      stockAfter: 2,
      reason: 'restock',
    ));
    final stored = await repo.getAllMovements();
    expect(stored.first.id, 'fresh');
    expect(stored, hasLength(Repo.minEntries));
    await repo.clearLocal();
  });
}
