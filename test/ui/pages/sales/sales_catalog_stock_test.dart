import 'package:alex/models/product.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/ui/pages/sales/sales_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PinService.instance.resetForTest();
  });
  tearDown(() => PinService.instance.resetForTest());

  // 30 units in stock, but the sealed pack count was never typed in.
  final rice = Product(
    id: 'rice',
    name: 'Rice',
    price: 1,
    stock: 30,
    looseStock: 30,
    category: 'Food',
    packages: [
      ProductPackage(
        id: 'sack',
        name: 'Sack',
        unitsPerPackage: 12,
        packagePrice: 11,
      ),
    ],
    createdAt: DateTime(2020),
  );
  final tea = Product(
    id: 'tea',
    name: 'Tea',
    price: 2,
    stock: 7,
    looseStock: 7,
    category: 'Drinks',
    barcode: '600123',
    sku: 'TEA-GREEN',
    createdAt: DateTime(2020),
  );

  Future<void> pumpSales(WidgetTester tester,
      {List<Product>? products}) async {
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          productsProvider.overrideWith((ref) async => products ?? [rice, tea]),
        ],
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const SalesPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('pack cards show what the stock can make, not sealed packs',
      (tester) async {
    await pumpSales(tester);
    // 30 units make two 12-unit sacks; the Single card has all 30 units.
    expect(find.text('Stock: 2 pks'), findsOneWidget);
    expect(find.text('Stock: 0 pks'), findsNothing);
    expect(find.text('Stock: 30'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('catalog search matches SKU and barcode like Inventory',
      (tester) async {
    await pumpSales(tester);
    await tester.enterText(find.byType(TextField).first, 'tea-green');
    await tester.pumpAndSettle();
    expect(find.text('Tea'), findsWidgets);
    expect(find.textContaining('Rice'), findsNothing);

    await tester.enterText(find.byType(TextField).first, '600123');
    await tester.pumpAndSettle();
    expect(find.text('Tea'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('category chips skip blank names, like the catalog and form',
      (tester) async {
    final blank = Product(
      id: 'odd',
      name: 'Odd',
      price: 1,
      stock: 1,
      looseStock: 1,
      category: '   ',
      createdAt: DateTime(2020),
    );
    await pumpSales(tester, products: [rice, tea, blank]);
    final labels = [
      for (final chip in tester.widgetList<ChoiceChip>(find.byType(ChoiceChip)))
        ((chip.label as Text).data),
    ];
    expect(labels.first, 'All');
    expect(labels, containsAll(['Drinks', 'Food']));
    expect(labels.where((l) => l == null || l.trim().isEmpty), isEmpty);
    expect(tester.takeException(), isNull);
  });
}
