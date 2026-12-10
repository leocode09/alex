import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/services/report_metrics.dart';
import 'package:flutter_test/flutter_test.dart';

SaleItem _item(
  String productId,
  int qty,
  double price, {
  double? cost,
  String? name,
}) =>
    SaleItem(
      productId: productId,
      productName: name ?? productId,
      quantity: qty,
      price: price,
      costPrice: cost,
    );

Sale _sale(
  String id,
  List<SaleItem> items, {
  double? paid,
  String method = 'Cash',
  DateTime? at,
}) {
  final total = items.fold<double>(0, (s, i) => s + i.subtotal);
  return Sale(
    id: id,
    items: items,
    total: total,
    amountPaid: paid ?? total,
    paymentMethod: method,
    employeeId: 'till',
    createdAt: at ?? DateTime(2026, 12, 1),
  );
}

void main() {
  final soap = Product(id: 'soap', name: 'Soap', price: 3, costPrice: 9, stock: 5);

  test('profit uses the cost captured at sale time, not today\'s cost', () {
    final m = ReportMetrics.sales(
      [_sale('s1', [_item('soap', 2, 3, cost: 1)])],
      products: [soap],
    );
    expect(m.netSales, 6);
    expect(m.cogs, 2);
    expect(m.grossProfit, 4);
    expect(m.estimatedCostItems, 0);
  });

  test('legacy lines without a captured cost fall back and are flagged', () {
    final m = ReportMetrics.sales(
      [_sale('s1', [_item('soap', 1, 3)])],
      products: [soap],
    );
    expect(m.cogs, 9);
    expect(m.estimatedCostItems, 1);
    expect(m.missingCostItems, 0);
  });

  test('Pay Later sales count as billed and outstanding, not collected', () {
    final m = ReportMetrics.sales([
      _sale('s1', [_item('soap', 2, 5, cost: 1)], paid: 0, method: 'Pay Later'),
      _sale('s2', [_item('soap', 1, 5, cost: 1)]),
    ]);
    expect(m.recordedSales, 15);
    expect(m.collected, 5);
    expect(m.outstanding, 10);
    expect(m.paymentBreakdown['Pay Later']!.count, 1);
  });

  test('a category filter counts only matching lines', () {
    final m = ReportMetrics.sales(
      [
        _sale('s1', [_item('soap', 1, 3, cost: 1), _item('milk', 2, 4, cost: 2)]),
      ],
      itemFilter: (i) => i.productId == 'milk',
    );
    expect(m.netSales, 8);
    expect(m.itemsSold, 2);
    expect(m.cogs, 4);
    expect(m.recordedSales, 11); // whole sale still billed
  });

  test('product stats are keyed by id and use the newest name', () {
    final stats = ReportMetrics.productStats([
      _sale('a', [_item('soap', 1, 3, name: 'Soap')], at: DateTime(2026, 1, 1)),
      _sale('b', [_item('soap', 2, 3, name: 'Soap bar')],
          at: DateTime(2026, 2, 1)),
      _sale('c', [_item('soap2', 1, 3, name: 'Soap')]),
    ]);
    expect(stats.length, 2);
    expect(stats['soap']!.units, 3);
    expect(stats['soap']!.name, 'Soap bar');
  });

  test('stock value falls back to package prices and ignores negatives', () {
    final crate = Product(
      id: 'c',
      name: 'Soda',
      price: 0,
      stock: 24,
      packages: [
        ProductPackage(
          id: 'k',
          name: 'Crate',
          unitsPerPackage: 12,
          packagePrice: 24,
          packageCostPrice: 12,
        ),
      ],
    );
    final broken = Product(id: 'n', name: 'Neg', price: 5, stock: -3);
    final v = ReportMetrics.stockValue([crate, broken]);
    expect(v.retail, 48);
    expect(v.cost, 24);
    expect(v.missingCostUnits, 0);
  });
}
