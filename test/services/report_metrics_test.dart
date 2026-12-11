import 'package:alex/models/customer_payment_entry.dart';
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

  group('collected', () {
    final start = DateTime(2026, 12, 1);
    final end = DateTime(2026, 12, 2);

    test('counts up-front payments of the period and repayments made in it',
        () {
      // Booked yesterday as Pay Later, repaid 30 today: counts today.
      final old = _sale('old', [_item('p', 1, 100)],
          paid: 30, method: 'Pay Later', at: DateTime(2026, 11, 30));
      // Booked today, 40 cash up front, 20 repaid today.
      final today = _sale('today', [_item('p', 1, 100)],
          paid: 60, at: DateTime(2026, 12, 1, 9));
      final cash = _sale('cash', [_item('p', 1, 50)],
          at: DateTime(2026, 12, 1, 10));
      final payments = [
        CustomerPaymentEntry(
          id: 'pay-1',
          customerId: 'c1',
          amount: 30,
          deviceId: 'd',
          allocations: const [
            PaymentAllocation(saleId: 'old', amount: 30, paidBefore: 0),
          ],
          createdAt: DateTime(2026, 12, 1, 11),
        ),
        CustomerPaymentEntry(
          id: 'pay-2',
          customerId: 'c1',
          amount: 20,
          creditedAmount: 5,
          deviceId: 'd',
          allocations: const [
            PaymentAllocation(saleId: 'today', amount: 20, paidBefore: 40),
          ],
          createdAt: DateTime(2026, 12, 1, 12),
        ),
      ];
      final m = ReportMetrics.collected(
        sales: [old, today, cash],
        payments: payments,
        start: start,
        end: end,
      );
      expect(m.upFront, 90); // 40 + 50
      expect(m.repaid, 55); // 30 + 20 + 5 kept as credit
      expect(m.repayments, 2);
      expect(m.total, 145);
    });

    test('ignores repayments outside the period', () {
      final m = ReportMetrics.collected(
        sales: const [],
        payments: [
          CustomerPaymentEntry(
            id: 'pay-1',
            customerId: 'c1',
            amount: 30,
            deviceId: 'd',
            createdAt: DateTime(2026, 12, 2),
          ),
        ],
        start: start,
        end: end,
      );
      expect(m.total, 0);
      expect(m.repayments, 0);
    });
  });
}
