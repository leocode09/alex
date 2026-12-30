import 'dart:convert';

import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/stock_invoice.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/providers/receipt_provider.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/repositories/stock_invoice_repository.dart';
import 'package:alex/services/sale_ledger_service.dart';
import 'package:alex/services/stock_invoice_service.dart';
import 'package:alex/services/stock_reconciler.dart';
import 'package:alex/services/stock_sheet_sales.dart';
import 'package:alex/services/sync_service.dart';
import 'package:alex/utils/money_format.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ledger_fixture.dart';

class _FailingInvoices extends StockInvoiceRepository {
  bool fail = false;

  @override
  Future<bool> insert(StockInvoice invoice) =>
      fail ? Future.value(false) : super.insert(invoice);
}

StockQuantity _n(int singles) => StockQuantity(singles: singles);

void main() {
  late ProductRepository products;
  late SaleRepository sales;
  late _FailingInvoices invoices;
  late StockInvoiceService service;
  late List<String> synced;

  setUp(() async {
    MoneyFormat.current = MoneyFormat.defaults;
    await resetLedgerStores();
    await StockInvoiceRepository().replaceAll(const []);
    products = ProductRepository();
    sales = SaleRepository();
    invoices = _FailingInvoices();
    synced = [];
    service = StockInvoiceService(
      products: products,
      sales: sales,
      invoices: invoices,
      syncTrigger: synced.add,
    );
    await products.insertProduct(Product(
        id: 'soap',
        name: 'Soap',
        price: 2,
        costPrice: 1.5,
        stock: 99,
        looseStock: 99));
    await products.insertProduct(Product(
        id: 'rice', name: 'Rice', price: 5, costPrice: 4, stock: 0));
  });

  Future<int> stockOf(String id) async =>
      (await products.getProductById(id))!.stock;

  /// A moment later, so two invoices never share a timestamp.
  Future<void> later() => Future<void>.delayed(const Duration(milliseconds: 3));

  Future<StockInvoice> count(Map<String, StockQuantity> q) async {
    await later();
    final made = await service.saveInStore(q, author: 'Alex');
    await later();
    return made;
  }

  Future<StockInvoice> receive(Map<String, StockQuantity> q) async {
    await later();
    final made = await service.saveCameIn(q, author: 'Alex');
    await later();
    return made;
  }

  Future<void> till(String id, int quantity, double price) async {
    await later();
    await SaleLedgerService(
      productRepository: products,
      saleRepository: sales,
      syncTrigger: (_) {},
    ).commitSale(testSale('till-$id-$quantity',
        total: quantity * price,
        customerId: null,
        items: [
          SaleItem(
              productId: id,
              productName: id,
              quantity: quantity,
              price: price,
              costPrice: 1.5),
        ]));
    await later();
  }

  test('the first count only says what is there', () async {
    final made = await count({'soap': _n(10), 'rice': _n(4)});
    expect(made.kind, StockInvoiceKind.inStore);
    expect(made.total, 10 * 2 + 4 * 5);
    expect(await stockOf('soap'), 10);
    expect(await stockOf('rice'), 4);
    expect(await sales.getAllSales(), isEmpty);
    expect(await invoices.getAll(), hasLength(1));
    expect(synced, ['stock_invoice_created']);
  });

  test('before + came in - left = sold, with the total', () async {
    await count({'soap': _n(10), 'rice': _n(4)});
    final delivery = await receive({'soap': _n(5)});
    expect(delivery.total, 10);
    expect(await stockOf('soap'), 15);

    final sold = await count({'soap': _n(8), 'rice': _n(4)});
    expect(sold.kind, StockInvoiceKind.sold);
    final line = sold.lines.single;
    expect((line.before, line.cameIn, line.left, line.units), (10, 5, 8, 7));
    expect(line.other, 0);
    expect(sold.total, 14);
    expect(sold.profit, closeTo(3.5, 1e-9));
    expect(await stockOf('soap'), 8);

    // One real sale, so the reports have it too.
    final booked = (await sales.getAllSales()).single;
    expect(booked.id, sold.saleId);
    expect(booked.total, 14);
    expect(booked.isPaidInFull, isTrue);

    // Newest first, the sold one on top of its count.
    expect((await invoices.getAll()).map((i) => i.kind), [
      StockInvoiceKind.sold,
      StockInvoiceKind.inStore,
      StockInvoiceKind.cameIn,
      StockInvoiceKind.inStore,
    ]);
  });

  test('what the till sold is on the sold invoice, never booked twice',
      () async {
    await count({'soap': _n(10)});
    await till('soap', 3, 1.8);
    final sold = await count({'soap': _n(5)});
    // 3 at the till for 1.80 and 2 more at 2.00.
    expect(sold.lines.single.units, 5);
    expect(sold.total, closeTo(3 * 1.8 + 2 * 2, 1e-9));
    final all = await sales.getAllSales();
    expect(all, hasLength(2));
    expect(all.fold(0.0, (s, x) => s + x.total), closeTo(sold.total, 1e-9));

    // The next period starts clean.
    final next = await count({'soap': _n(4)});
    expect(next.lines.single.before, 5);
    expect(next.lines.single.units, 1);
    expect(next.total, 2);
  });

  test('all sold at the till: a sold invoice without a new sale', () async {
    await count({'soap': _n(10)});
    await till('soap', 4, 2);
    final sold = await count({'soap': _n(6)});
    expect(sold.kind, StockInvoiceKind.sold);
    expect(sold.saleId, isNull);
    expect(sold.total, 8);
    expect(await sales.getAllSales(), hasLength(1));
  });

  test('a product left empty stays, and is counted from its last count',
      () async {
    await count({'soap': _n(10), 'rice': _n(6)});
    final plan = await service.planCount({'soap': _n(9)});
    expect(plan.missing, ['Rice']);
    await count({'soap': _n(9)});
    expect(await stockOf('rice'), 6);
    final sold = await count({'rice': _n(1)});
    expect(sold.lines.single.before, 6);
    expect(sold.lines.single.units, 5);
  });

  test('zero left sells everything; more than expected sells nothing',
      () async {
    await count({'soap': _n(10), 'rice': _n(3)});
    final sold = await count({'soap': _n(0), 'rice': _n(5)});
    expect(sold.lines.single.productId, 'soap');
    expect(sold.lines.single.units, 10);
    expect(await stockOf('rice'), 5);
  });

  test('received before it was ever counted: what is gone was sold', () async {
    await receive({'rice': _n(6)});
    final sold = await count({'rice': _n(2)});
    expect(sold.lines.single.before, 0);
    expect(sold.lines.single.cameIn, 6);
    expect(sold.lines.single.units, 4);
    expect(sold.total, 20);
  });

  test('packages are counted, priced and shown as packages', () async {
    await products.insertProduct(Product(
      id: 'beer',
      name: 'Beer',
      price: 1,
      costPrice: 0.5,
      stock: 0,
      packages: [
        ProductPackage(
            id: 'crate', name: 'Crate', unitsPerPackage: 24, packagePrice: 20),
      ],
    ));
    // 30 loose bottles are a crate and 6.
    final first = await count({
      'beer': const StockQuantity(packages: {'crate': 2}, singles: 30),
    });
    expect(first.lines.single.text, '3 Crate + 6');
    expect(first.total, 3 * 20 + 6);
    var beer = (await products.getProductById('beer'))!;
    expect(beer.packages.single.packageCount, 3);
    expect(beer.looseStock, 6);

    final sold = await count({
      'beer': const StockQuantity(packages: {'crate': 1}, singles: 4),
    });
    expect(sold.lines.single.units, 50);
    expect(sold.lines.single.text, '2 Crate + 2');
    expect(sold.total, 42);
    beer = (await products.getProductById('beer'))!;
    expect((beer.packages.single.packageCount, beer.looseStock), (1, 4));
  });

  test('deleting the newest count takes its sale and stock back', () async {
    await count({'soap': _n(10), 'rice': _n(3)});
    final sold = await count({'soap': _n(4), 'rice': _n(5)});
    final all = await invoices.getAll();
    final made = all.firstWhere((i) => i.id == sold.countId);
    expect(StockInvoiceService.changeable(all)!.id, made.id);
    await expectLater(service.delete(all.last),
        throwsA(isA<StockInvoiceException>()));

    await service.delete(made);
    expect(await stockOf('soap'), 10);
    expect(await stockOf('rice'), 3);
    expect(await sales.getAllSales(), isEmpty);
    expect(await invoices.getAll(), hasLength(1));
    expect((await invoices.getDeletedIds()).toSet(), {made.id, sold.id});

    // Counted again, it is as if the first try never happened.
    final again = await count({'soap': _n(7), 'rice': _n(3)});
    expect(again.lines.single.before, 10);
    expect(again.lines.single.units, 3);
    expect(again.lines.single.other, 0);
  });

  test('deleting goods that came in; refused once they are sold', () async {
    await count({'soap': _n(1)});
    final first = await receive({'soap': _n(5)});
    await service.delete(first);
    expect(await stockOf('soap'), 1);
    final second = await receive({'soap': _n(5)});
    await till('soap', 4, 2);
    await expectLater(
        service.delete(second), throwsA(isA<StockInvoiceException>()));
    expect(await stockOf('soap'), 2);
    expect(await invoices.getAll(), hasLength(2));
    final sold = await count({'soap': _n(2)});
    // Only the second delivery counts: the first was deleted.
    expect(sold.lines.single.cameIn, 5);
    expect(sold.lines.single.units, 4);
  });

  test('an invoice that cannot be saved leaves nothing behind', () async {
    await count({'soap': _n(10)});
    invoices.fail = true;
    await expectLater(service.saveInStore({'soap': _n(4)}, author: 'Alex'),
        throwsA(isA<StockInvoiceException>()));
    await expectLater(service.saveCameIn({'soap': _n(4)}, author: 'Alex'),
        throwsA(isA<StockInvoiceException>()));
    expect(await stockOf('soap'), 10);
    expect(await sales.getAllSales(), isEmpty);
    expect(await invoices.getAll(), hasLength(1));
  });

  test('a damaged unit is not sold, and the paper says so', () async {
    await count({'soap': _n(10)});
    await later();
    await products.recordProductVariance('soap',
        countedStock: 9, reasonCode: 'damage');
    final sold = await count({'soap': _n(7)});
    expect(sold.lines.single.units, 2);
    expect(sold.lines.single.other, -1);
    final text =
        StockInvoiceService.document(sold, ReceiptSettings()).toPlainText();
    expect(text, contains('10 + 0 - 7 = 3 (2 sold)'));
  });

  test('the paper lists the sum and the total, never profit', () async {
    await count({'soap': _n(10)});
    await receive({'soap': _n(5)});
    final sold = await count({'soap': _n(8)});
    final text = StockInvoiceService.document(sold, ReceiptSettings(),
            fallbackShopName: 'Alex Shop')
        .toPlainText();
    expect(text, contains('Alex Shop'));
    expect(text, contains('SOLD'));
    expect(text, contains('10 + 5 - 8 = 7'));
    expect(text, contains(r'$14.00'));
    expect(text.toLowerCase(), isNot(contains('profit')));
  });

  test('another phone gets the same invoices and stock', () async {
    await count({'soap': _n(10), 'rice': _n(3)});
    await receive({'soap': _n(5)});
    final sold = await count({'soap': _n(8), 'rice': _n(3)});

    // Through JSON, as LAN, Bluetooth and the cloud send it.
    final data = await SyncService().exportAllData();
    expect(data.stockInvoices, hasLength(4));
    final back = SyncData.fromJson(
        jsonDecode(jsonEncode(data.toJson())) as Map<String, dynamic>);
    final copy = back.stockInvoices.firstWhere((i) => i.id == sold.id);
    expect(copy.toMap(), sold.toMap());
    expect(SyncCollections.cloud, contains(SyncCollections.stockInvoices));

    // A phone still at the old stock ends at the counted one.
    final movements = await InventoryMovementRepository().getAllMovements();
    expect(
        StockReconciler.reconcile(
          currentStock: {'soap': 99, 'rice': 0},
          allMovements: movements,
          newMovementIds: {for (final m in movements) m.id},
        ),
        {'soap': 8, 'rice': 3});

    // Imported here after a wipe, then deleted from the other phone.
    await StockInvoiceRepository().clearLocal();
    await SyncService().importData(back);
    expect(await invoices.getAll(), hasLength(4));
    await SyncService().importData(SyncData(
      products: const [],
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deletedStockInvoiceIds: [sold.id],
      deviceId: 'other',
    ));
    expect(await invoices.getAll(), hasLength(3));

    // Older versions send no invoices.
    final legacy = data.toJson()..remove('stockInvoices');
    expect(SyncData.fromJson(legacy).stockInvoices, isEmpty);
  });

  test('an edited price shows on what is in store and came in, not on sold',
      () async {
    await count({'soap': _n(10)});
    await receive({'soap': _n(5)});
    await count({'soap': _n(8)});
    final soap = (await products.getProductById('soap'))!;
    await products.updateProduct(soap.copyWith(price: 3));
    final shown = StockInvoiceService.atCurrentPrices(
        await invoices.getAll(), await products.getAllProducts());
    expect(shown.map((i) => (i.kind.code, i.total)), [
      ('sold', 14.0),
      ('in_store', 24.0),
      ('came_in', 15.0),
      ('in_store', 30.0),
    ]);
  });

  test('a package price edit shows; a removed package is fitted by units',
      () async {
    Product beer({required String pkgId, double price = 5.3, int size = 12}) =>
        Product(id: 'beer', name: 'Beer', price: 0.5, stock: 0, packages: [
          ProductPackage(
              id: pkgId,
              name: 'case',
              unitsPerPackage: size,
              packagePrice: price),
        ]);
    final line = StockInvoiceService.lineOf(beer(pkgId: 'a'),
        const StockQuantity(packages: {'a': 65}));
    expect(line.amount, closeTo(344.5, 1e-9));
    final invoice = StockInvoice(
        id: 'i',
        kind: StockInvoiceKind.inStore,
        lines: [line],
        createdAt: DateTime.now());
    double totalWith(Product p) =>
        StockInvoiceService.atCurrentPrices([invoice], [p]).single.total;
    expect(totalWith(beer(pkgId: 'a', price: 5.5)), closeTo(357.5, 1e-9));
    expect(totalWith(beer(pkgId: 'b', price: 5.5)), closeTo(357.5, 1e-9));

    // The same 780 units in cases of 24: 32 and 12 loose.
    final q = StockInvoiceService.quantityOf(line, beer(pkgId: 'b', size: 24));
    expect(q.packages, {'b': 32});
    expect(q.singles, 12);
    // The product is gone: the invoice keeps its amount.
    expect(StockInvoiceService.atCurrentPrices([invoice], []).single.total,
        closeTo(344.5, 1e-9));
  });

  group('record-only lists', () {
    // As copied from paper: list- ids, no link between them, and stocks
    // that are far too high.
    StockInvoiceLine onList(String id, int units, double price) =>
        StockInvoiceLine(
            productId: 'list-$id',
            name: id == 'soap' ? 'Soap' : 'Rice',
            units: units,
            singles: units,
            amount: units * price);
    final day1 = DateTime(2026, 12, 28, 17, 55);
    final day2 = DateTime(2026, 12, 29, 17, 55);

    setUp(() async {
      await products.updateStock('soap', 1000000000);
      for (final i in [
        StockInvoice(
            id: 'a',
            kind: StockInvoiceKind.inStore,
            createdAt: day1,
            lines: [onList('soap', 20, 2)]),
        StockInvoice(
            id: 'c',
            kind: StockInvoiceKind.cameIn,
            createdAt: day2.subtract(const Duration(minutes: 3)),
            lines: [onList('soap', 10, 2), onList('rice', 5, 5)]),
        StockInvoice(
            id: 'b',
            kind: StockInvoiceKind.inStore,
            createdAt: day2,
            lines: [onList('soap', 12, 2)]),
        // Rice was not on the last list: all of it sold.
        StockInvoice(
            id: 's',
            kind: StockInvoiceKind.sold,
            createdAt: day2,
            lines: const [
              StockInvoiceLine(
                  productId: 'soap',
                  name: 'Soap',
                  units: 18,
                  amount: 36,
                  before: 20,
                  cameIn: 10,
                  left: 12),
              StockInvoiceLine(
                  productId: 'rice',
                  name: 'Rice',
                  units: 5,
                  amount: 25,
                  cameIn: 5),
            ]),
      ]) {
        await invoices.insert(i);
      }
    });

    Future<StockInvoice> byId(String id) async =>
        (await invoices.getAll()).firstWhere((i) => i.id == id);
    Future<StockInvoice> soldNow() async => (await invoices.getAll())
        .singleWhere((i) => i.kind == StockInvoiceKind.sold);

    test('editing the count redoes its Sold list, never stock or sales',
        () async {
      final movements =
          (await InventoryMovementRepository().getAllMovements()).length;
      final made = await service.replaceList(
          await byId('b'), {'soap': _n(15)}, author: 'Alex');
      expect(made.createdAt, day2);
      expect(made.lines.single.productId, 'list-soap');
      final sold = await soldNow();
      expect(sold.countId, made.id);
      expect({for (final l in sold.lines) l.productId: l.units},
          {'soap': 15, 'rice': 5});
      expect(sold.total, 15 * 2 + 25);
      expect(await stockOf('soap'), 1000000000);
      expect(await sales.getAllSales(), isEmpty);
      expect(await InventoryMovementRepository().getAllMovements(),
          hasLength(movements));
      expect(await invoices.getAll(), hasLength(4));

      // And again, now linked by id.
      await service.replaceList(made, {'soap': _n(30)}, author: 'Alex');
      expect((await soldNow()).lines.single.productId, 'rice');
    });

    test('editing what came in, or the count before, changes what sold',
        () async {
      await service.replaceList(
          await byId('c'), {'soap': _n(4), 'rice': _n(5)}, author: 'Alex');
      Future<StockInvoiceLine> soapSold() async => (await soldNow())
          .lines
          .firstWhere((l) => l.productId == 'soap');
      expect((await soapSold()).units, 20 + 4 - 12);
      await service.replaceList(await byId('a'), {'soap': _n(30)},
          author: 'Alex');
      final soap = await soapSold();
      expect((soap.before, soap.cameIn, soap.left, soap.units), (30, 4, 12, 22));
      expect(await stockOf('soap'), 1000000000);
    });

    test('deleting the count takes only its Sold list', () async {
      final all = await invoices.getAll();
      expect(all.where((i) => StockInvoiceService.canChange(i, all)).length, 3);
      await service.delete(await byId('b'));
      expect((await invoices.getAll()).map((i) => i.id), ['c', 'a']);
      expect(await stockOf('soap'), 1000000000);
    });

    test('the next real count starts fresh: no false sale', () async {
      final made = await count({'soap': _n(9)});
      expect(made.kind, StockInvoiceKind.inStore);
      expect(await sales.getAllSales(), isEmpty);
      expect(await stockOf('soap'), 9);
    });
  });

  test('two hundred products are counted in one go', () async {
    await products.replaceAllProducts([
      for (var i = 0; i < 200; i++) testProduct('p$i', stock: 11111111),
    ]);
    await count({for (var i = 0; i < 200; i++) 'p$i': _n(50)});
    final watch = Stopwatch()..start();
    final sold = await count({for (var i = 0; i < 200; i++) 'p$i': _n(40)});
    expect(sold.lines, hasLength(200));
    expect(sold.total, 200 * 10 * 100);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(sheetShelf((await products.getProductById('p0'))!).stock, 40);
  });
}
