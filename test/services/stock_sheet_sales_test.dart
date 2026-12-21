import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/providers/receipt_provider.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/receipt_document.dart';
import 'package:alex/services/sale_ledger_service.dart';
import 'package:alex/services/stock_sheet.dart';
import 'package:alex/services/stock_sheet_sales.dart';
import 'package:alex/utils/money_format.dart';

import 'ledger_fixture.dart';

/// Pepsi: 2 crates of 24 and 6 packs of 6 (84 units), plus 5 loose: 89.
Product _pepsi({int crates = 2, int packs = 6, int loose = 5}) => Product(
      id: 'pepsi',
      name: 'Pepsi',
      price: 500,
      costPrice: 400,
      stock: crates * 24 + packs * 6 + loose,
      looseStock: loose,
      packages: [
        ProductPackage(
          id: 'crate',
          name: 'Crate',
          unitsPerPackage: 24,
          packagePrice: 11000,
          packageCostPrice: 9000,
          packageCount: crates,
        ),
        ProductPackage(
          id: 'pack',
          name: 'Pack',
          unitsPerPackage: 6,
          packageCount: packs,
        ),
      ],
    );

Map<String, int> _byPackage(List<SaleItem> lines) => {
      for (final l in lines) l.packageId ?? '': l.quantity,
    };

void main() {
  setUp(() => MoneyFormat.current = MoneyFormat.defaults);

  group('count', () {
    test('a product without packages: the gap is sold', () {
      final soap =
          Product(id: 's', name: 'Soap', price: 2, costPrice: 1.5, stock: 30);
      final outcome = StockSheetSales.count(soap, singles: 22);
      expect(outcome.soldUnits, 8);
      expect(outcome.amount, 16);
      expect(outcome.profit, 4);
      expect(outcome.stockAfter, 22);
      expect(outcome.lines.single.packageId, isNull);
    });

    test('nothing missing: no sale; more than expected: found', () {
      final soap = Product(id: 's', name: 'Soap', price: 2, stock: 30);
      expect(StockSheetSales.count(soap, singles: 30).sold, isFalse);
      final found = StockSheetSales.count(soap, singles: 33);
      expect(found.sold, isFalse);
      expect(found.extra, 3);
    });

    test('missing packages are sold as packages, loose units as singles', () {
      final outcome = StockSheetSales.count(_pepsi(),
          packages: {'crate': 1, 'pack': 4}, singles: 2);
      expect(_byPackage(outcome.lines),
          {'crate': 1, 'pack': 2, productPackageSingleItemId: 3});
      expect(outcome.soldUnits, 24 + 12 + 3);
      // Crate at its own price; pack at 6 units; singles at the unit price.
      expect(outcome.amount, 11000 + 2 * 3000 + 3 * 500);
      // Crate cost 9000; pack and singles 400 a unit.
      expect(outcome.profit, 2000 + 2 * 600 + 3 * 100);
      expect(outcome.stockAfter, 24 + 24 + 2);
    });

    test('more loose units than before: a package was opened for them', () {
      // One pack fewer, 2 more loose: 4 singles sold, not a pack.
      final outcome = StockSheetSales.count(_pepsi(),
          packages: {'crate': 2, 'pack': 5}, singles: 7);
      expect(_byPackage(outcome.lines), {productPackageSingleItemId: 4});
      expect(outcome.amount, 2000);
    });

    test('a big package broken into small ones: the gap as singles', () {
      // One crate fewer, 3 packs more (18): 6 units gone.
      final outcome = StockSheetSales.count(_pepsi(),
          packages: {'crate': 1, 'pack': 9}, singles: 5);
      expect(_byPackage(outcome.lines), {productPackageSingleItemId: 6});
    });

    test('the lines always sell exactly the gap', () {
      final random = Random(7);
      for (var i = 0; i < 2000; i++) {
        final product = _pepsi(
          crates: random.nextInt(5),
          packs: random.nextInt(8),
          loose: random.nextInt(30),
        );
        final crates = random.nextInt(6);
        final packs = random.nextInt(9);
        final singles = random.nextInt(40);
        final outcome = StockSheetSales.count(product,
            packages: {'crate': crates, 'pack': packs}, singles: singles);
        final counted = crates * 24 + packs * 6 + singles;
        final gap = product.stock - counted;
        expect(outcome.soldUnits, gap > 0 ? gap : 0);
        expect(outcome.extra, gap < 0 ? -gap : 0);
        expect(outcome.stockAfter, counted);
      }
    });

    test('huge counts finish at once', () {
      final huge = Product(
        id: 'h',
        name: 'Huge',
        price: 1,
        stock: 1073741824 * 6 + 999999999,
        looseStock: 999999999,
        packages: [
          ProductPackage(
              id: 'p', name: 'P', unitsPerPackage: 6, packageCount: 1073741824),
        ],
      );
      final outcome = StockSheetSales.count(huge,
          packages: {'p': 1}, singles: 999999999 + 1073741000 * 6);
      expect(outcome.soldUnits, (1073741824 - 1 - 1073741000) * 6);
    });
  });

  test('sold: the stock left, by package', () {
    final outcome =
        StockSheetSales.sold(_pepsi(), packages: {'crate': 1}, singles: 4);
    expect(outcome.stockAfter, 89 - 28);
    expect(outcome.amount, 11000 + 2000);
    expect(StockSheetSales.sold(_pepsi(), singles: 90).stockAfter, -1);
  });

  group('day sales', () {
    final day = DateTime(2026, 12, 20);
    Sale sale(String id, DateTime at, List<SaleItem> items) => Sale(
          id: id,
          items: items,
          total: items.fold(0.0, (s, i) => s + i.subtotal),
          paymentMethod: kPaymentCash,
          employeeId: 'till',
          createdAt: at,
        );
    final pepsi = _pepsi();
    final sales = [
      sale('a', day.add(const Duration(hours: 9)), [
        StockSheetSales.line(pepsi, pepsi.packages.first, 1),
        StockSheetSales.line(pepsi, sheetSinglePackage, 2),
      ]),
      sale('b', day.add(const Duration(hours: 18)), [
        StockSheetSales.line(pepsi, sheetSinglePackage, 3),
      ]),
      // Yesterday and tomorrow are left out.
      sale('c', day.subtract(const Duration(minutes: 1)),
          [StockSheetSales.line(pepsi, sheetSinglePackage, 1)]),
      sale('d', day.add(const Duration(days: 1)),
          [StockSheetSales.line(pepsi, sheetSinglePackage, 1)]),
    ];

    test('merges the day into one line per product and package', () {
      final daySales = DaySales.of(sales, day.add(const Duration(hours: 5)));
      expect(daySales.receipts, 2);
      expect(daySales.lines.map((l) => (l.name, l.quantity)), [
        ('Pepsi (Crate)', 1),
        ('Pepsi (Single)', 5),
      ]);
      expect(daySales.total, 11000 + 2500);
      expect(daySales.profit, 2000 + 500);
    });

    test('the receipt shows the lines and the total, never profit', () {
      final document = DaySales.of(sales, day)
          .document(ReceiptSettings(), fallbackShopName: 'Alex Shop');
      final text = document.toPlainText();
      expect(text, contains('Alex Shop'));
      expect(text, contains('DAY SALES'));
      expect(text, contains('2 receipts'));
      expect(text, contains('1. Pepsi (Crate)'));
      expect(text, contains('5 x \$500.00'));
      expect(text, contains('\$13500.00'));
      expect(text.toLowerCase(), isNot(contains('profit')));
      expect(document.footer.whereType<ReceiptPair>().single.label, 'TOTAL');
    });
  });

  group('recorded', () {
    setUp(resetLedgerStores);

    test('a count sells the gap, then keeps the packages counted', () async {
      final products = ProductRepository();
      await products.insertProduct(_pepsi());
      final ledger = SaleLedgerService(
        productRepository: products,
        saleRepository: SaleRepository(),
        syncTrigger: (_) {},
      );
      final outcome = StockSheetSales.count(_pepsi(),
          packages: {'crate': 1, 'pack': 4}, singles: 2);
      await ledger.commitSale(Sale(
        id: 'sheet',
        items: outcome.lines,
        total: outcome.amount,
        paymentMethod: kPaymentCash,
        employeeId: 'till',
        amountPaid: outcome.amount,
        createdAt: DateTime.now(),
      ));
      await products.recordProductVariance(
        'pepsi',
        countedStock: outcome.stockAfter,
        reasonCode: stockSheetCountReason,
        countedPackages: {'crate': 1, 'pack': 4},
      );

      final saved = (await products.getProductById('pepsi'))!;
      expect(saved.stock, 50);
      expect(saved.packages.map((p) => p.packageCount), [1, 4]);
      expect(saved.looseStock, 2);
      final reasons = (await InventoryMovementRepository().getAllMovements())
          .map((m) => m.reason)
          .toList();
      expect(reasons, containsAll(['sale', 'variance_count']));
      expect((await SaleRepository().getSaleById('sheet'))!.total, 18500);
    });
  });

  test('loose units that make whole packages are counted as packages', () {
    // 5 cases sealed and 540 loose bottles: really 50 cases.
    final pepsi = Product(
      id: 'pepsi',
      name: 'Pepsi',
      price: 0.5,
      stock: 600,
      looseStock: 540,
      packages: [
        ProductPackage(
            id: 'case', name: 'case', unitsPerPackage: 12, packageCount: 5),
      ],
      createdAt: DateTime(2020),
    );
    final shelf = sheetShelf(pepsi);
    expect(shelf.stock, 600);
    expect(shelf.looseStock, 0);
    expect(shelf.packages.single.packageCount, 50);
    // Counting 49 cases sells one case, not twelve singles.
    final outcome = StockSheetSales.count(shelf, packages: {'case': 49});
    expect(outcome.lines.single.packageId, 'case');
    expect(outcome.lines.single.quantity, 1);

    // Nothing to fold: the same product.
    final small = pepsi.copyWith(looseStock: 5, stock: 65);
    expect(identical(sheetShelf(small), small), isTrue);
  });
}
