import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../repositories/inventory_movement_repository.dart';
import '../services/stock_sheet.dart';
import 'inventory_movement_provider.dart';
import 'product_provider.dart';

/// How many days the daily stock sheet shows, today included.
final stockSheetDayCountProvider = StateProvider<int>((ref) => 7);

/// Built from the shared products and movement lists, so it refreshes
/// whenever a sale, restock, count or sync changes either of them.
final stockSheetProvider = FutureProvider<StockSheet>((ref) async {
  final dayCount = ref.watch(stockSheetDayCountProvider);
  final products = await ref.watch(productsProvider.future);
  final movements = await ref.watch(inventoryMovementsProvider.future);

  DateTime? historyStart;
  if (movements.length >= InventoryMovementRepository.maxEntries) {
    for (final movement in movements) {
      if (historyStart == null || movement.createdAt.isBefore(historyStart)) {
        historyStart = movement.createdAt;
      }
    }
  }

  return StockSheet.build(
    products: products,
    movements: movements,
    now: DateTime.now(),
    dayCount: dayCount,
    historyStart: historyStart,
  );
});
