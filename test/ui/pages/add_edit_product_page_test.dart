import 'package:alex/models/category.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/stock_invoice.dart';
import 'package:alex/providers/category_provider.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/providers/stock_invoice_provider.dart';
import 'package:alex/repositories/category_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/services/stock_invoice_service.dart';
import 'package:alex/ui/pages/products/add_edit_product_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Reads the real (seeded) catalog but records saves instead of writing
/// them: storage writes started on the widget test's fake clock would
/// outlive the test. The repository's own save path (bucket refit,
/// keepStock) is covered by product_buckets_test.dart.
class _RecordingProductRepository extends ProductRepository {
  _RecordingProductRepository({this.fail = false, this.loadAs});

  /// Saves fail, as when storage is full.
  final bool fail;

  /// When set, the form loads this instead of the stored product (for data
  /// the store itself would already have repaired).
  final Product? loadAs;
  Product? saved;
  bool? keptStock;

  @override
  Future<Product?> getProductById(String id) async =>
      loadAs ?? await super.getProductById(id);

  @override
  Future<int> updateProduct(Product product, {bool keepStock = false}) async {
    if (fail) return 0;
    saved = product;
    keptStock = keepStock;
    return 1;
  }
}

/// A last Sold receipt that sold the soap at the price before the edit.
class _RepricingService extends StockInvoiceService {
  _RepricingService() : super(syncTrigger: (_) {});

  final List<(double, double)> asked = [];
  int repriced = 0;

  @override
  Future<StockRepricing?> findRepricing(
      {({Product before, Product after})? edited}) async {
    asked.add((edited!.before.price, edited.after.price));
    if (edited.before.price == edited.after.price) return null;
    final sale = Sale(
        id: 's',
        items: const [],
        total: 0,
        paymentMethod: kPaymentCash,
        employeeId: 'Alex');
    return StockRepricing(
        invoice: StockInvoice(
            id: 'i',
            kind: StockInvoiceKind.sold,
            lines: const [],
            createdAt: DateTime(2026)),
        sale: sale,
        items: const [],
        lines: const [],
        changes: const []);
  }

  @override
  Future<StockInvoice> repriceSold(
      {({Product before, Product after})? edited}) async {
    repriced++;
    return StockInvoice(
        id: 'made',
        kind: StockInvoiceKind.sold,
        lines: const [],
        createdAt: DateTime(2026));
  }
}

/// Never finishes loading, like a slow first read of the categories blob.
class _StuckCategoriesNotifier extends CategoriesNotifier {
  _StuckCategoriesNotifier(super.ref);

  @override
  Future<void> loadCategories() async {}
}

final _soap = Product(
  id: 'soap',
  name: 'Soap',
  price: 2.5,
  costPrice: 1.5,
  stock: 30,
  looseStock: 30,
  sku: 'SKU-SOAP',
  description: 'Lavender bar',
  category: 'Household',
  createdAt: DateTime(2025, 3, 4),
);

GoRouter _router() => GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (context, _) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => context.push('/edit'),
                child: const Text('Open form'),
              ),
            ),
          ),
        ),
        GoRoute(
          path: '/edit',
          builder: (_, __) => const AddEditProductPage(productId: 'soap'),
        ),
      ],
    );

Future<ProviderContainer> _openForm(
  WidgetTester tester,
  _RecordingProductRepository repo, {
  bool categoriesStuck = false,
  StockInvoiceService? receipts,
}) async {
  // Storage work runs for real (outside the test's fake clock).
  await tester.runAsync(() async {
    await CategoryRepository().replaceAllCategories(const []);
    final products = ProductRepository();
    await products.replaceAllProducts(const []);
    await products.insertProduct(_soap);
  });
  await tester.binding.setSurfaceSize(const Size(500, 1400));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final container = ProviderContainer(
    overrides: [
      productRepositoryProvider.overrideWithValue(repo),
      if (receipts != null)
        stockInvoiceServiceProvider.overrideWithValue(receipts),
      if (categoriesStuck)
        categoriesListProvider
            .overrideWith((ref) => _StuckCategoriesNotifier(ref)),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        theme: AppTheme.lightTheme,
        routerConfig: _router(),
      ),
    ),
  );
  await tester.tap(find.text('Open form'));
  await tester.pumpAndSettle();
  expect(find.text('Edit Product'), findsOneWidget);
  return container;
}

/// Taps Save and lets the storage writes (real async) finish.
Future<void> _save(WidgetTester tester) async {
  await tester.tap(find.text('Save'));
  for (var i = 0; i < 5; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pumpAndSettle();
}

int _buckets(Product p) =>
    p.looseStock +
    p.packages.fold<int>(0, (s, k) => s + k.packageCount * k.unitsPerPackage);

String _stockField(WidgetTester tester) => tester
    .widget<TextFormField>(
        find.widgetWithText(TextFormField, 'Total units in stock'))
    .controller!
    .text;

/// Soap with a 6-pack and a 12-pack.
Product _packed({
  required int stock,
  required int sixes,
  required int twelves,
  required int loose,
}) =>
    _soap.copyWith(
      stock: stock,
      looseStock: loose,
      packages: [
        ProductPackage(
            id: 'six', name: 'Six', unitsPerPackage: 6, packageCount: sixes),
        ProductPackage(
            id: 'twelve',
            name: 'Twelve',
            unitsPerPackage: 12,
            packageCount: twelves),
      ],
    );

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PinService.instance.resetForTest();
  });
  tearDown(() => PinService.instance.resetForTest());

  testWidgets('a new price goes on the last Sold receipt without asking',
      (tester) async {
    final receipts = _RepricingService();
    await _openForm(tester, _RecordingProductRepository(), receipts: receipts);
    await tester.enterText(find.widgetWithText(TextFormField, '2.5'), '2.25');
    await _save(tester);
    expect(receipts.asked, [(2.5, 2.25)]);
    expect(receipts.repriced, 1);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Open form'), findsOneWidget);
    expect(find.text('Product and Sold receipt updated'), findsOneWidget);
  });

  testWidgets('saving an edit keeps SKU, description and creation date',
      (tester) async {
    final repo = _RecordingProductRepository();
    await _openForm(tester, repo);

    await tester.enterText(
        find.widgetWithText(TextFormField, 'Product Name'), 'Lavender Soap');
    await _save(tester);

    // Saved, so the form closed.
    expect(find.text('Open form'), findsOneWidget);
    final saved = repo.saved!;
    // The stock field was not touched: the stored stock is kept.
    expect(repo.keptStock, isTrue);
    expect(saved.name, 'Lavender Soap');
    expect(saved.sku, 'SKU-SOAP');
    expect(saved.description, 'Lavender bar');
    expect(saved.createdAt, DateTime(2025, 3, 4));
    expect(saved.category, 'Household');
    expect(saved.stock, 30);
  });

  testWidgets(
      'package counts that do not add up (older app) never become stock '
      'when a package is edited', (tester) async {
    // The old form saved total ~/ units in every package: 24 units as four
    // 6-packs plus two 12-packs (48) and no loose units.
    final repo = _RecordingProductRepository(
      loadAs: _packed(stock: 24, sixes: 4, twelves: 2, loose: 0),
    );
    await _openForm(tester, repo);
    expect(_stockField(tester), '24');

    // Edit only the 12-pack's price.
    await tester.tap(find.text('Twelve').first);
    await tester.pumpAndSettle();
    await tester.enterText(
        find.widgetWithText(TextField, 'Selling price (optional)'), '20');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(_stockField(tester), '24');

    await _save(tester);
    final saved = repo.saved!;
    expect(repo.keptStock, isTrue);
    expect(saved.stock, 24);
    expect(_buckets(saved), 24);
    expect(saved.packages.last.packagePrice, 20);
  });

  testWidgets('removing a package size keeps the stock as loose units',
      (tester) async {
    final repo = _RecordingProductRepository(
      loadAs: _packed(stock: 30, sixes: 1, twelves: 2, loose: 0),
    );
    await _openForm(tester, repo);

    final sixTile =
        find.ancestor(of: find.text('Six'), matching: find.byType(InkWell));
    await tester.tap(find.descendant(
        of: sixTile.first, matching: find.byTooltip('Remove')));
    await tester.pumpAndSettle();
    expect(_stockField(tester), '30');

    await _save(tester);
    final saved = repo.saved!;
    expect(repo.keptStock, isTrue);
    expect(saved.packages.map((p) => p.id), ['twelve']);
    expect(saved.looseStock, 6);
    expect(_buckets(saved), 30);
  });

  testWidgets('a typed stock is kept when a counted package is added',
      (tester) async {
    final repo = _RecordingProductRepository();
    await _openForm(tester, repo);

    await tester.enterText(
        find.widgetWithText(TextFormField, 'Total units in stock'), '40');
    await tester.pump();
    await tester.tap(find.text('Add package'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.widgetWithText(TextField, 'Package name (e.g. 1/4 pack, Half pack)'),
        'Crate');
    await tester.enterText(
        find.widgetWithText(TextField, 'Units per package'), '12');
    await tester.enterText(
        find.widgetWithText(TextField, 'Number of packages (optional)'), '2');
    await tester.tap(find.widgetWithText(ElevatedButton, 'Add'));
    await tester.pumpAndSettle();

    // The 40 typed units stay loose; the two crates count on top.
    expect(_stockField(tester), '64');
    await _save(tester);
    final saved = repo.saved!;
    expect(saved.stock, 64);
    expect(saved.looseStock, 40);
    expect(_buckets(saved), 64);
  });

  testWidgets('a failed save shows an error and keeps the form open',
      (tester) async {
    final repo = _RecordingProductRepository(fail: true);
    await _openForm(tester, repo);

    await tester.enterText(
        find.widgetWithText(TextFormField, 'Product Name'), 'Renamed');
    await _save(tester);

    expect(find.text('The product could not be saved. Try again.'),
        findsOneWidget);
    expect(find.text('Edit Product'), findsOneWidget);
    expect(find.text('Open form'), findsNothing);
    expect(repo.saved, isNull);
  });

  testWidgets('a category added on the Categories page is in the dropdown',
      (tester) async {
    final repo = _RecordingProductRepository();
    final container = await _openForm(tester, repo);

    final added = await tester.runAsync(() => container
        .read(categoriesListProvider.notifier)
        .addCategory(Category(id: 'cat_tools', name: 'Tools')));
    expect(added, isTrue);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Household'));
    await tester.pumpAndSettle();
    expect(find.text('Tools'), findsWidgets);
    expect(find.text('New category…'), findsWidgets);
    await tester.tap(find.text('Tools').last);
    await tester.pumpAndSettle();

    await _save(tester);
    expect(repo.saved!.category, 'Tools');
  });

  testWidgets(
      '"New category…" picks a stored category of that name even before '
      'the list has loaded', (tester) async {
    final repo = _RecordingProductRepository();
    await _openForm(tester, repo, categoriesStuck: true);
    await tester.runAsync(() => CategoryRepository()
        .insertCategory(Category(id: 'cat_tools', name: 'Tools')));

    await tester.tap(find.text('Household'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New category…').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'tools');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();

    final stored =
        await tester.runAsync(() => CategoryRepository().getAllCategories());
    expect(stored!.map((c) => c.name), ['Tools']);
    await _save(tester);
    expect(repo.saved!.category, 'Tools');
  });

  // Last: it writes a category on the fake clock.
  testWidgets('"New category…" creates the category and selects it',
      (tester) async {
    final repo = _RecordingProductRepository();
    final container = await _openForm(tester, repo);

    await tester.tap(find.text('Household'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New category…').last);
    await tester.pumpAndSettle();
    expect(find.text('New category'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Garden');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();

    expect(container.read(categoryNamesProvider).value, contains('Garden'));
    await _save(tester);
    expect(repo.saved!.category, 'Garden');
  });
}
