import 'package:alex/models/customer_payment_entry.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/services/report_metrics.dart';
import 'package:flutter/material.dart' show DateTimeRange;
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
  final soap =
      Product(id: 'soap', name: 'Soap', price: 3, costPrice: 9, stock: 5);

  test('profit uses the cost captured at sale time, not today\'s cost', () {
    final m = ReportMetrics.sales(
      [
        _sale('s1', [_item('soap', 2, 3, cost: 1)])
      ],
      products: [soap],
    );
    expect(m.netSales, 6);
    expect(m.cogs, 2);
    expect(m.grossProfit, 4);
    expect(m.estimatedCostItems, 0);
  });

  test('legacy lines without a captured cost fall back and are flagged', () {
    final m = ReportMetrics.sales(
      [
        _sale('s1', [_item('soap', 1, 3)])
      ],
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
        _sale(
            's1', [_item('soap', 1, 3, cost: 1), _item('milk', 2, 4, cost: 2)]),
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
      final cash =
          _sale('cash', [_item('p', 1, 50)], at: DateTime(2026, 12, 1, 10));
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

    test('a payment entry seen twice counts once', () {
      final paidNow =
          _sale('cash', [_item('p', 1, 100)], at: DateTime(2026, 12, 1, 9));
      // Pay Later booked today, 50 paid at the till before the repayment.
      final payLater = _sale('later', [_item('p', 1, 200)],
          paid: 100, method: 'Pay Later', at: DateTime(2026, 12, 1, 10));
      final payment = CustomerPaymentEntry(
        id: 'pay-1',
        customerId: 'c1',
        amount: 50,
        creditedAmount: 5,
        deviceId: 'A',
        allocations: const [
          PaymentAllocation(saleId: 'later', amount: 50, paidBefore: 50),
        ],
        createdAt: DateTime(2026, 12, 1, 15),
      );
      final m = ReportMetrics.collected(
        sales: [paidNow, payLater],
        payments: [payment, payment],
        start: start,
        end: end,
      );
      expect(m.upFront, 150); // 100 cash + 50 before the repayment
      expect(m.repaid, 55); // 50 + 5 kept as credit, once
      expect(m.repayments, 1);
      expect(m.total, 205);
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

  test('credit-redeemed sales: billed is net sales minus credit', () {
    final items = [_item('soap', 2, 5, cost: 1)];
    final sale = Sale(
      id: 'cr',
      items: items,
      total: 7,
      creditApplied: 3,
      amountPaid: 7,
      paymentMethod: 'Cash',
      employeeId: 'till',
      createdAt: DateTime(2026, 12, 1),
    );
    final m = ReportMetrics.sales([sale]);
    expect(m.netSales, 10);
    expect(m.recordedSales, 7);
    expect(m.creditUsed, 3);
    expect(m.collected + m.outstanding, m.recordedSales);
    expect(m.grossProfit, 8); // profit is on net sales, not on billed
  });

  test('gross sales are before line discounts', () {
    final discounted = SaleItem(
      productId: 'soap',
      productName: 'Soap',
      quantity: 2,
      price: 5,
      discount: 1,
    );
    final m = ReportMetrics.sales([
      _sale('d', [discounted])
    ]);
    expect(m.netSales, 8);
    expect(m.discounts, 2);
    expect(m.grossSales, 10);
  });

  test('staff totals are net sales per employee', () {
    Sale by(String who, double price) => Sale(
          id: '$who$price',
          items: [_item('soap', 1, price)],
          total: price,
          paymentMethod: 'Cash',
          employeeId: who,
        );
    final s = ReportMetrics.staff([by('ann', 5), by('ann', 3), by('bo', 4)]);
    expect(s['ann'], (orders: 2, netSales: 8.0));
    expect(s['bo'], (orders: 1, netSales: 4.0));
  });

  group('packages sold', () {
    SaleItem pack(String product, int qty, String name, int units,
            {String? id}) =>
        SaleItem(
          productId: product,
          productName: product,
          quantity: qty,
          price: 1000.0 * units,
          packageId: id ?? 'pkg-$name',
          packageName: name,
          unitsPerPackage: units,
        );
    SaleItem single(String product, int qty) => SaleItem(
          productId: product,
          productName: product,
          quantity: qty,
          price: 1000,
          packageId: productPackageSingleItemId,
          packageName: 'Single',
          unitsPerPackage: 1,
        );

    final sales = [
      _sale('s1', [
        pack('Red Bull', 2, 'Carton', 24),
        single('Red Bull', 3),
        _item('Soap', 4, 500),
      ]),
      _sale('s2', [
        pack('Red Bull', 1, 'Carton', 24),
        pack('Red Bull', 1, 'Pack', 6),
        _item('Red Bull', 2, 1000),
      ]),
    ];

    test('totals count packages and loose units apart', () {
      final m = ReportMetrics.sales(sales);
      expect(m.itemsSold, 2 * 24 + 3 + 4 + 24 + 6 + 2);
      expect(m.packagesSold, 4);
      expect(m.singlesSold, 3 + 4 + 2);
    });

    test('per product: each package kind, then singles', () {
      final stats = ReportMetrics.productStats(sales);
      final redBull = stats['Red Bull']!;
      expect(redBull.units, 3 * 24 + 6 + 3 + 2);
      expect(redBull.packageCount, 4);
      expect(redBull.singles, 5);
      expect(redBull.breakdown, '3 Carton (24), 1 Pack (6), 5 singles');
      final soap = stats['Soap']!;
      expect(soap.packages, isEmpty);
      expect(soap.breakdown, '');
      expect(soap.singles, 4);
    });

    test('a category filter also filters the package counts', () {
      final m = ReportMetrics.sales(sales,
          itemFilter: (i) => i.productId == 'Soap');
      expect(m.packagesSold, 0);
      expect(m.singlesSold, 4);
    });
  });

  group('revenueSeries', () {
    DateTimeRange r(DateTime a, DateTime b) => DateTimeRange(start: a, end: b);

    test('a day is charted per hour', () {
      final s = ReportMetrics.revenueSeries(
        [
          _sale('a', [_item('soap', 1, 3)], at: DateTime(2026, 12, 1, 0)),
          _sale('b', [_item('soap', 1, 4)],
              at: DateTime(2026, 12, 1, 23, 59, 59)),
          _sale('x', [_item('soap', 1, 9)], at: DateTime(2026, 12, 2)),
        ],
        r(DateTime(2026, 12, 1), DateTime(2026, 12, 2)),
      );
      expect(s.unit, RevenueBucket.hour);
      expect(s.starts.length, 24);
      expect(s.values.first, 3);
      expect(s.values.last, 4);
      expect(s.values.fold<double>(0, (a, b) => a + b), 7);
    });

    test('a custom range across midnight keeps both days', () {
      final s = ReportMetrics.revenueSeries(
        [
          _sale('a', [_item('soap', 1, 3)], at: DateTime(2026, 12, 1, 23, 30)),
          _sale('b', [_item('soap', 1, 4)], at: DateTime(2026, 12, 2, 1, 10)),
        ],
        r(DateTime(2026, 12, 1, 22), DateTime(2026, 12, 2, 2)),
      );
      expect(s.unit, RevenueBucket.hour);
      expect(s.starts, [
        DateTime(2026, 12, 1, 22),
        DateTime(2026, 12, 1, 23),
        DateTime(2026, 12, 2, 0),
        DateTime(2026, 12, 2, 1),
      ]);
      expect(s.values, [0, 3, 0, 4]);
    });

    test('up to 62 days are charted per day', () {
      final s = ReportMetrics.revenueSeries(
        [
          _sale('a', [_item('soap', 1, 3)], at: DateTime(2026, 12, 3, 12))
        ],
        r(DateTime(2026, 11, 1), DateTime(2026, 12, 11)),
      );
      expect(s.unit, RevenueBucket.day);
      expect(s.starts.length, 40);
      expect(s.starts.first, DateTime(2026, 11, 1));
      expect(s.starts.last, DateTime(2026, 12, 10));
      expect(s.values[32], 3);
    });

    test('a year is charted per month', () {
      final s = ReportMetrics.revenueSeries(
        [
          _sale('a', [_item('soap', 1, 3)], at: DateTime(2026, 12, 31, 23))
        ],
        r(DateTime(2026, 1, 1), DateTime(2027, 1, 1)),
      );
      expect(s.unit, RevenueBucket.month);
      expect(s.starts.length, 12);
      expect(s.values.last, 3);
    });

    test('ranges over several years keep every month in order', () {
      final s = ReportMetrics.revenueSeries(
        [
          _sale('a', [_item('soap', 1, 3)], at: DateTime(2025, 11, 20)),
          _sale('b', [_item('soap', 1, 5)], at: DateTime(2027, 2, 1)),
        ],
        r(DateTime(2025, 11, 15), DateTime(2027, 2, 10)),
      );
      expect(s.unit, RevenueBucket.month);
      expect(s.starts.length, 16);
      expect(s.starts.first, DateTime(2025, 11, 1));
      expect(s.starts[2], DateTime(2026, 1, 1));
      expect(s.starts.last, DateTime(2027, 2, 1));
      expect(s.values.first, 3);
      expect(s.values.last, 5);
    });

    test('a category filter charts only matching lines', () {
      final s = ReportMetrics.revenueSeries(
        [
          _sale('a', [_item('soap', 1, 3), _item('milk', 1, 4)],
              at: DateTime(2026, 12, 1, 9)),
        ],
        r(DateTime(2026, 12, 1), DateTime(2026, 12, 2)),
        itemFilter: (i) => i.productId == 'milk',
      );
      expect(s.values[9], 4);
    });
  });
}
