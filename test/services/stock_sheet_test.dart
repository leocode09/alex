import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/services/stock_sheet.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 6, 15);
  int counter = 0;

  Product product({int stock = 10, DateTime? createdAt}) => Product(
        id: 'p1',
        name: 'Soap',
        price: 2,
        stock: stock,
        createdAt: createdAt ?? DateTime(2026, 11, 1),
      );

  InventoryMovement move(DateTime at, int delta, String reason) =>
      InventoryMovement(
        id: 'm${counter++}',
        productId: 'p1',
        productName: 'Soap',
        delta: delta,
        stockBefore: 0,
        stockAfter: 0,
        reason: reason,
        createdAt: at,
      );

  test('rewinds today\'s stock through each day\'s movements', () {
    final sheet = StockSheet.build(
      products: [product(stock: 10)],
      dayCount: 3,
      now: now,
      movements: [
        move(DateTime(2026, 12, 6, 9), -2, 'sale'),
        move(DateTime(2026, 12, 6, 10), 5, 'delivery'),
        move(DateTime(2026, 12, 5, 12), -3, 'sale'),
        move(DateTime(2026, 12, 5, 18), -1, 'variance_count'),
      ],
    );

    expect(sheet.days, [
      DateTime(2026, 12, 4),
      DateTime(2026, 12, 5),
      DateTime(2026, 12, 6),
    ]);
    final cells = sheet.rows.single.cells;
    expect(cells.map((c) => c.count), [11, 7, 10]);
    expect(cells[2].delivered, 5);
    expect(cells[2].sold, 2);
    expect(cells[1].sold, 3);
    expect(cells[1].counted, isTrue);
    expect(cells[2].counted, isFalse);
    expect(sheet.soldToday, 2);
    expect(sheet.deliveredToday, 5);
  });

  test('days before the product existed have no count', () {
    final sheet = StockSheet.build(
      products: [product(createdAt: DateTime(2026, 12, 5, 8))],
      movements: const [],
      dayCount: 3,
      now: now,
    );
    expect(sheet.rows.single.cells.map((c) => c.count), [null, 10, 10]);
  });

  test('days older than a trimmed log have no count', () {
    final sheet = StockSheet.build(
      products: [product()],
      movements: [move(DateTime(2026, 12, 5, 12), -1, 'sale')],
      dayCount: 3,
      now: now,
      historyStart: DateTime(2026, 12, 5, 12),
    );
    expect(sheet.rows.single.cells.map((c) => c.count), [null, 10, 10]);
  });

  test('movements dated after today still count toward today\'s stock', () {
    final sheet = StockSheet.build(
      products: [product(stock: 4)],
      movements: [move(DateTime(2026, 12, 7, 1), -2, 'sale')],
      dayCount: 1,
      now: now,
    );
    expect(sheet.rows.single.cells.single.count, 6);
  });

  test('a delivery corrected downwards lowers the day\'s delivered total', () {
    final sheet = StockSheet.build(
      products: [product(stock: 17)],
      dayCount: 1,
      now: now,
      movements: [
        move(DateTime(2026, 12, 6, 9), 10, 'delivery'),
        move(DateTime(2026, 12, 6, 10), -3, 'delivery'),
      ],
    );
    expect(sheet.rows.single.cells.single.delivered, 7);
    expect(sheet.deliveredToday, 7);
  });
}
