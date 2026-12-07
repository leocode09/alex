import '../models/inventory_movement.dart';

/// Makes [Product.stock] converge across phones (LAN and cloud).
///
/// Product records merge newest-wins, which used to apply to `stock` too, so
/// two phones selling the same product between syncs lost one of the sales.
/// Every stock change also writes an [InventoryMovement] (unique id, synced
/// append-only), so after an import each phone recomputes stock from them:
///
/// * **Anchored:** when the product has an absolute movement (a physical
///   count — any `variance_*` reason — or `stock_set`), stock is that
///   movement's `stockAfter` plus every later movement's delta, from all
///   phones. Counts therefore also repair any earlier divergence.
/// * **Otherwise:** the local stock plus the deltas of movements that are new
///   to this phone, each applied exactly once. Movements already included in
///   a product record this phone first received from sync (created at or
///   before its [baselines] time), or older than [pruneHorizon] (the local
///   log was full, so an old movement may have been seen and dropped), are
///   skipped.
///
/// Pure: returns only the products whose stock must change.
class StockReconciler {
  const StockReconciler._();

  /// Reasons that set stock to an absolute value rather than adjust it.
  static const Set<String> absoluteReasons = {'stock_set'};

  static bool isAbsolute(InventoryMovement m) =>
      m.isVariance || absoluteReasons.contains(m.reason);

  static Map<String, int> reconcile({
    required Map<String, int> currentStock,
    required List<InventoryMovement> allMovements,
    required Set<String> newMovementIds,
    Map<String, DateTime> baselines = const {},
    DateTime? pruneHorizon,
  }) {
    if (newMovementIds.isEmpty) return const {};

    final touched = <String>{};
    final byProduct = <String, List<InventoryMovement>>{};
    for (final m in allMovements) {
      if (!currentStock.containsKey(m.productId)) continue;
      (byProduct[m.productId] ??= []).add(m);
      if (newMovementIds.contains(m.id)) touched.add(m.productId);
    }

    final result = <String, int>{};
    for (final productId in touched) {
      final movements = byProduct[productId]!
        ..sort((a, b) {
          final byTime = a.createdAt.compareTo(b.createdAt);
          return byTime != 0 ? byTime : a.id.compareTo(b.id);
        });
      final current = currentStock[productId]!;

      final anchorIndex = movements.lastIndexWhere(isAbsolute);
      int next;
      if (anchorIndex >= 0) {
        next = movements[anchorIndex].stockAfter;
        for (var i = anchorIndex + 1; i < movements.length; i++) {
          next += movements[i].delta;
        }
      } else {
        final baseline = baselines[productId];
        next = current;
        for (final m in movements) {
          if (!newMovementIds.contains(m.id)) continue;
          if (baseline != null && !m.createdAt.isAfter(baseline)) continue;
          if (pruneHorizon != null && m.createdAt.isBefore(pruneHorizon)) {
            continue;
          }
          next += m.delta;
        }
      }
      if (next < 0) next = 0;
      if (next != current) result[productId] = next;
    }
    return result;
  }
}
