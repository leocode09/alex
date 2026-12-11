import 'package:alex/models/product.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/ui/pages/products/product_catalog_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final products = [
    Product(
        id: 'rice',
        name: 'Rice',
        price: 5,
        costPrice: 6,
        stock: 10,
        sku: 'GR-1',
        category: 'Food'),
    Product(id: 'soap', name: 'Soap', price: 2, stock: 3, category: 'Home'),
  ];

  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets('search survives leaving and coming back, and matches SKU',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final container = ProviderContainer(overrides: [
      productsProvider.overrideWith((ref) async => products),
    ]);
    addTearDown(container.dispose);

    Future<void> mount() async {
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const ProductCatalogPage(),
        ),
      ));
      await tester.pump();
      await tester.pump();
    }

    await mount();
    expect(find.text('Rice'), findsOneWidget);
    expect(find.text('Soap'), findsOneWidget);
    // A loss shows as a minus margin, never "+$-1.00".
    expect(find.text('−\$1.00'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'gr-1');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text('Rice'), findsOneWidget);
    expect(find.text('Soap'), findsNothing);

    // Leave the tab (the page is disposed) and come back.
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: SizedBox.shrink()),
    ));
    await mount();
    expect(find.widgetWithText(TextField, 'gr-1'), findsOneWidget);
    expect(find.text('Soap'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('category chips filter the list', (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
      overrides: [productsProvider.overrideWith((ref) async => products)],
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        home: const ProductCatalogPage(),
      ),
    ));
    await tester.pump();
    await tester.pump();

    await tester.tap(find.widgetWithText(ChoiceChip, 'Home'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Soap'), findsOneWidget);
    expect(find.text('Rice'), findsNothing);

    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Rice'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
