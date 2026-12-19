import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/providers/stock_sheet_provider.dart';
import 'package:alex/services/stock_sheet.dart';
import 'package:alex/ui/design_system/widgets/app_search_field.dart';
import 'package:alex/ui/pages/inventory/stock_sheet_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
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
      expect(find.text('Tap a product to record a delivery'), findsOneWidget);

      await tester.tap(find.text('Soap'));
      await tester.pump();
      expect(find.text('Delivery for Soap'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets("today's delivery can be edited", (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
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

    // Rice had no delivery today: nothing to edit.
    await tester.tap(find.text('Rice').last);
    await tester.pump();
    expect(find.widgetWithText(OutlinedButton, '+4'), findsNothing);

    await tester.tap(find.text('Soap'));
    await tester.pump();
    await tester.tap(find.widgetWithText(OutlinedButton, '+4'));
    await tester.pumpAndSettle();
    expect(find.text('Edit delivery'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Delivered today'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Edit delivery'), findsNothing);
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

  testWidgets('a product with packages counts and receives in packages',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final packed = StockSheet.build(
      products: [
        Product(
          id: 'p1',
          name: 'Drink',
          price: 1,
          stock: 30,
          looseStock: 6,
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
    await tester.pumpWidget(
      ProviderScope(
        overrides: [stockSheetProvider.overrideWith((ref) async => packed)],
        child: MaterialApp(
            theme: AppTheme.lightTheme, home: const StockSheetPage()),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Drink'));
    await tester.pump();
    expect(find.byKey(const ValueKey('stock-sheet-count')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('stock-sheet-add-delivery')));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('package-qty-pkg-crate')), '2');
    await tester.enterText(
        find.byKey(const ValueKey('package-qty-value')), '3');
    await tester.pump();
    expect(find.text('Adds 51 units. New stock: 81'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('stock-sheet-count')));
    await tester.pumpAndSettle();
    expect(find.text('Count Drink'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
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
    expect(find.byType(TextField).evaluate().length, lessThan(40));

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
