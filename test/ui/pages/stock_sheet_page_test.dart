import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/providers/stock_sheet_provider.dart';
import 'package:alex/services/stock_sheet.dart';
import 'package:alex/ui/design_system/widgets/app_search_field.dart';
import 'package:alex/ui/pages/inventory/stock_sheet_page.dart';
import 'package:alex/ui/pages/inventory/widgets/stock_entry_dialog.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/providers/inventory_movement_provider.dart';
import 'package:alex/providers/printer_provider.dart';
import 'package:alex/providers/sale_provider.dart';
import 'package:alex/services/printer_service.dart';
import 'package:alex/services/stock_sheet_sales.dart';
import 'package:alex/utils/money_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final now = DateTime.now();
  final sheet = StockSheet.build(
    products: [
      Product(
        id: 'p1',
        name: 'Soap',
        price: 2,
        stock: 30,
        createdAt: DateTime(2020),
      ),
      Product(
        id: 'p2',
        name: 'Rice',
        price: 5,
        stock: 0,
        createdAt: DateTime(2020),
      ),
    ],
    movements: [
      InventoryMovement(
        id: 'm1',
        productId: 'p1',
        productName: 'Soap',
        delta: 4,
        stockBefore: 26,
        stockAfter: 30,
        reason: stockSheetDeliveryReason,
        createdAt: now,
      ),
    ],
    now: now,
  );

  for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
    testWidgets('renders the sheet (${theme.brightness.name})', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            stockSheetProvider.overrideWith((ref) async => sheet),
          ],
          child: MaterialApp(theme: theme, home: const StockSheetPage()),
        ),
      );
      await tester.pump();

      expect(find.text('Daily Stock Sheet'), findsOneWidget);
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Soap'), findsOneWidget);
      expect(find.text('+4'), findsOneWidget);
      expect(find.text('Tap a product to count, sell or add stock'),
          findsOneWidget);

      await tester.tap(find.text('Soap'));
      await tester.pump();
      expect(find.byKey(const ValueKey('stock-sheet-sell')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets("today's entries open to edit or undo", (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          stockSheetProvider.overrideWith((ref) async => sheet),
          inventoryMovementsProvider.overrideWith((ref) async => [
                InventoryMovement(
                  id: 'm1',
                  productId: 'p1',
                  productName: 'Soap',
                  delta: 4,
                  stockBefore: 26,
                  stockAfter: 30,
                  reason: stockSheetDeliveryReason,
                  createdAt: now,
                ),
              ]),
          salesProvider.overrideWith((ref) async => <Sale>[]),
        ],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();

    // Rice had nothing today.
    await tester.tap(find.text('Rice').last);
    await tester.pump();
    expect(find.byKey(const ValueKey('stock-sheet-history')), findsNothing);

    await tester.tap(find.text('Soap'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('stock-sheet-history')));
    await tester.pumpAndSettle();
    expect(find.text('Delivery +4'), findsOneWidget);
    expect(find.byKey(const ValueKey('sheet-entry-undo-0')), findsOneWidget);

    // Edit opens the delivery as it was typed, against the stock before.
    await tester.tap(find.byKey(const ValueKey('sheet-entry-edit-0')));
    await tester.pumpAndSettle();
    expect(find.text('Edit Soap'), findsOneWidget);
    expect(find.text('In stock 26'), findsOneWidget);
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('stock-entry-value')))
            .controller!
            .text,
        '4');
    expect(find.byKey(const ValueKey('stock-entry-mode')), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Edit Soap'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an earlier day is picked, then counted, sold or delivered',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final yesterday = DateTime(now.year, now.month, now.day - 1, 12);
    // Soap: 4 delivered today, and 6 recorded today for yesterday.
    final movements = [
      InventoryMovement(
        id: 'm1',
        productId: 'p1',
        productName: 'Soap',
        delta: 4,
        stockBefore: 26,
        stockAfter: 30,
        reason: stockSheetDeliveryReason,
        createdAt: now,
      ),
      InventoryMovement(
        id: 'm2',
        productId: 'p1',
        productName: 'Soap',
        delta: 6,
        stockBefore: 30,
        stockAfter: 36,
        reason: stockSheetDeliveryReason,
        createdAt: now,
        effectiveAt: yesterday,
      ),
    ];
    final soap = Product(
      id: 'p1',
      name: 'Soap',
      price: 2,
      stock: 36,
      createdAt: DateTime(2020),
    );
    final built = StockSheet.build(
      products: [soap],
      movements: movements,
      now: now,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          stockSheetProvider.overrideWith((ref) async => built),
          inventoryMovementsProvider.overrideWith((ref) async => movements),
          salesProvider.overrideWith((ref) async => <Sale>[]),
        ],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();

    // Yesterday ended on 32, with the 6 it got; today 36.
    final cell = find.byKey(const ValueKey('day|p1|5'));
    expect(
        find.descendant(of: cell, matching: find.text('32')), findsOneWidget);
    expect(
        find.descendant(of: cell, matching: find.text('+6')), findsOneWidget);

    // The first tap picks the product and the day.
    await tester.tap(cell);
    await tester.pump();
    final day = DateFormat('MMM d').format(yesterday);
    expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('stock-sheet-bar-stock')))
            .data,
        '$day: 32');
    // Its entries are yesterday's: the delivery, not today's.
    await tester.tap(find.byKey(const ValueKey('stock-sheet-history')));
    await tester.pumpAndSettle();
    expect(find.text('Delivery +6'), findsOneWidget);
    expect(find.text('Delivery +4'), findsNothing);
    expect(find.text('Soap · ${DateFormat('EEE, MMM d').format(yesterday)}'),
        findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // Sold starts from what was there at the end of that day.
    await tester.tap(find.byKey(const ValueKey('stock-sheet-sell')));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('stock-entry-in-stock')))
            .data,
        '${DateFormat('EEE, MMM d').format(yesterday)}: 32');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // A second tap on the picked day opens its count.
    await tester.tap(cell);
    await tester.pumpAndSettle();
    final modes = tester.widget<SegmentedButton<StockEntryMode>>(
        find.byKey(const ValueKey('stock-entry-mode')));
    expect(modes.selected, {StockEntryMode.count});
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('stock-entry-value')))
            .controller!
            .text,
        '32');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Today's cell goes back to today.
    await tester.tap(find.byKey(const ValueKey('today|p1')));
    await tester.pump();
    expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('stock-sheet-bar-stock')))
            .data,
        '36');
    expect(find.text('Today 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search filters the products', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [stockSheetProvider.overrideWith((ref) async => sheet)],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField).first, 'ric');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Rice'), findsWidgets);
    expect(find.text('Soap'), findsNothing);

    await tester.enterText(find.byType(TextField).first, 'zzz');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('No products match "zzz".'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the search keeps focus when the keyboard opens', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [stockSheetProvider.overrideWith((ref) async => sheet)],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();
    expect(find.text('Sold today'), findsOneWidget);

    final search = find.descendant(
      of: find.byType(AppSearchField),
      matching: find.byType(EditableText),
    );
    await tester.tap(find.byType(AppSearchField));
    await tester.pump();
    // The keyboard comes up: the figures line makes room for it.
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    expect(find.text('Sold today'), findsNothing);
    expect(tester.widget<EditableText>(search).focusNode.hasFocus, isTrue);

    await tester.enterText(search, 'soap');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Rice'), findsNothing);
    expect(find.text('Soap'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('"Low or out" shows only the products to reorder',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [stockSheetProvider.overrideWith((ref) async => sheet)],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('stock-sheet-low-only')));
    await tester.pump();
    expect(find.text('Rice'), findsOneWidget);
    expect(find.text('Soap'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('stock-sheet-low-only')));
    await tester.pump();
    expect(find.text('Soap'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('huge counts are shortened to fit their cell', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final huge = StockSheet.build(
      products: [
        Product(
          id: 'p1',
          name: 'Tissue',
          price: 1,
          stock: 11111111,
          createdAt: DateTime(2020),
        ),
      ],
      // A movement a few days back makes the earlier days known.
      movements: [
        InventoryMovement(
          id: 'm1',
          productId: 'p1',
          productName: 'Tissue',
          delta: 1,
          stockBefore: 11111110,
          stockAfter: 11111111,
          reason: stockSheetDeliveryReason,
          createdAt: now.subtract(const Duration(days: 3)),
        ),
      ],
      now: now,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [stockSheetProvider.overrideWith((ref) async => huge)],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();
    expect(find.text('11.1M'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  StockSheet packedSheet({int loose = 6}) => StockSheet.build(
        products: [
          Product(
            id: 'p1',
            name: 'Drink',
            price: 1,
            costPrice: 0.5,
            stock: 24 + loose,
            looseStock: loose,
            packages: [
              ProductPackage(
                  id: 'crate',
                  name: 'Crate',
                  unitsPerPackage: 24,
                  packageCount: 1),
            ],
            createdAt: DateTime(2020),
          ),
        ],
        movements: const [],
        now: now,
      );

  Future<void> pumpPacked(WidgetTester tester, {int loose = 6}) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    MoneyFormat.current = MoneyFormat.defaults;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          stockSheetProvider
              .overrideWith((ref) async => packedSheet(loose: loose)),
        ],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();
  }

  String textOf(WidgetTester tester, String key) {
    final texts = find.descendant(
        of: find.byKey(ValueKey(key)), matching: find.byType(Text));
    return tester.widgetList<Text>(texts).map((t) => t.data ?? '').join(' ');
  }

  testWidgets('packages are rows of their own under the product',
      (tester) async {
    await pumpPacked(tester);
    expect(find.text('Drink'), findsOneWidget);
    // Folded until the product is picked.
    expect(find.byKey(const ValueKey('today|p1|crate')), findsNothing);
    await tester.tap(find.text('Drink'));
    await tester.pump();
    expect(find.text('Crate (24)'), findsOneWidget);
    expect(find.text('Single'), findsOneWidget);
    expect(textOf(tester, 'today|p1|crate'), '1');
    expect(textOf(tester, 'today|p1|__single__'), '6');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a product with packages is counted in its packages',
      (tester) async {
    await pumpPacked(tester);
    // 30 units = 1 Crate + 6: the row shows the crate, named under it.
    expect(textOf(tester, 'today|p1'), '1');
    expect(find.text('Crate (24)'), findsOneWidget);
    await tester.tap(find.text('Drink'));
    await tester.pump();
    expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('stock-sheet-bar-stock')))
            .data,
        '1 Crate + 6');
    // Picked: the package lines name it.
    expect(find.text('Crate (24)'), findsOneWidget);
    expect(textOf(tester, 'today|p1|crate'), '1');
    expect(textOf(tester, 'today|p1|__single__'), '6');
    expect(tester.takeException(), isNull);
  });

  testWidgets('loose units that fill a crate count as a crate', (tester) async {
    // 1 crate sealed and 30 loose: 2 crates and 6 singles.
    await pumpPacked(tester, loose: 30);
    expect(textOf(tester, 'today|p1'), '2');
    await tester.tap(find.text('Drink'));
    await tester.pump();
    expect(textOf(tester, 'today|p1|crate'), '2');
    expect(textOf(tester, 'today|p1|__single__'), '6');
    await tester.tap(find.byKey(const ValueKey('today|p1')));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<TextField>(
                find.byKey(const ValueKey('stock-entry-pkg-crate')))
            .controller!
            .text,
        '2');
    expect(find.text('Matches stock'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('no loose units: no Single row, no single box', (tester) async {
    await pumpPacked(tester, loose: 0);
    await tester.tap(find.text('Drink'));
    await tester.pump();
    expect(find.text('Crate (24)'), findsOneWidget);
    expect(find.text('Single'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('today|p1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stock-entry-pkg-crate')), findsOneWidget);
    expect(find.byKey(const ValueKey('stock-entry-value')), findsNothing);
    expect(
        find.byKey(const ValueKey('stock-entry-add-singles')), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a count shows what was sold, its amount and profit',
      (tester) async {
    await pumpPacked(tester);
    // The first tap only picks the product; its today cell then counts.
    await tester.tap(find.byKey(const ValueKey('today|p1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stock-entry-save')), findsNothing);
    expect(find.byKey(const ValueKey('stock-sheet-sell')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('today|p1')));
    await tester.pumpAndSettle();

    // The boxes start from what should be on the shelf.
    final crate = find.byKey(const ValueKey('stock-entry-pkg-crate'));
    expect(tester.widget<TextField>(crate).controller!.text, '1');
    expect(find.text('Matches stock'), findsOneWidget);

    await tester.enterText(crate, '0');
    await tester.pump();
    // The sums are in crates: 1 Crate + 6 counted as 6 singles.
    expect(textOf(tester, 'stock-entry-sold-units'),
        '(1 Crate + 6) − 6 single 1 Crate sold');
    expect(textOf(tester, 'stock-entry-amount'), contains(r'$24.00'));
    expect(textOf(tester, 'stock-entry-profit'), contains(r'$12.00'));

    // Lost instead of sold: no money.
    await tester.tap(find.byKey(const ValueKey('stock-entry-as-lost')));
    await tester.pump();
    expect(find.byKey(const ValueKey('stock-entry-amount')), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('sold shows what is left; delivery the new stock',
      (tester) async {
    await pumpPacked(tester);
    await tester.tap(find.text('Drink'));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('stock-sheet-sell')));
    await tester.pumpAndSettle();
    // Sold opens on Sold, with the packages first.
    final modes = tester.widget<SegmentedButton<StockEntryMode>>(
        find.byKey(const ValueKey('stock-entry-mode')));
    expect(modes.selected, {StockEntryMode.sold});
    expect(find.byKey(const ValueKey('stock-entry-pkg-crate')), findsOneWidget);
    expect(find.byKey(const ValueKey('stock-entry-value')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('stock-entry-add-singles')));
    await tester.pump();
    await tester.enterText(
        find.byKey(const ValueKey('stock-entry-value')), '4');
    await tester.pump();
    expect(textOf(tester, 'stock-entry-left'),
        '(1 Crate + 6) − 4 single 1 Crate + 2 left');
    expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('stock-entry-in-stock')))
            .data,
        'In stock 1 Crate + 6');
    expect(textOf(tester, 'stock-entry-amount'), contains(r'$4.00'));

    // More than in stock cannot be saved.
    await tester.enterText(
        find.byKey(const ValueKey('stock-entry-value')), '31');
    await tester.pump();
    expect(
        tester
            .widget<FilledButton>(
                find.byKey(const ValueKey('stock-entry-save')))
            .onPressed,
        isNull);

    await tester.tap(find.byKey(const ValueKey('stock-entry-delivery')));
    await tester.pump();
    await tester.enterText(
        find.byKey(const ValueKey('stock-entry-pkg-crate')), '2');
    await tester.tap(find.byKey(const ValueKey('stock-entry-add-singles')));
    await tester.pump();
    await tester.enterText(
        find.byKey(const ValueKey('stock-entry-value')), '3');
    await tester.pump();
    expect(find.text('Delivered: 2 Crate + 3 (51 units)'), findsOneWidget);
    expect(textOf(tester, 'stock-entry-new-stock'),
        '(1 Crate + 6) + (2 Crate + 3) 3 Crate + 9 in stock');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets("the day's receipt lists what was sold, to share or print",
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    MoneyFormat.current = MoneyFormat.defaults;
    final drink = packedSheet().rows.single.product;
    Sale sale(String id, List<SaleItem> items) => Sale(
          id: id,
          items: items,
          total: items.fold(0.0, (s, i) => s + i.subtotal),
          paymentMethod: kPaymentCash,
          employeeId: 'till',
          createdAt: now,
        );
    final printed = <String>[];
    final printer = PrinterService();
    printer.debugDocumentPrintOverride =
        (document) async => printed.add(document.toPlainText());
    addTearDown(() => printer.debugDocumentPrintOverride = null);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          stockSheetProvider.overrideWith((ref) async => packedSheet()),
          salesProvider.overrideWith((ref) async => [
                sale('a', [
                  StockSheetSales.line(drink, sheetSinglePackage, 3),
                ]),
                sale('b', [
                  StockSheetSales.line(drink, drink.packages.single, 1),
                  StockSheetSales.line(drink, sheetSinglePackage, 2),
                ]),
              ]),
          printerServiceProvider.overrideWithValue(printer),
        ],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('stock-sheet-day-receipt')));
    await tester.pumpAndSettle();
    expect(find.text('2. Drink (Single)'), findsOneWidget);
    expect(find.text(r'5 x $1.00'), findsOneWidget);
    expect(find.text('1. Drink (Crate)'), findsOneWidget);
    expect(textOf(tester, 'day-receipt-total'), contains(r'$29.00'));
    expect(textOf(tester, 'day-receipt-profit'), contains(r'$14.50'));

    await tester.tap(find.byKey(const ValueKey('day-receipt-print')));
    await tester.pumpAndSettle();
    expect(printed.single, contains('DAY SALES'));
    expect(printed.single, contains(r'$29.00'));

    // The day before had no sales.
    await tester.tap(find.byTooltip('Day before'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing sold'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('a long sheet builds only the visible rows, scrolled together',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final big = StockSheet.build(
      products: [
        for (var i = 0; i < 300; i++)
          Product(
            id: 'p$i',
            name: 'Item ${i.toString().padLeft(3, '0')}',
            price: 1,
            stock: 50,
            createdAt: DateTime(2020),
          ),
      ],
      movements: const [],
      now: now,
      dayCount: 30,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [stockSheetProvider.overrideWith((ref) async => big)],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();

    expect(find.text('Item 000'), findsOneWidget);
    expect(find.text('Item 299'), findsNothing);
    // Far fewer today cells than products are built.
    final todayCells = find.byWidgetPredicate((w) =>
        w.key is ValueKey<String> &&
        (w.key as ValueKey<String>).value.startsWith('today|'));
    expect(todayCells.evaluate().length, lessThan(40));

    final lists = find
        .byType(Scrollable)
        .evaluate()
        .map((e) => (e.widget as Scrollable).controller)
        .whereType<ScrollController>()
        .where((c) => c.hasClients && c.position.axis == Axis.vertical)
        .toList();
    expect(lists, hasLength(2));

    await tester.drag(find.text('Item 003'), const Offset(0, -2000));
    await tester.pump();
    expect(find.text('Item 000'), findsNothing);
    expect(lists[0].offset, greaterThan(0));
    expect(lists[0].offset, lists[1].offset);
    expect(tester.takeException(), isNull);
  });

  group('small phone', () {
    final many = StockSheet.build(
      products: [
        for (var i = 0; i < 40; i++)
          Product(
            id: 'p$i',
            name: 'Item ${i.toString().padLeft(2, '0')}',
            price: 1,
            // A few low ones so the low-stock notice is shown too.
            stock: i < 3 ? 2 : 50,
            createdAt: DateTime(2020),
          ),
      ],
      movements: const [],
      now: now,
    );

    Future<void> pumpAt(WidgetTester tester, {double keyboard = 0}) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [stockSheetProvider.overrideWith((ref) async => many)],
          child: MaterialApp(
              theme: AppTheme.lightTheme, home: const StockSheetPage()),
        ),
      );
      await tester.pump();
    }

    testWidgets('360x640 shows the header and several rows', (tester) async {
      await pumpAt(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Sold today'), findsOneWidget);
      expect(find.text('Item 00'), findsOneWidget);
      expect(find.text('Item 02'), findsOneWidget);
    });

    testWidgets('with the keyboard open the header collapses to the search',
        (tester) async {
      await pumpAt(tester, keyboard: 300);
      expect(tester.takeException(), isNull);
      expect(find.text('Sold today'), findsNothing);
      expect(find.byType(AppSearchField), findsOneWidget);

      // A today cell is laid out above the keyboard, so the one being
      // edited can be seen.
      const visibleBottom = 640.0 - 300;
      final cell = find.byKey(const ValueKey('today|p0'));
      expect(cell, findsOneWidget);
      final rect = tester.getRect(cell);
      expect(rect.height, greaterThan(0));
      expect(rect.bottom, lessThanOrEqualTo(visibleBottom));

      // Scrolling still brings later rows above the keyboard.
      await tester.drag(find.text('Item 00'), const Offset(0, -300));
      await tester.pump();
      expect(tester.takeException(), isNull);
      final later = find.byWidgetPredicate((w) =>
          w.key is ValueKey<String> &&
          (w.key as ValueKey<String>).value.startsWith('today|') &&
          w.key != const ValueKey('today|p0'));
      expect(later, findsWidgets);
    });
  });
}
