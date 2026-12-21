import '../models/inventory_movement.dart';
import '../models/product.dart';

/// Movement reasons that count as goods arriving in the shop.
const Set<String> stockSheetDeliveryReasons = {
  'restock',
  'bulk_restock',
  'delivery',
};

/// Reason recorded when a count is typed into the daily stock sheet.
const String stockSheetCountReason = 'count';

/// Reason recorded when a delivery is added from the daily stock sheet.
const String stockSheetDeliveryReason = 'delivery';

/// Reference id of the movement that undoes movement `<id>`: `undo:<id>`.
const String sheetUndoPrefix = 'undo:';

/// Reference id of a movement that corrects delivery `<id>`: `edit:<id>`.
const String sheetEditPrefix = 'edit:';

/// Reason of the movement that undoes a count. Not a variance: the
/// reconciler applies it as a plain change after the count it undoes.
const String stockSheetUndoCountReason = 'undo_count';

/// Ids of the movements undone in [movements].
Set<String> undoneMovementIds(Iterable<InventoryMovement> movements) => {
      for (final m in movements)
        if (m.referenceId?.startsWith(sheetUndoPrefix) ?? false)
          m.referenceId!.substring(sheetUndoPrefix.length),
    };

/// One product on one day of the daily stock sheet.
class StockSheetCell {
  const StockSheetCell({
    required this.count,
    this.delivered = 0,
    this.sold = 0,
    this.counted = false,
  });

  /// Units in the shop at the end of the day. Null when it can't be known:
  /// the product didn't exist yet, or the movement log no longer reaches back
  /// that far.
  final int? count;

  /// Units that arrived that day.
  final int delivered;

  /// Units that left through sales that day (net of edits and deletions).
  final int sold;

  /// Whether someone physically counted the product that day.
  final bool counted;
}

class StockSheetRow {
  const StockSheetRow({required this.product, required this.cells});

  final Product product;

  /// One per [StockSheet.days], in the same order.
  final List<StockSheetCell> cells;
}

/// Day-by-day stock per product, worked out from Alex's inventory movement
/// log: each day's closing count is today's stock with every later movement
/// undone. A movement recorded for an earlier day counts on that day
/// ([InventoryMovement.sheetTime]): it changed today's stock too, so the
/// days from it to today all follow. Ported from the Leonidas stock-count sheet, but instead of storing
/// separate daily counts it reads the movements Alex already records (and
/// syncs), so sales, restocks and counts from any device all show up.
class StockSheet {
  const StockSheet({
    required this.days,
    required this.rows,
    required this.soldToday,
    required this.deliveredToday,
  });

  /// Midnight of each day shown, oldest first; the last one is today.
  final List<DateTime> days;
  final List<StockSheetRow> rows;
  final int soldToday;
  final int deliveredToday;

  DateTime get today => days.last;

  static DateTime dayOf(DateTime time) =>
      DateTime(time.year, time.month, time.day);

  /// [movements] may be in any order. [historyStart] is the time of the
  /// oldest movement still in the log when the log has been trimmed; days
  /// that end before it show no count.
  factory StockSheet.build({
    required List<Product> products,
    required List<InventoryMovement> movements,
    required DateTime now,
    int dayCount = 7,
    DateTime? historyStart,
  }) {
    assert(dayCount > 0);
    final today = dayOf(now);
    final days = [
      for (var i = dayCount - 1; i >= 0; i--)
        DateTime(today.year, today.month, today.day - i),
    ];
    // Local midnights as instants: bounds[i] starts days[i], bounds.last is
    // tomorrow. Comparing epoch milliseconds against them gives the same
    // day as converting every movement to local time, without the cost
    // (a local DateTime is slow to build, and a busy log has thousands of
    // movements, recomputed on every sale while the sheet is open).
    final bounds = <int>[
      for (final day in days) day.millisecondsSinceEpoch,
      DateTime(today.year, today.month, today.day + 1).millisecondsSinceEpoch,
    ];
    final firstMs = bounds.first;
    final tomorrowMs = bounds.last;
    final historyStartMs = historyStart?.millisecondsSinceEpoch;

    final byProduct = <String, List<InventoryMovement>>{};
    for (final movement in movements) {
      byProduct.putIfAbsent(movement.productId, () => []).add(movement);
    }

    final undone = undoneMovementIds(movements);
    var soldToday = 0;
    var deliveredToday = 0;
    final rows = <StockSheetRow>[];

    final keyed = [for (final p in products) (p.name.toLowerCase(), p)]
      ..sort((a, b) => a.$1.compareTo(b.$1));
    final sortedProducts = [for (final entry in keyed) entry.$2];

    for (final product in sortedProducts) {
      // Net change, deliveries, sales and counts per day index. Movements
      // after today (a device clock ahead) are folded into "after today".
      final net = List<int>.filled(dayCount, 0);
      final delivered = List<int>.filled(dayCount, 0);
      final sold = List<int>.filled(dayCount, 0);
      final counted = List<bool>.filled(dayCount, false);
      var afterToday = 0;

      for (final movement
          in byProduct[product.id] ?? const <InventoryMovement>[]) {
        final at = movement.sheetTime.millisecondsSinceEpoch;
        if (at >= tomorrowMs) {
          afterToday += movement.delta;
          continue;
        }
        if (at < firstMs) continue;
        final index = _dayIndex(bounds, at);
        net[index] += movement.delta;
        // Corrections downwards are deliveries too (an over-recorded
        // delivery edited back), so they reduce the day's total.
        if (stockSheetDeliveryReasons.contains(movement.reason)) {
          delivered[index] += movement.delta;
        } else if (movement.reason.startsWith('sale')) {
          sold[index] -= movement.delta;
        }
        if (movement.isVariance && !undone.contains(movement.id)) {
          counted[index] = true;
        }
      }

      final createdMs = product.createdAt.millisecondsSinceEpoch;
      final cells = List<StockSheetCell>.filled(
        dayCount,
        const StockSheetCell(count: null),
      );
      // Walk back from today: the end of day i is the end of day i+1 with
      // day i+1's movements undone.
      var closing = product.stock - afterToday;
      for (var i = dayCount - 1; i >= 0; i--) {
        final dayEndMs = bounds[i + 1];
        // The product existed on day i when it was created before the day
        // ended; the log covers the day when it starts by the day's end.
        final known = createdMs < dayEndMs &&
            (historyStartMs == null || historyStartMs <= dayEndMs);
        cells[i] = StockSheetCell(
          count: known ? (closing < 0 ? 0 : closing) : null,
          delivered: delivered[i] < 0 ? 0 : delivered[i],
          sold: sold[i] < 0 ? 0 : sold[i],
          counted: counted[i],
        );
        closing -= net[i];
      }

      soldToday += cells.last.sold;
      deliveredToday += cells.last.delivered;
      rows.add(StockSheetRow(product: product, cells: cells));
    }

    return StockSheet(
      days: days,
      rows: rows,
      soldToday: soldToday,
      deliveredToday: deliveredToday,
    );
  }

  /// Index of the day in `[bounds[i], bounds[i + 1])` holding [atMs], which
  /// must lie in `[bounds.first, bounds.last)`.
  static int _dayIndex(List<int> bounds, int atMs) {
    var low = 0;
    var high = bounds.length - 2;
    while (low < high) {
      final mid = (low + high + 1) >> 1;
      if (bounds[mid] <= atMs) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    return low;
  }
}
