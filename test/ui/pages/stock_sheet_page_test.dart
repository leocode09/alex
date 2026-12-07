import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/providers/stock_sheet_provider.dart';
import 'package:alex/services/stock_sheet.dart';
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
}
