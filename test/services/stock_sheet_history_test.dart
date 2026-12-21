import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/sale_ledger_service.dart';
import 'package:alex/services/stock_reconciler.dart';
import 'package:alex/services/stock_sheet.dart';
import 'package:alex/services/stock_sheet_history.dart';
import 'package:alex/services/stock_sheet_sales.dart';
import 'package:alex/utils/money_format.dart';

import 'ledger_fixture.dart';

/// Pepsi: 2 crates of 24 and 6 packs of 6, plus 5 loose: 89.
Product _pepsi() => Product(
      id: 'pepsi',
      name: 'Pepsi',
      price: 500,
      costPrice: 400,
      stock: 89,
      looseStock: 5,
      createdAt: DateTime(2020),
      packages: [
        ProductPackage(
          id: 'crate',
          name: 'Crate',
          unitsPerPackage: 24,
          packagePrice: 11000,
          packageCount: 2,
        ),
        ProductPackage(
          id: 'pack',
          name: 'Pack',
          unitsPerPackage: 6,
          packageCount: 6,
        ),
      ],
    );

void expectQty(
    (Map<String, int>, int) actual, Map<String, int> packages, int singles) {
  expect(actual.$1, packages);
  expect(actual.$2, singles);
}

void main() {
  setUp(() => MoneyFormat.current = MoneyFormat.defaults);

  test('split puts units in whole packages, biggest first, at once', () {
    final pkgs = sheetPackages(_pepsi());
    expectQty(StockSheetHistory.split(pkgs, 61), {'crate': 2, 'pack': 2}, 1);
    final huge = StockSheetHistory.split(pkgs, 999999999);
    expect(huge.$1['crate'], 41666666);
    expect(huge.$2 + huge.$1['crate']! * 24 + huge.$1['pack']! * 6, 999999999);
  });

  test('replaceLines keeps the price of a package already on the receipt', () {
    final pepsi = _pepsi();
    final crate = pepsi.packages.first;
    final other =
        SaleItem(productId: 'soap', productName: 'Soap', quantity: 1, price: 3);
    final discounted = SaleItem(
      productId: 'pepsi',
      productName: 'Pepsi (Crate)',
      quantity: 2,
      price: 10000,
      packageId: 'crate',
      packageName: 'Crate',
      unitsPerPackage: 24,
    );
    final sale = Sale(
      id: 's',
      items: [other, discounted],
      total: 20003,
      paymentMethod: kPaymentCash,
      employeeId: 'till',
    );
    final items = StockSheetHistory.replaceLines(
        sale, pepsi, [StockSheetSales.line(pepsi, crate, 3)]);
    expect(items.first.productId, 'soap');
    expect(items.last.quantity, 3);
    expect(items.last.price, 10000);
    expect(StockSheetHistory.replaceLines(sale, pepsi, const []).length, 1);
  });

  group('recorded', () {
    setUp(resetLedgerStores);

    late ProductRepository products;
    late SaleLedgerService ledger;

    Future<List<SheetEntry>> history() async {
      final product = (await products.getProductById('pepsi'))!;
      return StockSheetHistory.of(
        product: product,
        movements: await InventoryMovementRepository().getAllMovements(),
        sales: await SaleRepository().getAllSales(),
        day: DateTime.now(),
      );
    }

    Future<Product> pepsi() async => (await products.getProductById('pepsi'))!;

    /// A count of 1 crate, 4 packs, 2 loose: its gap sold, the count
    /// pointing at the sale (as the stock sheet records it).
    Future<void> count() async {
      final outcome = StockSheetSales.count(await pepsi(),
          packages: {'crate': 1, 'pack': 4}, singles: 2);
      await ledger.commitSale(Sale(
        id: 'sheet-sale',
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
        referenceId: 'sheet-sale',
        countedPackages: {'crate': 1, 'pack': 4},
      );
    }

    setUp(() async {
      products = ProductRepository();
      await products.insertProduct(_pepsi());
      ledger = SaleLedgerService(
        productRepository: products,
        saleRepository: SaleRepository(),
        syncTrigger: (_) {},
      );
    });

    test('a count and its sale are one entry; undo puts everything back',
        () async {
      await count();
      final entries = await history();
      expect(entries.map((e) => e.kind), [SheetEntryKind.count]);
      final entry = entries.single;
      expect(entry.units, 50);
      expect(entry.soldUnits, 39);

      final predicted = StockSheetHistory.without(await pepsi(), entry);
      expect(predicted.stock, 89);
      // The dialog starts from what was counted.
      expectQty(StockSheetHistory.initialFor(predicted, entry),
          {'crate': 1, 'pack': 4}, 2);

      // Undo as the page does: the sale, then the count's own change.
      await ledger.deleteSale(entry.sale!);
      await products.recordStockCorrection(
        'pepsi',
        delta: -entry.movement!.delta,
        reason: stockSheetUndoCountReason,
        referenceId: '$sheetUndoPrefix${entry.movement!.id}',
      );
      final after = await pepsi();
      expect(after.stock, predicted.stock);
      expect(after.looseStock, predicted.looseStock);
      expect(after.packages.map((p) => p.packageCount),
          predicted.packages.map((p) => p.packageCount));
      expect(after.packages.map((p) => p.packageCount), [2, 6]);
      expect(await history(), isEmpty);

      // The sheet no longer shows the day as counted.
      final sheet = StockSheet.build(
        products: [after],
        movements: await InventoryMovementRepository().getAllMovements(),
        now: DateTime.now(),
      );
      expect(sheet.rows.single.cells.last.counted, isFalse);
      expect(sheet.rows.single.cells.last.sold, 0);
    });

    test('a lost count is undone by its own change', () async {
      await products.recordProductVariance('pepsi',
          countedStock: 80, reasonCode: stockSheetCountReason);
      final entry = (await history()).single;
      expect(entry.countChange, -9);
      await products.recordStockCorrection(
        'pepsi',
        delta: 9,
        reason: stockSheetUndoCountReason,
        referenceId: '$sheetUndoPrefix${entry.movement!.id}',
      );
      expect((await pepsi()).stock, 89);
      expect(await history(), isEmpty);
    });

    test('a delivery is edited, then undone', () async {
      await products.applyStockChanges({'pepsi': 24},
          reason: stockSheetDeliveryReason,
          sealedPackages: {
            'pepsi': {'crate': 1}
          });
      var entry = (await history()).single;
      expect(entry.kind, SheetEntryKind.delivery);
      expect(entry.units, 24);
      expectQty(StockSheetHistory.initialFor(await pepsi(), entry),
          {'crate': 1, 'pack': 0}, 0);

      await products.recordStockCorrection(
        'pepsi',
        delta: 6,
        reason: stockSheetDeliveryReason,
        referenceId: '$sheetEditPrefix${entry.movement!.id}',
      );
      entry = (await history()).single;
      expect(entry.units, 30);
      expect((await pepsi()).stock, 119);

      await products.recordStockCorrection(
        'pepsi',
        delta: -entry.units,
        reason: stockSheetDeliveryReason,
        referenceId: '$sheetUndoPrefix${entry.movement!.id}',
      );
      expect((await pepsi()).stock, 89);
      expect(await history(), isEmpty);
      final sheet = StockSheet.build(
        products: [await pepsi()],
        movements: await InventoryMovementRepository().getAllMovements(),
        now: DateTime.now(),
      );
      expect(sheet.rows.single.cells.last.delivered, 0);
    });

    test('a sale is edited down, then removed', () async {
      final product = await pepsi();
      final lines =
          StockSheetSales.soldLines(product, packages: {'pack': 2}, singles: 3);
      await ledger.commitSale(Sale(
        id: 'till',
        items: lines,
        total: lines.fold(0.0, (s, l) => s + l.subtotal),
        paymentMethod: kPaymentCash,
        employeeId: 'till',
        createdAt: DateTime.now(),
      ));
      var entry = (await history()).single;
      expect(entry.kind, SheetEntryKind.sale);
      expect(entry.units, 15);
      final before = StockSheetHistory.without(await pepsi(), entry);
      expect(before.stock, 89);
      expectQty(StockSheetHistory.initialFor(before, entry), {'pack': 2}, 3);

      final fewer = StockSheetSales.sold(before, packages: {'pack': 1}).lines;
      await ledger.updateSaleItems(entry.sale!,
          StockSheetHistory.replaceLines(entry.sale!, before, fewer));
      entry = (await history()).single;
      expect(entry.units, 6);
      expect((await pepsi()).stock, 83);

      await ledger.deleteSale(entry.sale!);
      expect((await pepsi()).stock, 89);
      expect(await history(), isEmpty);
    });
  });

  group('an earlier day', () {
    setUp(resetLedgerStores);

    late ProductRepository products;
    late SaleLedgerService ledger;
    final now = DateTime.now();
    final yesterday = DateTime(now.year, now.month, now.day - 1, 12);

    Future<Product> pepsi() async => (await products.getProductById('pepsi'))!;
    Future<List<InventoryMovement>> movements() =>
        InventoryMovementRepository().getAllMovements();
    Future<List<SheetEntry>> history(DateTime day) async =>
        StockSheetHistory.of(
          product: await pepsi(),
          movements: await movements(),
          sales: await SaleRepository().getAllSales(),
          day: day,
        );
    Future<List<StockSheetCell>> cells() async => StockSheet.build(
          products: [await pepsi()],
          movements: await movements(),
          now: DateTime.now(),
          dayCount: 3,
        ).rows.single.cells;

    setUp(() async {
      products = ProductRepository();
      await products.insertProduct(_pepsi());
      ledger = SaleLedgerService(
        productRepository: products,
        saleRepository: SaleRepository(),
        syncTrigger: (_) {},
      );
    });

    test('a delivery counts on its day; the days after it follow', () async {
      await products.applyStockChanges({'pepsi': 24},
          reason: stockSheetDeliveryReason,
          sealedPackages: {
            'pepsi': {'crate': 1}
          },
          effectiveAt: yesterday);
      final after = await pepsi();
      expect(after.stock, 113);
      expect(after.packages.first.packageCount, 3);

      var row = await cells();
      expect(row.map((c) => c.count), [89, 113, 113]);
      expect(row[1].delivered, 24);
      expect(row[2].delivered, 0);

      // It is listed on its own day, not today.
      expect(await history(DateTime.now()), isEmpty);
      final entry = (await history(yesterday)).single;
      expect(entry.kind, SheetEntryKind.delivery);
      expect(entry.units, 24);

      // Undone on that day too.
      await products.recordStockCorrection(
        'pepsi',
        delta: -24,
        reason: stockSheetDeliveryReason,
        referenceId: '$sheetUndoPrefix${entry.movement!.id}',
        effectiveAt: entry.movement!.sheetTime,
      );
      row = await cells();
      expect(row.map((c) => c.count), [89, 89, 89]);
      expect(row[1].delivered, 0);
      expect(await history(yesterday), isEmpty);
    });

    test('every phone applies it, even one that counted since', () async {
      // Another phone counted 89 two days ago; the delivery recorded for
      // yesterday reaches it with its own movement dated now.
      final anchor = InventoryMovement(
        id: 'count',
        productId: 'pepsi',
        productName: 'Pepsi',
        delta: 0,
        stockBefore: 89,
        stockAfter: 89,
        reason: 'variance_count',
        createdAt: DateTime(now.year, now.month, now.day - 2, 9),
      );
      await products.applyStockChanges({'pepsi': 24},
          reason: stockSheetDeliveryReason, effectiveAt: yesterday);
      final delivery = (await movements()).single;
      expect(delivery.effectiveAt, yesterday);
      expect(
          InventoryMovement.fromMap(delivery.toMap()).effectiveAt, yesterday);
      final next = StockReconciler.reconcile(
        currentStock: {'pepsi': 89},
        allMovements: [anchor, delivery],
        newMovementIds: {delivery.id},
      );
      expect(next, {'pepsi': 113});
    });

    test("a count sells that day's gap and moves today's stock", () async {
      // The sheet shows 89 at the end of yesterday: 3 crates, 2 packs, 5.
      final shelf = sheetDayShelf(await pepsi(), 89);
      expect(shelf.packages.map((p) => p.packageCount), [3, 2]);
      expect(shelf.looseStock, 5);
      final outcome = StockSheetSales.count(shelf,
          packages: {'crate': 3, 'pack': 0}, singles: 0);
      expect(outcome.soldUnits, 17);
      await ledger.commitSale(Sale(
        id: 'yesterday-sale',
        items: outcome.lines,
        total: outcome.amount,
        paymentMethod: kPaymentCash,
        employeeId: 'till',
        amountPaid: outcome.amount,
        createdAt: yesterday,
        updatedAt: DateTime.now(),
      ));
      await products.recordProductVariance(
        'pepsi',
        countedStock: 72,
        reasonCode: stockSheetCountReason,
        referenceId: 'yesterday-sale',
        expectedStock: 89 - 17,
        effectiveAt: yesterday,
      );
      expect((await pepsi()).stock, 72);

      final row = await cells();
      expect(row.map((c) => c.count), [89, 72, 72]);
      expect(row[1].sold, 17);
      expect(row[1].counted, isTrue);
      expect(row[2].sold, 0);
      expect(row[2].counted, isFalse);

      final entry = (await history(yesterday)).single;
      expect(entry.kind, SheetEntryKind.count);
      expect(entry.soldUnits, 17);

      // Deleting yesterday's receipt nets out on yesterday.
      await ledger.deleteSale(entry.sale!);
      expect((await pepsi()).stock, 89);
      final again = await cells();
      expect(again[1].sold, 0);
      expect(again[2].sold, 0);
    });

    test('a count of less, kept as lost, takes the gap off today', () async {
      await products.applyStockChanges({'pepsi': -9}, reason: 'sale');
      // Today: 80. Yesterday ended on 89; 85 were really there.
      await products.recordProductVariance(
        'pepsi',
        countedStock: 85,
        reasonCode: stockSheetCountReason,
        expectedStock: 89,
        effectiveAt: yesterday,
      );
      final after = await pepsi();
      expect(after.stock, 76);
      final count =
          (await movements()).firstWhere((m) => m.reason == 'variance_count');
      expect(count.delta, -4);
      expect(count.stockAfter, 76);
      final row = await cells();
      expect(row.map((c) => c.count), [89, 85, 76]);
    });

    test('a receipt of today is placed at its own time', () {
      expect(
          SaleLedgerService.sheetTimeOf(
              Sale(
                id: 's',
                items: const [],
                total: 0,
                paymentMethod: kPaymentCash,
                employeeId: 'till',
                createdAt: DateTime(2026, 12, 21, 9),
              ),
              now: DateTime(2026, 12, 21, 23)),
          isNull);
      expect(
          SaleLedgerService.sheetTimeOf(
              Sale(
                id: 's',
                items: const [],
                total: 0,
                paymentMethod: kPaymentCash,
                employeeId: 'till',
                createdAt: DateTime(2026, 12, 20, 9),
              ),
              now: DateTime(2026, 12, 21, 1)),
          DateTime(2026, 12, 20, 9));
    });
  });
}
