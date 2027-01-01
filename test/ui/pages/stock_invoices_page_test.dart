import 'dart:convert';

import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/stock_invoice.dart';
import 'package:alex/providers/inventory_movement_provider.dart';
import 'package:alex/providers/printer_provider.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/providers/sale_provider.dart';
import 'package:alex/providers/stock_invoice_provider.dart';
import 'package:alex/routing/gate.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/services/printer_service.dart';
import 'package:alex/services/stock_invoice_service.dart';
import 'package:alex/services/stock_sheet_sales.dart';
import 'package:alex/ui/pages/inventory/day_receipt_page.dart';
import 'package:alex/ui/pages/inventory/stock_invoice_editor_page.dart';
import 'package:alex/ui/pages/auth/pin_entry_page.dart';
import 'package:alex/ui/pages/inventory/stock_invoices_page.dart';
import 'package:alex/ui/pages/inventory/widgets/stock_invoice_access.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:alex/utils/money_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Records what the pages ask for, without the stores.
class _FakeService extends StockInvoiceService {
  _FakeService() : super(syncTrigger: (_) {});

  StockCountPlan? nextPlan;
  final List<(String, Map<String, StockQuantity>)> saved = [];
  final List<String> deleted = [];
  int repriced = 0;
  final List<(String, Map<String, StockQuantity>)> lists = [];

  StockInvoice _made(StockInvoiceKind kind) => StockInvoice(
      id: 'made', kind: kind, lines: const [], createdAt: DateTime.now());

  @override
  Future<StockCountPlan> planCount(
    Map<String, StockQuantity> quantities, {
    StockInvoice? replacing,
  }) async =>
      nextPlan!;

  @override
  Future<StockInvoice> saveInStore(Map<String, StockQuantity> quantities,
      {required String author}) async {
    saved.add(('in_store', quantities));
    return _made(StockInvoiceKind.inStore);
  }

  @override
  Future<StockInvoice> saveCameIn(Map<String, StockQuantity> quantities,
      {required String author}) async {
    saved.add(('came_in', quantities));
    return _made(StockInvoiceKind.cameIn);
  }

  @override
  Future<StockInvoice> replaceList(
      StockInvoice old, Map<String, StockQuantity> quantities,
      {required String author}) async {
    lists.add((old.id, quantities));
    return _made(old.kind);
  }

  @override
  Future<StockInvoice> repriceSold(
      {({Product before, Product after})? edited}) async {
    repriced++;
    return _made(StockInvoiceKind.sold);
  }

  @override
  Future<void> delete(StockInvoice invoice) async => deleted.add(invoice.id);
}

void main() {
  final now = DateTime.now();
  final soap = Product(id: 'soap', name: 'Soap', price: 2, stock: 10);
  final beer = Product(
    id: 'beer',
    name: 'Beer',
    price: 1,
    costPrice: 0.5,
    stock: 30,
    looseStock: 6,
    packages: [
      ProductPackage(
          id: 'crate',
          name: 'Crate',
          unitsPerPackage: 24,
          packagePrice: 24,
          packageCostPrice: 12,
          packageCount: 1),
    ],
  );

  StockInvoiceLine line(int units, {int before = 0, int cameIn = 0,
          int left = 0, double? profit}) =>
      StockInvoiceLine(
          productId: 'soap',
          name: 'Soap',
          units: units,
          singles: units,
          amount: units * 2.0,
          before: before,
          cameIn: cameIn,
          left: left,
          profit: profit);

  // Yesterday: 10 in store. Today: 5 came in, 8 left, so 7 sold.
  final yesterday = DateTime(now.year, now.month, now.day - 1, 9);
  final history = [
    StockInvoice(
        id: 'sold-b',
        kind: StockInvoiceKind.sold,
        countId: 'b',
        saleId: 'x',
        since: yesterday,
        createdAt: now,
        lines: [line(7, before: 10, cameIn: 5, left: 8, profit: 3.5)]),
    StockInvoice(
        id: 'b',
        kind: StockInvoiceKind.inStore,
        createdAt: now,
        lines: [line(8)]),
    StockInvoice(
        id: 'c',
        kind: StockInvoiceKind.cameIn,
        createdAt: now.subtract(const Duration(milliseconds: 5)),
        lines: [line(5)]),
    StockInvoice(
        id: 'a',
        kind: StockInvoiceKind.inStore,
        createdAt: yesterday,
        lines: [line(10)]),
  ];

  late _FakeService service;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    MoneyFormat.current = MoneyFormat.defaults;
    service = _FakeService();
  });

  Future<void> pump(
    WidgetTester tester, {
    List<StockInvoice> invoices = const [],
    ThemeData? theme,
    Size size = const Size(420, 900),
    double keyboard = 0,
    Widget home = const StockInvoicesPage(),
    PrinterService? printer,
    List<Sale> sales = const [],
    List<Product>? products,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        stockInvoicesProvider.overrideWith((ref) async => invoices),
        stockInvoiceServiceProvider.overrideWithValue(service),
        productsProvider.overrideWith((ref) async => products ?? [soap, beer]),
        salesProvider.overrideWith((ref) async => sales),
        inventoryMovementsProvider
            .overrideWith((ref) async => <InventoryMovement>[]),
        if (printer != null) printerServiceProvider.overrideWithValue(printer),
      ],
      child: MaterialApp(theme: theme ?? AppTheme.lightTheme, home: home),
    ));
    await tester.pumpAndSettle();
  }

  Finder key(String k) => find.byKey(ValueKey(k));

  for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
    testWidgets('the list, by day (${theme.brightness.name})', (tester) async {
      await pump(tester,
          invoices: history, theme: theme, size: const Size(360, 640));
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text('Sold'), findsOneWidget);
      expect(find.text(r'$14.00'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('an empty list says how to start', (tester) async {
    await pump(tester);
    expect(find.textContaining('Start with In store'), findsOneWidget);
    expect(key('stock-new-in-store'), findsOneWidget);
    expect(key('stock-new-came-in'), findsOneWidget);
  });

  testWidgets('the sold invoice: sum, total, profit, print', (tester) async {
    final printed = <String>[];
    final printer = PrinterService()
      ..debugDocumentPrintOverride =
          (document) async => printed.add(document.toPlainText());
    addTearDown(() => printer.debugDocumentPrintOverride = null);
    await pump(tester, invoices: history, printer: printer);
    await tester.tap(key('stock-invoice-sold-b'));
    await tester.pumpAndSettle();
    expect(find.textContaining('10 + 5 - 8 = 7'), findsOneWidget);
    expect(find.text(r'Profit $3.50'), findsOneWidget);
    await tester.tap(key('stock-invoice-print'));
    await tester.pumpAndSettle();
    expect(printed.single, contains('SOLD'));
    expect(printed.single.toLowerCase(), isNot(contains('profit')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('editing a sold invoice opens with what sold', (tester) async {
    StockInvoiceLine crates(int n, {int units = 0}) => StockInvoiceLine(
        productId: 'beer',
        name: 'Beer',
        units: n * 24 + units,
        packages: units == 0 && n > 0 ? {'crate': n} : const {},
        amount: n * 24.0);
    final list = [
      StockInvoice(
          id: 'sold-z',
          kind: StockInvoiceKind.sold,
          countId: 'z',
          saleId: 'x',
          createdAt: now,
          lines: [
            StockInvoiceLine(
                productId: 'beer', name: 'Beer', units: 125, amount: 125),
            line(10, before: 10),
          ]),
      StockInvoice(
          id: 'z',
          kind: StockInvoiceKind.inStore,
          createdAt: now,
          // Soap sold out.
          lines: [crates(2), line(0)]),
      StockInvoice(
          id: 'y',
          kind: StockInvoiceKind.inStore,
          createdAt: yesterday,
          lines: [crates(7, units: 5), line(10)]),
    ];
    service.nextPlan = StockCountPlan(
        lines: const [],
        saleItems: const [],
        soldLines: [line(7)],
        counts: const {},
        soldOut: const [],
        since: yesterday);
    String text(String k) =>
        tester.widget<TextField>(key(k)).controller!.text;

    await pump(tester, invoices: list, size: const Size(360, 700));
    await tester.tap(key('stock-invoice-sold-z'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-invoice-edit'));
    await tester.pumpAndSettle();
    expect(text('stock-qty-beer-pkg-crate'), '5');
    expect(text('stock-qty-beer-value'), '5');
    expect(text('stock-qty-soap-value'), '10');
    expect(find.text('There were 173, 48 left'), findsOneWidget);

    await tester.enterText(key('stock-qty-beer-pkg-crate'), '4');
    await tester.enterText(key('stock-qty-soap-value'), '7');
    await tester.pump();
    expect(find.text('There were 10, 3 left'), findsOneWidget);
    await tester.tap(key('stock-editor-save'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-count-confirm'));
    await tester.pumpAndSettle();
    expect(service.deleted, ['z']);
    final (kind, q) = service.saved.single;
    expect(kind, 'in_store');
    expect(q['beer']!.packages, {'crate': 3});
    expect(q['beer']!.singles, 0);
    expect(q['soap']!.singles, 3);
    expect(tester.takeException(), isNull);
  });

  testWidgets('editing a count shows 0 for a package product sold out',
      (tester) async {
    final list = [
      StockInvoice(
          id: 'z',
          kind: StockInvoiceKind.inStore,
          createdAt: now,
          lines: const [
            StockInvoiceLine(
                productId: 'beer', name: 'Beer', units: 0, amount: 0),
          ]),
    ];
    await pump(tester, invoices: list);
    await tester.tap(key('stock-invoice-z'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-invoice-edit'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<TextField>(key('stock-qty-beer-pkg-crate'))
            .controller!
            .text,
        '0');
    expect(find.text('1 product'), findsOneWidget);
  });

  testWidgets('a changed price can go on the newest sold invoice',
      (tester) async {
    final sale = Sale(
      id: 'x',
      items: [
        SaleItem(productId: 'soap', productName: 'Soap', quantity: 7, price: 2),
      ],
      total: 14,
      paymentMethod: kPaymentCash,
      employeeId: 'Alex',
    );
    await pump(tester, invoices: history, sales: [sale]);
    await tester.tap(key('stock-invoice-sold-b'));
    await tester.pumpAndSettle();
    expect(key('stock-invoice-reprice'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await pump(tester,
        invoices: history,
        sales: [sale],
        size: const Size(360, 640),
        products: [soap.copyWith(price: 1.5), beer]);
    await tester.tap(key('stock-invoice-sold-b'));
    await tester.pumpAndSettle();
    expect(find.text(r"At today's prices: $10.50"), findsOneWidget);
    await tester.tap(key('stock-invoice-reprice'));
    await tester.pumpAndSettle();
    expect(find.text(r'Soap: $2.00 → $1.50'), findsOneWidget);
    expect(find.textContaining(r'$14.00 → $10.50'), findsOneWidget);
    await tester.tap(key('stock-reprice-keep'));
    await tester.pumpAndSettle();
    expect(service.repriced, 0);
    await tester.tap(key('stock-invoice-reprice'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-reprice-confirm'));
    await tester.pumpAndSettle();
    expect(service.repriced, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('only the newest can be changed; deleting asks first',
      (tester) async {
    await pump(tester, invoices: history);
    await tester.tap(key('stock-invoice-c'));
    await tester.pumpAndSettle();
    expect(key('stock-invoice-edit'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(key('stock-invoice-b'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-invoice-delete'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Its Sold invoice'), findsOneWidget);
    expect(service.deleted, isEmpty);
    await tester.tap(key('stock-invoice-delete-confirm'));
    await tester.pumpAndSettle();
    expect(service.deleted, ['b']);
    expect(find.text('Yesterday'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('came in: type, see the total, save', (tester) async {
    await pump(tester);
    await tester.tap(key('stock-new-came-in'));
    await tester.pumpAndSettle();
    await tester.enterText(key('stock-qty-soap-value'), '5');
    await tester.enterText(key('stock-qty-beer-pkg-crate'), '2');
    await tester.pump();
    expect(find.text('2 products'), findsOneWidget);
    expect(find.text(r'$58.00'), findsOneWidget);
    await tester.tap(key('stock-editor-save'));
    await tester.pumpAndSettle();
    final (kind, q) = service.saved.single;
    expect(kind, 'came_in');
    expect(q['soap']!.singles, 5);
    expect(q['beer']!.packages, {'crate': 2});
    // Saved: the draft is gone.
    expect(
        (await SharedPreferences.getInstance())
            .getKeys()
            .where((k) => k.contains('draft')),
        isEmpty);
    expect(find.byType(StockInvoiceEditorPage), findsNothing);
  });

  testWidgets('a count shows what sold and what was left empty first',
      (tester) async {
    service.nextPlan = StockCountPlan(
        lines: const [],
        saleItems: const [],
        soldLines: [line(7)],
        counts: const {},
        soldOut: const ['Beer'],
        since: yesterday);
    await pump(tester, invoices: history);
    await tester.tap(key('stock-new-in-store'));
    await tester.pumpAndSettle();
    // The last count, to compare with.
    expect(find.text('Before 8'), findsOneWidget);
    await tester.enterText(key('stock-qty-soap-value'), '0');
    await tester.pump();
    await tester.tap(key('stock-editor-save'));
    await tester.pumpAndSettle();
    expect(find.text(r'Sold $14.00'), findsOneWidget);
    expect(find.textContaining('Left empty, so counted as all sold: Beer'),
        findsOneWidget);
    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(service.saved, isEmpty);
    await tester.tap(key('stock-editor-save'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-count-confirm'));
    await tester.pumpAndSettle();
    expect(service.saved.single.$2['soap']!.singles, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('leaving keeps what was typed; Clear empties it',
      (tester) async {
    await pump(tester);
    await tester.tap(key('stock-new-in-store'));
    await tester.pumpAndSettle();
    await tester.enterText(key('stock-qty-soap-value'), '12');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(key('stock-new-in-store'));
    await tester.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
    expect(find.text('1 product'), findsOneWidget);
    await tester.tap(key('stock-editor-clear'));
    await tester.pumpAndSettle();
    expect(find.text('12'), findsNothing);
    expect(find.text('0 products'), findsOneWidget);
    await tester.tap(key('stock-editor-save'));
    await tester.pump();
    expect(service.saved, isEmpty);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('search keeps what is typed in hidden rows', (tester) async {
    await pump(tester,
        home: const StockInvoiceEditorPage(kind: StockInvoiceKind.cameIn),
        size: const Size(360, 640),
        keyboard: 300);
    expect(tester.takeException(), isNull);
    await tester.enterText(key('stock-qty-soap-value'), '3');
    await tester.enterText(
        find.descendant(
            of: key('stock-editor-search'), matching: find.byType(TextField)),
        'beer');
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('Soap'), findsNothing);
    expect(find.text('Beer'), findsOneWidget);
    expect(find.text('1 product'), findsOneWidget);
    await tester.tap(key('stock-editor-save'));
    await tester.pumpAndSettle();
    expect(service.saved.single.$2.keys, ['soap']);
  });

  testWidgets('editing starts from the invoice and replaces it',
      (tester) async {
    await pump(tester, invoices: history.sublist(2));
    await tester.tap(key('stock-invoice-c'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-invoice-edit'));
    await tester.pumpAndSettle();
    expect(find.text('5'), findsOneWidget);
    await tester.enterText(key('stock-qty-soap-value'), '6');
    await tester.pump();
    await tester.tap(key('stock-editor-save'));
    await tester.pumpAndSettle();
    expect(service.deleted, ['c']);
    expect(service.saved.single.$2['soap']!.singles, 6);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a record-only list opens filled in, first in a long list',
      (tester) async {
    // Beer was deleted and added again: a new id, and a new crate id.
    final again = Product(
        id: 'beer2',
        name: 'Zebra Beer',
        price: 1,
        stock: 0,
        packages: [
          ProductPackage(
              id: 'new',
              name: 'Crate',
              unitsPerPackage: 24,
              packagePrice: 30),
        ]);
    final list = StockInvoice(
        id: 'l',
        kind: StockInvoiceKind.inStore,
        createdAt: now,
        lines: const [
          StockInvoiceLine(
              productId: 'list-beer1',
              name: 'ZEBRA BEER',
              units: 54,
              text: '2 Crate + 6',
              packages: {'old': 2},
              singles: 6,
              amount: 1),
          StockInvoiceLine(
              productId: 'list-gone', name: 'Old Soda', units: 3, amount: 1),
        ]);
    await pump(tester, invoices: [
      list
    ], products: [
      for (var i = 0; i < 100; i++)
        Product(id: 'p$i', name: 'Item $i', price: 1, stock: 0),
      again,
    ]);
    // Two crates at 30 and 6 at 1, plus the line of the product that is gone.
    expect(find.text(r'$67.00'), findsOneWidget);
    await tester.tap(key('stock-invoice-l'));
    await tester.pumpAndSettle();
    await tester.tap(key('stock-invoice-edit'));
    await tester.pumpAndSettle();
    String box(String k) =>
        tester.widget<TextField>(key(k)).controller!.text;
    expect(box('stock-qty-beer2-pkg-new'), '2');
    expect(box('stock-qty-beer2-value'), '6');
    expect(find.textContaining('Old Soda'), findsOneWidget);
    await tester.enterText(key('stock-qty-beer2-pkg-new'), '3');
    await tester.pump();
    await tester.tap(key('stock-editor-save'));
    await tester.pumpAndSettle();
    expect(service.deleted, isEmpty);
    expect(service.saved, isEmpty);
    final (id, q) = service.lists.single;
    expect(id, 'l');
    expect(q.keys, ['beer2']);
    expect(q['beer2']!.packages, {'new': 3});
    expect(q['beer2']!.singles, 6);
    expect(tester.takeException(), isNull);
  });

  testWidgets("the day's receipt lists what was sold, to share or print",
      (tester) async {
    Sale sale(String id, List<SaleItem> items) => Sale(
          id: id,
          items: items,
          total: items.fold(0.0, (s, i) => s + i.subtotal),
          paymentMethod: kPaymentCash,
          employeeId: 'till',
          createdAt: now,
        );
    final printed = <String>[];
    final printer = PrinterService()
      ..debugDocumentPrintOverride =
          (document) async => printed.add(document.toPlainText());
    addTearDown(() => printer.debugDocumentPrintOverride = null);
    await pump(tester, printer: printer, sales: [
      sale('a', [StockSheetSales.line(beer, sheetSinglePackage, 3)]),
      sale('b', [
        StockSheetSales.line(beer, beer.packages.single, 1),
        StockSheetSales.line(beer, sheetSinglePackage, 2),
      ]),
    ]);
    await tester.tap(key('stock-day-receipt'));
    await tester.pumpAndSettle();
    expect(find.byType(DayReceiptPage), findsOneWidget);
    expect(find.text('2. Beer (Single)'), findsOneWidget);
    expect(find.text(r'5 x $1.00'), findsOneWidget);
    expect(find.text('1. Beer (Crate)'), findsOneWidget);
    expect(find.text(r'$14.50'), findsOneWidget);
    await tester.tap(key('day-receipt-print'));
    await tester.pumpAndSettle();
    expect(printed.single, contains('DAY SALES'));
    expect(printed.single, contains(r'$29.00'));
    await tester.tap(find.byTooltip('Day before'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing sold'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('PIN preferences', () {
    Future<void> lock(List<String> keys, {bool hidden = false}) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'user_pin': '1234',
        'pin_is_set': true,
        'pin_preferences': jsonEncode({
          for (final k in keys) hidden ? PinState.visibleKey(k) : k: !hidden,
        }),
      });
      PinService.instance.resetForTest();
      await PinService.instance.load();
    }

    tearDown(() => PinService.instance.resetForTest());

    /// Taps [button] and says whether the PIN was asked; leaves it asked.
    Future<bool> asks(WidgetTester tester, String button) async {
      await tester.tap(key(button));
      await tester.pumpAndSettle();
      return find.byType(PinEntryPage).evaluate().isNotEmpty;
    }

    Future<void> cancel(WidgetTester tester) async {
      tester.state<NavigatorState>(find.byType(Navigator).first).pop(false);
      await tester.pumpAndSettle();
    }

    const buttons = {
      PinKeys.countStock: 'stock-new-in-store',
      PinKeys.receiveStock: 'stock-new-came-in',
      PinKeys.viewDaySales: 'stock-day-receipt',
    };
    for (final locked in buttons.keys) {
      testWidgets('$locked asks for itself alone, and cancel stops it',
          (tester) async {
        await lock([locked]);
        await pump(tester, invoices: history);
        for (final MapEntry(key: pinKey, value: button) in buttons.entries) {
          expect(await asks(tester, button), pinKey == locked,
              reason: button);
          if (pinKey == locked) {
            await cancel(tester);
            expect(find.byType(StockInvoiceEditorPage), findsNothing);
            expect(find.byType(DayReceiptPage), findsNothing);
          } else {
            await tester.pageBack();
            await tester.pumpAndSettle();
          }
        }
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('editing asks before the editor opens', (tester) async {
      await lock([PinKeys.editStockReceipt]);
      await pump(tester,
          invoices: history, home: const StockInvoicePage(invoiceId: 'b'));
      expect(await asks(tester, 'stock-invoice-edit'), isTrue);
      await cancel(tester);
      expect(find.byType(StockInvoiceEditorPage), findsNothing);

      // Deleting has its own switch.
      expect(await asks(tester, 'stock-invoice-delete'), isFalse);
      await tester.tap(key('stock-invoice-delete-confirm'));
      await tester.pumpAndSettle();
      expect(service.deleted, ['b']);
    });

    testWidgets('deleting asks, and cancel deletes nothing', (tester) async {
      await lock([PinKeys.deleteStockReceipt]);
      await pump(tester,
          invoices: history, home: const StockInvoicePage(invoiceId: 'b'));
      await tester.tap(key('stock-invoice-delete'));
      await tester.pumpAndSettle();
      expect(await asks(tester, 'stock-invoice-delete-confirm'), isTrue);
      await cancel(tester);
      expect(service.deleted, isEmpty);

      expect(await asks(tester, 'stock-invoice-edit'), isFalse);
      expect(find.byType(StockInvoiceEditorPage), findsOneWidget);
    });

    testWidgets('the way in asks, and disappears when hidden', (tester) async {
      final router = GoRouter(routes: [
        GoRoute(
          path: '/',
          builder: (_, __) => Scaffold(
            body: StockReceiptsEntry(
              child: Builder(
                builder: (context) => TextButton(
                  key: const ValueKey('way-in'),
                  onPressed: () => StockInvoiceAccess.open(context),
                  child: const Text('Stock receipts'),
                ),
              ),
            ),
          ),
        ),
        GoRoute(
            path: GatePaths.stockReceipts,
            builder: (_, __) => const Text('opened')),
      ]);
      addTearDown(router.dispose);
      await lock([PinKeys.viewStockReceipts]);
      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      await tester.pumpAndSettle();
      expect(await asks(tester, 'way-in'), isTrue);
      await cancel(tester);
      expect(find.text('opened'), findsNothing);

      await lock(const []);
      await tester.pumpAndSettle();
      expect(await asks(tester, 'way-in'), isFalse);
      expect(find.text('opened'), findsOneWidget);
      router.pop();

      await lock(
          PinFeatures.groupOf(PinKeys.viewStockReceipts).keys.toList(),
          hidden: true);
      await tester.pumpAndSettle();
      expect(key('way-in'), findsNothing);
    });
  });
}
