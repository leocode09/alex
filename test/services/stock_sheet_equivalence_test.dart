import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/services/stock_sheet.dart';

/// The day maths StockSheet.build used before it compared epoch
/// milliseconds against precomputed local midnights (one local DateTime per
/// movement). Kept here as the reference the fast version must match.
List<List<StockSheetCell>> referenceCells({
  required List<Product> products,
  required List<InventoryMovement> movements,
  required DateTime now,
  required int dayCount,
  DateTime? historyStart,
}) {
  DateTime dayOf(DateTime t) => DateTime(t.year, t.month, t.day);
  final today = dayOf(now);
  final days = [
    for (var i = dayCount - 1; i >= 0; i--)
      DateTime(today.year, today.month, today.day - i),
  ];
  final firstDay = days.first;
  final sorted = [...products]
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  final out = <List<StockSheetCell>>[];
  for (final product in sorted) {
    final net = List<int>.filled(dayCount, 0);
    final delivered = List<int>.filled(dayCount, 0);
    final sold = List<int>.filled(dayCount, 0);
    final counted = List<bool>.filled(dayCount, false);
    var afterToday = 0;
    for (final m in movements.where((m) => m.productId == product.id)) {
      final day = dayOf(m.createdAt.toLocal());
      if (day.isAfter(today)) {
        afterToday += m.delta;
        continue;
      }
      if (day.isBefore(firstDay)) continue;
      final index = (day.difference(firstDay).inHours / 24).round();
      net[index] += m.delta;
      if (stockSheetDeliveryReasons.contains(m.reason)) {
        delivered[index] += m.delta;
      } else if (m.reason.startsWith('sale')) {
        sold[index] -= m.delta;
      }
      if (m.isVariance) counted[index] = true;
    }
    final createdDay = dayOf(product.createdAt.toLocal());
    final cells = List<StockSheetCell>.filled(
        dayCount, const StockSheetCell(count: null));
    var closing = product.stock - afterToday;
    for (var i = dayCount - 1; i >= 0; i--) {
      final dayEnd = DateTime(days[i].year, days[i].month, days[i].day + 1);
      final known = !days[i].isBefore(createdDay) &&
          (historyStart == null || !historyStart.isAfter(dayEnd));
      cells[i] = StockSheetCell(
        count: known ? (closing < 0 ? 0 : closing) : null,
        delivered: delivered[i] < 0 ? 0 : delivered[i],
        sold: sold[i] < 0 ? 0 : sold[i],
        counted: counted[i],
      );
      closing -= net[i];
    }
    out.add(cells);
  }
  return out;
}

void main() {
  test('fast day maths matches the per-movement local-time version', () {
    final rng = Random(7);
    final now = DateTime(2026, 12, 14, 15, 30);
    final today = DateTime(now.year, now.month, now.day);
    const reasons = [
      'sale',
      'sale_edit',
      'restock',
      'delivery',
      'variance_count',
      'stock_set',
    ];
    for (var round = 0; round < 20; round++) {
      final products = [
        for (var p = 0; p < 15; p++)
          Product(
            id: 'p$p',
            name: p.isEven ? 'item $p' : 'Item $p',
            price: 10,
            stock: rng.nextInt(80),
            // Created anywhere from 40 days ago to later today.
            createdAt: today
                .subtract(Duration(days: rng.nextInt(40)))
                .add(Duration(minutes: rng.nextInt(24 * 60))),
          ),
      ];
      final movements = <InventoryMovement>[
        for (var m = 0; m < 300; m++)
          InventoryMovement(
            id: 'm$round-$m',
            productId: 'p${rng.nextInt(15)}',
            productName: 'x',
            delta: rng.nextInt(11) - 5,
            stockBefore: 0,
            stockAfter: 0,
            reason: reasons[rng.nextInt(reasons.length)],
            createdAt: switch (m % 4) {
              // Exactly on a midnight, inside or around the window.
              0 => DateTime(today.year, today.month,
                  today.day - rng.nextInt(35) + 1),
              // One millisecond before a midnight.
              1 => DateTime(today.year, today.month,
                      today.day - rng.nextInt(35) + 1)
                  .subtract(const Duration(milliseconds: 1)),
              // Stored as UTC, as synced records may be.
              2 => today
                  .subtract(Duration(minutes: rng.nextInt(40 * 24 * 60)))
                  .add(const Duration(days: 1))
                  .toUtc(),
              _ => today
                  .subtract(Duration(minutes: rng.nextInt(40 * 24 * 60))),
            },
          ),
      ];
      final historyStart = round.isEven
          ? null
          : today.subtract(Duration(days: rng.nextInt(20), hours: 3));
      for (final dayCount in const [1, 7, 14, 30]) {
        final sheet = StockSheet.build(
          products: products,
          movements: movements,
          now: now,
          dayCount: dayCount,
          historyStart: historyStart,
        );
        final expected = referenceCells(
          products: products,
          movements: movements,
          now: now,
          dayCount: dayCount,
          historyStart: historyStart,
        );
        expect(sheet.rows.length, expected.length);
        for (var r = 0; r < expected.length; r++) {
          for (var c = 0; c < dayCount; c++) {
            final got = sheet.rows[r].cells[c];
            final want = expected[r][c];
            final where = 'round $round, $dayCount days, row $r, day $c';
            expect(got.count, want.count, reason: where);
            expect(got.delivered, want.delivered, reason: where);
            expect(got.sold, want.sold, reason: where);
            expect(got.counted, want.counted, reason: where);
          }
        }
      }
    }
  });
}
