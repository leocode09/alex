import 'dart:convert';

import 'package:alex/models/sale.dart';
import 'package:alex/providers/expense_provider.dart';
import 'package:alex/providers/inventory_movement_provider.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/providers/sale_provider.dart';
import 'package:alex/services/cloud/cloud_history_service.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/services/report_period.dart';
import 'package:alex/ui/pages/reports/report_providers.dart';
import 'package:alex/ui/pages/reports/reports_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

SaleItem _item(double price) =>
    SaleItem(productId: 'p1', productName: 'Soap', quantity: 1, price: price);

Sale _sale(String id, double price, DateTime at,
        {double? paid, String method = 'Cash'}) =>
    Sale(
      id: id,
      items: [_item(price)],
      total: price,
      amountPaid: paid,
      paymentMethod: method,
      employeeId: 'till',
      createdAt: at,
    );

class _FakeArchive extends ArchivedSalesSource {
  _FakeArchive(this._now, this.archived);

  final DateTime _now;
  final List<Sale> archived;
  final List<(DateTime, DateTime)> fetches = [];

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<int> localWindowDays() async => 14;

  @override
  Future<DateTime?> retentionWatermark() async => null;

  @override
  DateTime now() => _now;

  @override
  Future<CloudHistoryResult> fetch(
      DateTime start, DateTime endInclusive) async {
    fetches.add((start, endInclusive));
    return CloudHistoryResult(
      sales: [
        for (final s in archived)
          if (!s.createdAt.isBefore(start) &&
              !s.createdAt.isAfter(endInclusive))
            s,
      ],
      truncated: false,
    );
  }
}

class _YearFilters extends ReportFiltersNotifier {
  @override
  ReportFilters build() => const ReportFilters(period: ReportPeriod.thisYear);
}

Widget _page({
  required List<Sale> sales,
  List<Override> extra = const [],
}) {
  return ProviderScope(
    overrides: [
      salesProvider.overrideWith((ref) async => sales),
      productsProvider.overrideWith((ref) async => const []),
      expensesProvider.overrideWith((ref) async => const []),
      inventoryMovementsProvider.overrideWith((ref) async => const []),
      ...extra,
    ],
    child: MaterialApp(theme: AppTheme.lightTheme, home: const ReportsPage()),
  );
}

void main() {
  setUp(() => PinService.instance.resetForTest());
  tearDown(() => PinService.instance.resetForTest());

  testWidgets('financial PIN locks the Sales tab before anything renders',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'user_pin': '1234',
      'pin_is_set': true,
      'pin_preferences': jsonEncode({
        'login': false,
        PinKeys.reports: false,
        PinKeys.viewFinancialReports: true,
        PinKeys.viewInventoryReports: false,
      }),
    });
    final now = DateTime.now();
    await tester.pumpWidget(_page(sales: [_sale('s1', 10, now)]));

    // Before the PIN check resolves nothing protected is painted.
    expect(find.text('Net sales'), findsNothing);
    await tester.pumpAndSettle();

    // The PIN keypad is pushed for the Sales tab; cancel it.
    expect(find.textContaining('financial reports'), findsWidgets);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();

    expect(find.text('Financial reports are locked'), findsOneWidget);
    expect(find.text('Net sales'), findsNothing);
    expect(find.text('Collected'), findsNothing);

    // Inventory needs no PIN here, so it opens.
    await tester.tap(find.text('Inventory'));
    await tester.pumpAndSettle();
    expect(find.text('Units on hand'), findsOneWidget);
  });

  testWidgets(
      'Sales tab shows gross, collected and outstanding without '
      'overflow on a narrow phone', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await tester.binding.setSurfaceSize(const Size(360, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now();
    await tester.pumpWidget(_page(sales: [
      _sale('paid', 1234567.89, now.subtract(const Duration(minutes: 3))),
      _sale('later', 30, now.subtract(const Duration(minutes: 1)),
          paid: 0, method: 'Pay Later'),
    ]));
    await tester.pumpAndSettle();

    expect(find.text('Gross sales'), findsOneWidget);
    expect(find.text('Collected'), findsOneWidget);
    expect(find.text('Outstanding'), findsOneWidget);
    expect(find.text('\$30.00'), findsWidgets);
    expect(find.text('Pay Later and part-paid'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'archived sales are read only before the local cutoff and '
      'merged with local ones', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final now = DateTime.now();
    // Now minus the window (later than the start of today minus it).
    final cutoff = now.subtract(const Duration(days: 14));
    // Old enough to be archived but still inside this year.
    final archivedAt = cutoff.subtract(const Duration(days: 1));
    final yearStart = DateTime(now.year, 1, 1);
    if (archivedAt.isBefore(yearStart)) return; // first days of January

    final oldUnpaid =
        _sale('old-unpaid', 5, archivedAt, paid: 0, method: 'Pay Later');
    final archive = _FakeArchive(now, [
      oldUnpaid, // also on the device: local wins
      _sale('cloud-only', 40, archivedAt.add(const Duration(hours: 1))),
    ]);
    await tester.pumpWidget(_page(
      sales: [oldUnpaid, _sale('today', 10, now)],
      extra: [
        archivedSalesSourceProvider.overrideWithValue(archive),
        reportFiltersProvider.overrideWith(_YearFilters.new),
      ],
    ));
    await tester.pumpAndSettle();

    // The old local sale does not suppress the fetch, and the fetch stops
    // at the cutoff.
    expect(archive.fetches, hasLength(1));
    expect(archive.fetches.single.$1, yearStart);
    expect(archive.fetches.single.$2,
        cutoff.subtract(const Duration(milliseconds: 1)));
    expect(
        find.text('Including 1 archived sales from the cloud for this period.'),
        findsOneWidget);
    // 5 + 40 + 10 net sales.
    expect(find.text('\$55.00'), findsWidgets);
  });
}
