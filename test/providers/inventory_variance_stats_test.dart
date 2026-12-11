import 'package:alex/models/inventory_movement.dart';
import 'package:alex/providers/inventory_movement_provider.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the 7-day variance tiles count every variance of the week', () async {
    final now = DateTime.now();
    // A shop counting 50 products a day for 6 days, plus one old count.
    final log = <InventoryMovement>[
      for (var i = 0; i < 300; i++)
        InventoryMovement(
          id: 'count-$i',
          productId: 'p${i % 50}',
          productName: 'P${i % 50}',
          delta: -1,
          stockBefore: 10,
          stockAfter: 9,
          reason: 'variance_count',
          createdAt: now.subtract(Duration(hours: i ~/ 50 * 24, minutes: i)),
        ),
      InventoryMovement(
        id: 'old',
        productId: 'p0',
        productName: 'P0',
        delta: -1,
        stockBefore: 10,
        stockAfter: 9,
        reason: 'variance_count',
        createdAt: now.subtract(const Duration(days: 9)),
      ),
    ];
    final container = ProviderContainer(overrides: [
      inventoryMovementsProvider.overrideWith((ref) async => log),
    ]);
    addTearDown(container.dispose);

    final stats =
        await container.read(recentInventoryVarianceStatsProvider.future);
    expect(stats.totalLogs, 300);
    expect(stats.netUnits, -300);
    // The recent list stays short.
    final recent =
        await container.read(recentInventoryVarianceLogsProvider.future);
    expect(recent, hasLength(8));
  });
}
