import 'package:alex/models/product.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/ui/pages/inventory/widgets/stock_adjust_dialogs.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Records stock calls instead of writing them.
class _RecordingNotifier extends ProductNotifier {
  _RecordingNotifier(Ref ref) : super(ref.read(productRepositoryProvider), ref);

  final calls = <String>[];
  final notes = <String?>[];

  @override
  Future<bool> applyStockChanges(
    Map<String, int> stockChanges, {
    String syncReason = 'product_stock_updated',
    String movementReason = 'stock_adjustment',
    String? referenceId,
    String? note,
    bool recordMovement = true,
    bool absorbInventoryDrift = true,
    Map<String, Map<String, int>> sealedPackages = const {},
    DateTime? effectiveAt,
  }) async {
    calls.add('delta $stockChanges $movementReason'
        '${sealedPackages.isEmpty ? '' : ' sealed $sealedPackages'}');
    notes.add(note);
    return true;
  }

  @override
  Future<bool> updateStock(String id, int newStock,
      {String reason = 'stock_set', String? note}) async {
    calls.add('set $id $newStock $reason');
    return true;
  }

  @override
  Future<bool> recordProductVariance(
    String productId, {
    required int countedStock,
    String reasonCode = 'count',
    String? referenceId,
    String? note,
    Map<String, int>? countedPackages,
    int? expectedStock,
    DateTime? effectiveAt,
  }) async {
    calls.add('count $productId $countedStock $reasonCode');
    return true;
  }
}

final _soap = Product(id: 'soap', name: 'Soap', price: 2, stock: 7);
final _drink = Product(
  id: 'drink',
  name: 'Drink',
  price: 1,
  stock: 10,
  looseStock: 10,
  packages: [
    ProductPackage(id: 'crate', name: 'Crate', unitsPerPackage: 24),
    ProductPackage(id: 'pack', name: 'Pack', unitsPerPackage: 6),
  ],
);
final _rice =
    Product(id: 'rice', name: 'Rice', price: 5, stock: 40, sku: 'GR-9');

/// The notifier is created lazily (on the first stock call), so tests read
/// it afterwards through this handle.
class _Handle {
  _Handle(this.container);
  final ProviderContainer container;
  _RecordingNotifier get _notifier =>
      container.read(productNotifierProvider.notifier) as _RecordingNotifier;
  List<String> get calls => _notifier.calls;
  List<String?> get notes => _notifier.notes;
}

Future<_Handle> _pump(
  WidgetTester tester,
  void Function(BuildContext context, WidgetRef ref) open,
) async {
  final container = ProviderContainer(overrides: [
    productNotifierProvider.overrideWith((ref) => _RecordingNotifier(ref)),
  ]);
  addTearDown(container.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: AppTheme.lightTheme,
      home: Consumer(
        builder: (context, ref, _) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => open(context, ref),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return _Handle(container);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PinService.instance.resetForTest();
  });

  testWidgets('Add records a delta restock, never an absolute target',
      (tester) async {
    final notifier = await _pump(
        tester, (context, ref) => showStockAdjustDialog(context, ref, _soap));

    expect(find.text('Current stock: 7'), findsOneWidget);
    await tester.enterText(
        find.byKey(const ValueKey('stock-adjust-value')), '5');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(notifier.calls, ['delta {soap: 5} restock']);
    expect(find.text('Added 5 units to Soap'), findsOneWidget);
  });

  testWidgets('Set records an absolute stock_set', (tester) async {
    final notifier = await _pump(
        tester,
        (context, ref) => showStockAdjustDialog(context, ref, _soap,
            initialMode: StockAdjustMode.set));

    await tester.enterText(
        find.byKey(const ValueKey('stock-adjust-value')), '12');
    await tester.tap(find.widgetWithText(FilledButton, 'Set'));
    await tester.pumpAndSettle();

    expect(notifier.calls, ['set soap 12 stock_set']);
  });

  testWidgets('an invalid quantity keeps the dialog open', (tester) async {
    final notifier = await _pump(
        tester, (context, ref) => showStockAdjustDialog(context, ref, _soap));

    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    expect(find.text('Enter how many units to add'), findsOneWidget);
    expect(notifier.calls, isEmpty);
  });

  testWidgets('Add takes whole packages and works out the units',
      (tester) async {
    final notifier = await _pump(
        tester, (context, ref) => showStockAdjustDialog(context, ref, _drink));

    await tester.enterText(
        find.byKey(const ValueKey('stock-adjust-pkg-crate')), '3');
    await tester.enterText(
        find.byKey(const ValueKey('stock-adjust-pkg-pack')), '2');
    // Packages come first: single units are one tap away.
    expect(find.byKey(const ValueKey('stock-adjust-value')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('stock-adjust-add-singles')));
    await tester.pump();
    await tester.enterText(
        find.byKey(const ValueKey('stock-adjust-value')), '5');
    await tester.pump();
    expect(find.text('Adds 89 units. New stock: 99'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    expect(notifier.calls, [
      'delta {drink: 89} restock sealed {drink: {crate: 3, pack: 2}}',
    ]);
    expect(notifier.notes.single,
        'Added 3 Crate, 2 Pack, 5 singles (89 units) from inventory');
    expect(find.text('Added 3 Crate, 2 Pack, 5 singles (89 units) to Drink'),
        findsOneWidget);
  });

  testWidgets('Set counts packages too', (tester) async {
    final notifier = await _pump(
        tester,
        (context, ref) => showStockAdjustDialog(context, ref, _drink,
            initialMode: StockAdjustMode.set));

    await tester.enterText(
        find.byKey(const ValueKey('stock-adjust-pkg-crate')), '2');
    await tester.tap(find.byKey(const ValueKey('stock-adjust-add-singles')));
    await tester.pump();
    await tester.enterText(
        find.byKey(const ValueKey('stock-adjust-value')), '1');
    await tester.pump();
    expect(find.text('New stock: 49 units'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Set'));
    await tester.pumpAndSettle();
    expect(notifier.calls, ['set drink 49 stock_set']);
  });

  testWidgets('variance can be counted in packages', (tester) async {
    final notifier = await _pump(
        tester,
        (context, ref) => showRecordVarianceDialog(context, ref,
            products: [_drink], initialProduct: _drink));

    await tester.enterText(
        find.byKey(const ValueKey('variance-pkg-crate')), '1');
    await tester.enterText(
        find.byKey(const ValueKey('variance-pkg-pack')), '1');
    await tester.tap(find.byKey(const ValueKey('variance-add-singles')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('variance-value')), '2');
    await tester.pump();
    expect(find.text('Counted: 32 units'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(notifier.calls, ['count drink 32 count']);
  });

  testWidgets('variance picks the product from a searchable list',
      (tester) async {
    final notifier = await _pump(
        tester,
        (context, ref) =>
            showRecordVarianceDialog(context, ref, products: [_soap, _rice]));

    await tester.tap(find.byKey(const ValueKey('variance-product')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'gr-9');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.widgetWithText(ListTile, 'Soap'), findsNothing);
    await tester.tap(find.widgetWithText(ListTile, 'Rice'));
    await tester.pumpAndSettle();

    expect(find.text('Expected stock: 40'), findsOneWidget);
    await tester.enterText(
        find.widgetWithText(TextField, 'Counted stock'), '38');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(notifier.calls, ['count rice 38 count']);
  });
}
