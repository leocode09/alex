import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/services/report_query.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

SaleItem _item(String productId, double price, {String? name}) => SaleItem(
      productId: productId,
      productName: name ?? productId,
      quantity: 1,
      price: price,
    );

Sale _sale(
  String id,
  List<SaleItem> items, {
  String method = 'Cash',
  String? customer,
  DateTime? at,
}) =>
    Sale(
      id: id,
      items: items,
      total: items.fold<double>(0, (s, i) => s + i.subtotal),
      paymentMethod: method,
      customerNameSnapshot: customer,
      employeeId: 'till',
      createdAt: at ?? DateTime(2026, 12, 1, 10),
    );

InventoryMovement _move(String reason, DateTime at, {int delta = -1}) =>
    InventoryMovement(
      id: '$reason-${at.millisecondsSinceEpoch}',
      productId: 'p',
      productName: 'Soap',
      delta: delta,
      stockBefore: 5,
      stockAfter: 5 + delta,
      reason: reason,
      createdAt: at,
    );

void main() {
  final products = <String, Product>{
    'soap':
        Product(id: 'soap', name: 'Soap', price: 2, stock: 1, category: 'Home'),
    'cola': Product(
        id: 'cola', name: 'Cola', price: 1, stock: 1, category: 'Drinks'),
    'misc': Product(id: 'misc', name: 'Misc', price: 1, stock: 1),
  };
  final sales = [
    _sale('a', [_item('soap', 2), _item('cola', 1)], customer: 'Mugisha'),
    _sale('b', [_item('cola', 1)], method: 'Pay Later'),
    _sale('c', [_item('misc', 1)], method: ''),
  ];

  group('SaleFilter', () {
    test('no chips and no query keeps everything', () {
      expect(const SaleFilter().apply(sales, products), sales);
    });

    test('payment chip, with empty methods as Unknown', () {
      expect(
          const SaleFilter(payment: 'Pay Later')
              .apply(sales, products)
              .map((s) => s.id),
          ['b']);
      expect(
          const SaleFilter(payment: 'Unknown')
              .apply(sales, products)
              .map((s) => s.id),
          ['c']);
    });

    test(
        'category chip keeps invoices with a matching line and limits '
        'line figures to it', () {
      const filter = SaleFilter(category: 'Home');
      expect(filter.apply(sales, products).map((s) => s.id), ['a']);
      final lines = filter.itemFilter(products)!;
      expect(sales.first.items.where(lines).map((i) => i.productId), ['soap']);
      expect(
          const SaleFilter(category: 'Uncategorized')
              .apply(sales, products)
              .map((s) => s.id),
          ['c']);
    });

    test('letters in order match only when nothing contains the query', () {
      int count(String q) => SaleFilter(query: q).apply(sales, products).length;
      expect(count('cola'), greaterThan(0));
      expect(count('cla'), count('cola'));
      expect(count('zqx'), 0);
    });

    test('query matches products and customers, case-insensitive', () {
      expect(
          const SaleFilter(query: 'COLA')
              .apply(sales, products)
              .map((s) => s.id),
          ['a', 'b']);
      expect(
          const SaleFilter(query: 'mugi')
              .apply(sales, products)
              .map((s) => s.id),
          ['a']);
    });

    test('options are sorted and keep the selected values', () {
      final o = SaleFilter.options(sales.take(1).toList(), products,
          selectedPayment: 'Card');
      expect(o.payments, ['Card', 'Cash']);
      expect(o.categories, ['Drinks', 'Home']);
    });
  });

  test('ProductFilter out of stock includes negative stock', () {
    final list = [
      Product(id: '1', name: 'A', price: 1, stock: 0),
      Product(id: '2', name: 'B', price: 1, stock: -3),
      Product(id: '3', name: 'C', price: 1, stock: 4),
    ];
    expect(
        const ProductFilter(stockState: StockStateFilter.outOfStock)
            .apply(list)
            .map((p) => p.id),
        ['1', '2']);
    expect(
        const ProductFilter(stockState: StockStateFilter.low)
            .apply(list)
            .map((p) => p.id),
        ['3']);
  });

  group('VariancesInRange', () {
    final range =
        DateTimeRange(start: DateTime(2026, 12, 1), end: DateTime(2026, 12, 2));
    final log = [
      _move('sale', DateTime(2026, 12, 1, 12)),
      _move('variance_damage', DateTime(2026, 12, 1, 11)),
      _move('variance_count', DateTime(2026, 11, 30, 23)),
    ];

    test('keeps every variance in the period, nothing else', () {
      final v = VariancesInRange.from(log, range, cap: 100);
      expect(v.movements.map((m) => m.reason), ['variance_damage']);
      expect(v.truncated, isFalse);
    });

    test('flags a full log that starts after the period', () {
      final v = VariancesInRange.from(log.take(2).toList(), range, cap: 2);
      expect(v.truncated, isTrue);
      expect(VariancesInRange.from(log, range, cap: 3).truncated, isFalse);
    });
  });

  group('VarianceFilter', () {
    InventoryMovement v(String id, String productId, String name, int delta,
            {String reason = 'variance_count'}) =>
        InventoryMovement(
          id: id,
          productId: productId,
          productName: name,
          delta: delta,
          stockBefore: 5,
          stockAfter: 5 + delta,
          reason: reason,
          createdAt: DateTime(2026, 12, 1, 10),
        );
    final catalog = [
      products['soap']!.copyWith(name: 'Lavender Soap'),
      products['cola']!.copyWith(stock: 100),
      Product(id: 'cola2', name: 'Cola', price: 1, stock: 3, category: 'Drinks'),
    ];
    // Newest first. 'soap' was renamed after its first count; 'gone' was
    // deleted; two products are called "Cola".
    final variances = [
      v('1', 'soap', 'Lavender Soap', -2),
      v('2', 'soap', 'Soap', 3, reason: 'variance_damage'),
      v('3', 'cola', 'Cola', -1),
      v('4', 'cola2', 'Cola', -4),
      v('5', 'gone', 'Old thing', 1),
    ];

    test('the category chip keeps the variances of that category', () {
      final out = const VarianceFilter(category: 'Drinks')
          .apply(variances, catalog);
      expect(out.map((m) => m.id), ['3', '4']);
    });

    test('the stock chip keeps the variances of products in that state', () {
      final out = const VarianceFilter(stockState: StockStateFilter.low)
          .apply(variances, catalog);
      expect(out.map((m) => m.id), ['1', '2', '4']);
    });

    test('no chip keeps everything, deleted products included', () {
      expect(const VarianceFilter().apply(variances, catalog), hasLength(5));
      expect(
          const VarianceFilter(reason: 'variance_damage')
              .apply(variances, catalog)
              .map((m) => m.id),
          ['2']);
      expect(
          const VarianceFilter(query: 'old').apply(variances, catalog)
              .map((m) => m.id),
          ['5']);
    });

    test('top products are keyed by id and show the current name', () {
      final top = VarianceFilter.topProducts(variances, catalog);
      expect(top.map((e) => '${e.key}=${e.value}'), [
        'Lavender Soap=5',
        'Cola=4',
        'Cola=1',
        'Old thing=1',
      ]);
    });
  });

  group('ReportArchive', () {
    final now = DateTime(2026, 12, 11, 15);
    final cutoff = ReportArchive.cutoff(now, 14);

    test('cutoff is now minus the local window (first-sync floor)', () {
      // Later than the start of today minus the window.
      expect(cutoff, DateTime(2026, 11, 27, 15));
    });

    test('a later retention watermark becomes the cutoff', () {
      final watermark = DateTime(2026, 11, 30, 9);
      expect(ReportArchive.cutoff(now, 14, retentionWatermark: watermark),
          watermark);
      expect(
          ReportArchive.cutoff(now, 14,
              retentionWatermark: DateTime(2026, 11, 1)),
          DateTime(2026, 11, 27, 15));
    });

    test('fetches only the part of the period before the cutoff', () {
      final year =
          DateTimeRange(start: DateTime(2026, 1, 1), end: DateTime(2027, 1, 1));
      expect(ReportArchive.fetchWindow(year, cutoff),
          DateTimeRange(start: DateTime(2026, 1, 1), end: cutoff));

      final october = DateTimeRange(
          start: DateTime(2026, 10, 1), end: DateTime(2026, 11, 1));
      expect(ReportArchive.fetchWindow(october, cutoff), october);

      final week = DateTimeRange(
          start: DateTime(2026, 12, 5), end: DateTime(2026, 12, 12));
      expect(ReportArchive.fetchWindow(week, cutoff), isNull);
      expect(
          ReportArchive.fetchWindow(
              DateTimeRange(start: cutoff, end: DateTime(2026, 12, 12)),
              cutoff),
          isNull);
    });

    test(
        'merge: local wins, out-of-range rows dropped, archived ids '
        'marked', () {
      final range = DateTimeRange(
          start: DateTime(2026, 10, 1), end: DateTime(2026, 12, 12));
      // An old unpaid sale still on the device (it also exists in the
      // archive) must not hide the other archived sales.
      final oldLocal = _sale('old', [_item('soap', 2)],
          method: 'Pay Later', at: DateTime(2026, 10, 2));
      final localNew =
          _sale('new', [_item('cola', 1)], at: DateTime(2026, 12, 10));
      final archivedOld =
          _sale('old', [_item('soap', 99)], at: DateTime(2026, 10, 2));
      final archivedOnly =
          _sale('arch', [_item('cola', 1)], at: DateTime(2026, 10, 15));
      final outside =
          _sale('sept', [_item('cola', 1)], at: DateTime(2026, 9, 30, 23));

      final merged = ReportArchive.merge(
        [oldLocal, localNew],
        [archivedOld, archivedOnly, outside],
        range,
      );
      final byId = {for (final s in merged.sales) s.id: s};
      expect(byId.keys.toSet(), {'old', 'new', 'arch'});
      expect(identical(byId['old'], oldLocal), isTrue);
      expect(merged.archivedIds, {'arch'});
    });
  });
}
