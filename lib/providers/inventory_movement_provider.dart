import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/inventory_movement.dart';
import '../repositories/inventory_movement_repository.dart';
import '../models/sync_data.dart';
import 'sync_events_provider.dart';

final inventoryMovementRepositoryProvider =
    Provider<InventoryMovementRepository>((ref) {
  return InventoryMovementRepository();
});

/// The movement log (newest first) — the single repository read; every
/// provider below derives from it.
final inventoryMovementsProvider =
    FutureProvider<List<InventoryMovement>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.inventoryMovements));
  final repository = ref.watch(inventoryMovementRepositoryProvider);
  return repository.getAllMovements();
});

List<InventoryMovement> _take(Iterable<InventoryMovement> movements, int limit) =>
    movements.take(limit).toList();

final productInventoryMovementsProvider =
    FutureProvider.family<List<InventoryMovement>, String>(
        (ref, productId) async {
  final movements = await ref.watch(inventoryMovementsProvider.future);
  return _take(movements.where((m) => m.productId == productId), 50);
});

/// Every variance (stock count) movement, newest first.
final _allVariancesProvider =
    FutureProvider<List<InventoryMovement>>((ref) async {
  final movements = await ref.watch(inventoryMovementsProvider.future);
  return movements.where((m) => m.isVariance).toList();
});

final inventoryVariancesProvider =
    FutureProvider<List<InventoryMovement>>((ref) async {
  final variances = await ref.watch(_allVariancesProvider.future);
  return _take(variances, 200);
});

final productInventoryVariancesProvider =
    FutureProvider.family<List<InventoryMovement>, String>(
        (ref, productId) async {
  final variances = await ref.watch(_allVariancesProvider.future);
  return _take(variances.where((m) => m.productId == productId), 100);
});

final inventoryVarianceStatsProvider =
    FutureProvider<InventoryVarianceStats>((ref) async {
  final variances = await ref.watch(_allVariancesProvider.future);
  return InventoryVarianceStats.fromMovements(variances);
});

class InventoryVarianceStats {
  final int totalLogs;
  final int matchedLogs;
  final int adjustedLogs;
  final int unitsAdded;
  final int unitsRemoved;
  final int netUnits;
  final double retailImpact;
  final double costImpact;

  const InventoryVarianceStats({
    required this.totalLogs,
    required this.matchedLogs,
    required this.adjustedLogs,
    required this.unitsAdded,
    required this.unitsRemoved,
    required this.netUnits,
    required this.retailImpact,
    required this.costImpact,
  });

  factory InventoryVarianceStats.fromMovements(
      List<InventoryMovement> movements) {
    var matchedLogs = 0;
    var unitsAdded = 0;
    var unitsRemoved = 0;
    var retailImpact = 0.0;
    var costImpact = 0.0;

    for (final movement in movements) {
      if (movement.delta == 0) {
        matchedLogs += 1;
        continue;
      }
      if (movement.delta > 0) {
        unitsAdded += movement.delta;
      } else {
        unitsRemoved += -movement.delta;
      }
      retailImpact += movement.retailValueImpact;
      costImpact += movement.costValueImpact;
    }

    final netUnits = unitsAdded - unitsRemoved;
    return InventoryVarianceStats(
      totalLogs: movements.length,
      matchedLogs: matchedLogs,
      adjustedLogs: movements.length - matchedLogs,
      unitsAdded: unitsAdded,
      unitsRemoved: unitsRemoved,
      netUnits: netUnits,
      retailImpact: retailImpact,
      costImpact: costImpact,
    );
  }
}
