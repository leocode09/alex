import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/customer.dart';
import 'package:alex/models/customer_credit_entry.dart';
import 'package:alex/models/customer_payment_entry.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/customer_credit_repository.dart';
import 'package:alex/repositories/customer_payment_repository.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/bonus_engine.dart';
import 'package:alex/services/customer_ledger.dart';
import 'package:alex/services/sale_ledger_service.dart';
import 'package:alex/services/stock_reconciler.dart';
import 'package:alex/services/stock_sheet.dart';
import 'package:alex/services/sync_service.dart';

import 'ledger_fixture.dart';

/// A ledger whose inserts can fail, to exercise the stock rollback.
class _FailingSales extends SaleRepository {
  bool failInsert = false;

  @override
  Future<bool> insertSale(Sale sale) =>
      failInsert ? Future<bool>.value(false) : super.insertSale(sale);
}

/// A credit ledger that refuses lines whose id starts with [refusePrefix].
class _RefusingCredit extends CustomerCreditRepository {
  String? refusePrefix;

  @override
  Future<bool> insertEntry(CustomerCreditEntry entry) {
    final prefix = refusePrefix;
    if (prefix != null && entry.id.startsWith(prefix)) {
      return Future<bool>.value(false);
    }
    return super.insertEntry(entry);
  }
}

SaleItem _line(String productId, int qty, double price) => SaleItem(
      productId: productId,
      productName: productId.toUpperCase(),
      quantity: qty,
      price: price,
    );

SyncData _payload({
  List<Sale> sales = const [],
  List<CustomerPaymentEntry> payments = const [],
}) =>
    SyncData(
      products: const [],
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: sales,
      stores: const [],
      customerPayments: payments,
      deviceId: 'peer',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProductRepository products;
  late _FailingSales sales;
  late _RefusingCredit credit;
  late BonusEngine bonus;
  late SaleLedgerService service;

  Future<double> balance() async =>
      (await bonus.ledgerStats('c1')).creditBalance;

  setUp(() async {
    await resetLedgerStores();
    products = ProductRepository();
    sales = _FailingSales();
    credit = _RefusingCredit();
    bonus = BonusEngine(
      saleRepository: sales,
      creditRepository: credit,
      ruleService: FixedBonusRule(testRule),
    );
    service = SaleLedgerService(
      productRepository: products,
      saleRepository: sales,
      bonusEngine: bonus,
      syncTrigger: (_) {},
    );
    await products.insertProduct(testProduct('p1', stock: 50));
    await CustomerRepository().insertCustomer(
        Customer(id: 'c1', name: 'Aline', joinDate: DateTime(2026)));
  });

  group('sales-1: receipt edits and the bonus window', () {
    test(
        'an edit weeks later that leaves the paid spend alone never takes '
        'back a fairly earned bonus', () async {
      final day0 = DateTime.now().subtract(const Duration(days: 40));
      var now = day0;
      final engine = BonusEngine(
        saleRepository: sales,
        creditRepository: credit,
        ruleService: FixedBonusRule(testRule),
        clock: () => now,
      );
      final s1 = testSale('s1', total: 600, at: day0);
      final s2 =
          testSale('s2', total: 500, at: day0.add(const Duration(days: 3)));
      for (final s in [s1, s2]) {
        now = s.createdAt;
        await sales.insertSale(s);
        await engine.applyForNewSale(s);
      }
      expect((await engine.ledgerStats('c1')).totalBonusEarned, 50);

      // Day 20: a typo fixed in the item name.
      now = day0.add(const Duration(days: 20));
      final renamed = s2.withEditedItems([
        SaleItem(
            productId: 'p1', productName: 'Fixed', quantity: 1, price: 500),
      ]);
      await sales.updateSale(renamed);
      expect(await engine.adjustForEditedSale(s2, renamed), 0);

      // An added item: still judged in the window the sale was booked in
      // (s1 + s2 already crossed 1000 once, 1200 does not cross twice).
      final bigger = renamed.withEditedItems([
        SaleItem(
            productId: 'p1', productName: 'Fixed', quantity: 1, price: 600),
      ]);
      await sales.updateSale(bigger);
      expect(await engine.adjustForEditedSale(renamed, bigger), 0);
      expect((await engine.ledgerStats('c1')).totalBonusEarned, 50);
    });

    test('an edit that crosses a threshold in its own window grants it',
        () async {
      final sale = testSale('s1', total: 900, items: [_line('p1', 9, 100)]);
      await service.commitSale(sale);
      final result = await service.updateSaleItems(
          (await sales.getSaleById('s1'))!, [_line('p1', 11, 100)]);
      expect(result.sale.bonusEarned, 50);
      expect(await balance(), 50);
    });
  });

  group('sales-7: credit given back once across phones', () {
    test('two phones making the same edit return the credit once', () async {
      await bonus.recordManualAdjustment(customerId: 'c1', amount: 50);
      final sale =
          testSale('s1', total: 30, credit: 50, items: [_line('p1', 1, 80)]);
      await service.commitSale(sale);
      expect(await balance(), 0);

      final edited = sale.withEditedItems([_line('p1', 1, 30)]);
      // Phone A and phone B both shrink it from the same old copy.
      await bonus.adjustForEditedSale(sale, edited);
      await bonus.adjustForEditedSale(sale, edited);
      expect(await balance(), 20);
      expect(
        (await credit.entriesForCustomer('c1'))
            .where((e) => e.id.startsWith('edit-s1-'))
            .single
            .id,
        CreditEntryIds.edit('s1', 30),
      );
    });

    test('a delete after an edit returns only the credit still held', () async {
      await bonus.recordManualAdjustment(customerId: 'c1', amount: 50);
      final sale =
          testSale('s1', total: 30, credit: 50, items: [_line('p1', 1, 80)]);
      await service.commitSale(sale);
      final edited = sale.withEditedItems([_line('p1', 1, 30)]);
      await bonus.adjustForEditedSale(sale, edited);
      // The deleting phone still holds the copy from before the edit.
      await bonus.reverseForSale(sale);
      expect(await balance(), 50);
    });

    test('the ledger never lets one sale give back more than it took', () {
      CustomerCreditEntry line(String id, double amount) => CustomerCreditEntry(
            id: id,
            customerId: 'c1',
            type: CustomerCreditEntryType.redeem,
            amount: amount,
            saleId: 's1',
          );
      final stats = CustomerLedger.statsOf([
        CustomerCreditEntry(
          id: 'adj-1',
          customerId: 'c1',
          type: CustomerCreditEntryType.manualAdjustment,
          amount: 50,
        ),
        line('credit-s1', -50),
        // Phone A shrank it to 30, phone B deleted it, before syncing.
        line('edit-s1-c3000', 20),
        line('reversal-s1', 50),
      ]);
      expect(stats.creditBalance, 50);
      expect(stats.totalCreditRedeemed, 0);
    });
  });

  group('sales-8: customer record not on this phone', () {
    test('a delete still gives the credit back and marks the sale reversed',
        () async {
      await CustomerCreditRepository().insertEntry(CustomerCreditEntry(
        id: 'adj-ghost',
        customerId: 'ghost',
        type: CustomerCreditEntryType.manualAdjustment,
        amount: 40,
      ));
      final sale = testSale('s1',
          total: 60,
          credit: 40,
          customerId: 'ghost',
          items: [_line('p1', 1, 100)]);
      await service.commitSale(sale);
      expect((await bonus.ledgerStats('ghost')).creditBalance, 0);

      await service.deleteSale(sale);
      final entries = await credit.entriesForCustomer('ghost');
      expect(entries.any((e) => e.id == 'reversal-s1'), isTrue);
      expect((await bonus.ledgerStats('ghost')).creditBalance, 40);
    });

    test('an edit still gives back the credit it no longer uses', () async {
      await CustomerCreditRepository().insertEntry(CustomerCreditEntry(
        id: 'adj-ghost',
        customerId: 'ghost',
        type: CustomerCreditEntryType.manualAdjustment,
        amount: 40,
      ));
      final sale = testSale('s1',
          total: 60,
          credit: 40,
          customerId: 'ghost',
          items: [_line('p1', 1, 100)]);
      await service.commitSale(sale);
      await service.updateSaleItems(sale, [_line('p1', 1, 10)]);
      expect((await bonus.ledgerStats('ghost')).creditBalance, 30);
    });
  });

  group('sales-2: repaid money a receipt no longer needs', () {
    Future<Sale> payLater(double total) async {
      final sale = testSale('s1',
          total: total,
          paid: 0,
          method: kPaymentPayLater,
          items: [_line('p1', (total / 10).round(), 10)]);
      await service.commitSale(sale);
      return (await sales.getSaleById('s1'))!;
    }

    test('an edit below what was repaid keeps the difference as credit',
        () async {
      final sale = await payLater(100);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      final newItems = [_line('p1', 5, 10)];
      expect(await service.repaidCreditForEdit(sale, newItems), 10);

      final result = await service.updateSaleItems(sale, newItems);
      expect(result.sale.total, 50);
      expect(result.sale.amountPaid, 50);
      expect(result.repaidKeptAsCredit, 10);
      expect(await balance(), 10);

      // Saving the same lines again frees nothing more.
      final again = await service.updateSaleItems(result.sale, newItems);
      expect(again.repaidKeptAsCredit, 0);
      expect(await balance(), 10);
    });

    test('a delete keeps everything repaid as credit', () async {
      final sale = await payLater(100);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      expect(await service.repaidCreditForDelete(sale), 60);
      final result = await service.deleteSale(sale);
      expect(result.repaidKeptAsCredit, 60);
      expect(await balance(), 60);
      expect(
        (await credit.entriesForCustomer('c1')).map((e) => e.id),
        contains(CreditEntryIds.repaidKeptOnDelete('s1')),
      );
    });

    test('cash paid at the till is not turned into credit, repayments are',
        () async {
      final sale = Sale(
        id: 's1',
        items: [_line('p1', 10, 10)],
        total: 100,
        paymentMethod: kPaymentCash,
        employeeId: 'till',
        customerId: 'c1',
        cashReceived: 40,
        amountPaid: 40,
      );
      await service.commitSale(sale);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      final result = await service.deleteSale(sale);
      expect(result.repaidKeptAsCredit, 60);
      expect(await balance(), 60);
    });

    test('a receipt paid at the till frees nothing on an edit', () async {
      final sale = testSale('s1', total: 100, items: [_line('p1', 10, 10)]);
      await service.commitSale(sale);
      final result = await service.updateSaleItems(sale, [_line('p1', 5, 10)]);
      expect(result.repaidKeptAsCredit, 0);
      expect(await balance(), 0);
    });
  });

  group('review: repaid money is never paid out twice', () {
    Future<Sale> payLater(double total) async {
      final sale = testSale('s1',
          total: total,
          paid: 0,
          method: kPaymentPayLater,
          items: [_line('p1', (total / 10).round(), 10)]);
      await service.commitSale(sale);
      return (await sales.getSaleById('s1'))!;
    }

    Future<Sale> stored() async => (await sales.getSaleById('s1'))!;

    test(
        'shrink then grow: no reconcile, import or start-up repair counts '
        'the money kept as credit again', () async {
      await payLater(100);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      final shrunk =
          await service.updateSaleItems(await stored(), [_line('p1', 5, 10)]);
      expect(shrunk.repaidKeptAsCredit, 10);
      final grown =
          await service.updateSaleItems(await stored(), [_line('p1', 10, 10)]);
      expect(grown.sale.amountPaid, 50);

      await sales.reconcilePayments();
      final device =
          (await CustomerPaymentRepository().getAll()).single.deviceId;
      await sales.repairPaymentRows(deviceId: device);
      // A peer pushes the grown row back (imported rows reconcile with a
      // new timestamp).
      final peerRow = (await stored())
          .copyWith(updatedAt: DateTime.now().add(const Duration(minutes: 1)));
      await SyncService().importData(_payload(sales: [peerRow]));

      final row = await stored();
      expect(row.amountPaid, 50);
      expect(row.amountDue, 50);
      expect(await balance(), 10);
    });

    test(
        'part cash: shrink, grow, reconcile and delete give back only what '
        'was repaid', () async {
      final sale = Sale(
        id: 's1',
        items: [_line('p1', 10, 10)],
        total: 100,
        paymentMethod: kPaymentCash,
        employeeId: 'till',
        customerId: 'c1',
        cashReceived: 40,
        amountPaid: 40,
      );
      await service.commitSale(sale);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      final shrunk =
          await service.updateSaleItems(await stored(), [_line('p1', 7, 10)]);
      expect(shrunk.repaidKeptAsCredit, 30);
      await service.updateSaleItems(await stored(), [_line('p1', 10, 10)]);
      await sales.reconcilePayments();
      expect((await stored()).amountPaid, 70);

      expect(await service.repaidCreditForDelete(await stored()), 30);
      final deleted = await service.deleteSale(await stored());
      expect(deleted.repaidKeptAsCredit, 30);
      expect(await balance(), 60);
    });

    test('a repayment after a grow lets the same shrink keep credit again',
        () async {
      await payLater(100);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      await service.updateSaleItems(await stored(), [_line('p1', 5, 10)]);
      await service.updateSaleItems(await stored(), [_line('p1', 10, 10)]);
      await service.recordRepayment(customerId: 'c1', amount: 10);
      expect((await stored()).amountPaid, 60);
      // Same paid amount before and same new total as the first shrink.
      final again =
          await service.updateSaleItems(await stored(), [_line('p1', 5, 10)]);
      expect(again.repaidKeptAsCredit, 10);
      expect(await balance(), 20);
      expect((await stored()).amountPaid, 50);
    });

    test('an edit on phone A and a delete on phone B credit only the repaid',
        () async {
      await payLater(100);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      // Phone A shrinks it to 40 (keeps 20).
      final edited =
          await service.updateSaleItems(await stored(), [_line('p1', 4, 10)]);
      expect(edited.repaidKeptAsCredit, 20);
      // Phone B, offline with the copy from before the edit, deleted it and
      // kept its whole repaid part; its line arrives by sync.
      await credit.insertEntry(CustomerCreditEntry(
        id: CreditEntryIds.repaidKeptOnDelete('s1'),
        customerId: 'c1',
        type: CustomerCreditEntryType.manualAdjustment,
        amount: 60,
        saleId: 's1',
      ));
      expect(await balance(), 60);
      expect(await bonus.availableCredit('c1'), 60);
    });

    test('a delete after an edit on the same phone keeps only the rest',
        () async {
      await payLater(100);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      await service.updateSaleItems(await stored(), [_line('p1', 4, 10)]);
      final deleted = await service.deleteSale(await stored());
      expect(deleted.repaidKeptAsCredit, 40);
      expect(await balance(), 60);
    });

    test('the ledger caps a sale\'s kept repaid money at what was repaid', () {
      CustomerCreditEntry kept(String id, double amount) => CustomerCreditEntry(
            id: id,
            customerId: 'c1',
            type: CustomerCreditEntryType.manualAdjustment,
            amount: amount,
            saleId: 's1',
          );
      final entries = [
        kept('refund-s1-r6000-6000-4000', 20),
        kept('refund-s1', 60),
      ];
      expect(
        CustomerLedger.statsOf(entries, repaidBySale: {'s1': 60}).creditBalance,
        60,
      );
      // Payments not synced yet: not capped (they converge later).
      expect(
          CustomerLedger.statsOf(entries, repaidBySale: const {}).creditBalance,
          80);
    });

    test('two phones making the same spend-changing edit grant one bonus',
        () async {
      final sale = testSale('s1', total: 900, items: [_line('p1', 9, 100)]);
      await service.commitSale(sale);
      final base = (await stored());
      final edited = base.withEditedItems([_line('p1', 11, 100)]);
      // Phone A and phone B both edit the same synced copy offline.
      expect(await bonus.adjustForEditedSale(base, edited), 50);
      expect(await bonus.adjustForEditedSale(base, edited), 50);
      expect(await balance(), 50);
      expect(
        (await credit.entriesForCustomer('c1'))
            .where((e) => CreditEntryIds.isEditBonus(e, 's1')),
        hasLength(1),
      );
    });

    test('moving the spend back and forth writes a line per edit', () async {
      final sale = testSale('s1', total: 900, items: [_line('p1', 9, 100)]);
      await service.commitSale(sale);
      for (final qty in [11, 9, 11]) {
        // Each edit saves a new version of the receipt.
        await Future<void>.delayed(const Duration(milliseconds: 3));
        await service.updateSaleItems(await stored(), [_line('p1', qty, 100)]);
      }
      expect(
        (await credit.entriesForCustomer('c1'))
            .where((e) => CreditEntryIds.isEditBonus(e, 's1')),
        hasLength(3),
      );
      expect(await balance(), 50);
      expect((await stored()).bonusEarned, 50);
    });
  });

  group('sales-3: repaid receipts book added items as due', () {
    test('a part-paid card sale repaid in full', () async {
      final sale = Sale(
        id: 's1',
        items: [_line('p1', 10, 10)],
        total: 100,
        paymentMethod: kPaymentCard,
        employeeId: 'till',
        customerId: 'c1',
        amountPaid: 40,
      );
      await service.commitSale(sale);
      await service.recordRepayment(customerId: 'c1', amount: 60);
      final stored = (await sales.getSaleById('s1'))!;
      expect(stored.isPaidInFull, isTrue);

      final result =
          await service.updateSaleItems(stored, [_line('p1', 13, 10)]);
      expect(result.sale.total, 130);
      expect(result.sale.amountDue, 30);
    });
  });

  group('sales-5: overpayment credit', () {
    test('uses a deterministic id', () async {
      final outcome = await service.recordRepayment(
          customerId: 'c1', amount: 25, keepExtraAsCredit: true);
      expect(outcome.credited, 25);
      expect(outcome.warning, isNull);
      final id = outcome.payment.payment!.id;
      expect(
        (await credit.entriesForCustomer('c1')).single.id,
        CreditEntryIds.overpayment(id),
      );
    });

    test(
        'a failed credit line is a warning, not a failure: the payment '
        'stays recorded once', () async {
      final sale = testSale('s1',
          total: 100,
          paid: 0,
          method: kPaymentPayLater,
          items: [_line('p1', 10, 10)]);
      await service.commitSale(sale);
      credit.refusePrefix = 'adj-overpay-';
      final outcome = await service.recordRepayment(
          customerId: 'c1', amount: 120, keepExtraAsCredit: true);
      expect(outcome.warning, isNotNull);
      expect(outcome.credited, 0);
      expect((await sales.getSaleById('s1'))!.isPaidInFull, isTrue);
      expect(await CustomerPaymentRepository().getAll(), hasLength(1));
    });
  });

  group('sales-6: one change per receipt at a time', () {
    test('a double tap on Save moves the stock once', () async {
      final sale = testSale('s1', total: 100, items: [_line('p1', 1, 100)]);
      await service.commitSale(sale);
      expect((await products.getProductById('p1'))!.stock, 49);
      final lines = [_line('p1', 3, 100)];
      await Future.wait([
        service.updateSaleItems(sale, lines),
        service.updateSaleItems(sale, lines),
      ]);
      expect((await products.getProductById('p1'))!.stock, 47);
      expect((await sales.getSaleById('s1'))!.items.single.quantity, 3);
    });
  });

  group('stock-3 / data-03: rollback after a failed sale write', () {
    test(
        'logs a compensating movement, so peers, the reconciler and the '
        'stock sheet see no sale', () async {
      sales.failInsert = true;
      await expectLater(
        service.commitSale(testSale('s1',
            total: 300, customerId: null, items: [_line('p1', 3, 100)])),
        throwsA(isA<SaleLedgerException>()),
      );
      expect((await products.getProductById('p1'))!.stock, 50);
      final movements = await InventoryMovementRepository().getAllMovements();
      expect(movements.map((m) => m.reason).toSet(),
          {'sale', SaleLedgerService.rollbackReason});
      expect(movements.fold<int>(0, (sum, m) => sum + m.delta), 0);

      // A peer applying both as new movements ends where it started.
      final peer = StockReconciler.reconcile(
        currentStock: {'p1': 50},
        allMovements: movements,
        newMovementIds: {for (final m in movements) m.id},
      );
      expect(peer, isEmpty);

      final sheet = StockSheet.build(
        products: await products.getAllProducts(),
        movements: movements,
        now: DateTime.now(),
      );
      expect(sheet.soldToday, 0);
    });
  });

  group('data-02: the sale stock step holds the catalog lock', () {
    test('a catalog write queued during the step waits for the bucket refit',
        () async {
      await products.insertProduct(Product(
        id: 'pk',
        name: 'Pack product',
        price: 10,
        stock: 24,
        looseStock: 0,
        packages: [
          ProductPackage(
              id: 'box', name: 'Box', unitsPerPackage: 12, packageCount: 2),
        ],
      ));
      final sale = testSale('s1', total: 100, customerId: null, items: [
        SaleItem(
          productId: 'pk',
          productName: 'Box',
          quantity: 1,
          price: 100,
          packageId: 'box',
          packageName: 'Box',
          unitsPerPackage: 12,
        ),
      ]);
      final committing = service.commitSale(sale);
      // Queued behind the sale's stock step: it must find stock 12 with
      // one box left, not stock 12 with both boxes still in the buckets.
      final restocking = products.applyStockChanges({'pk': 1});
      await Future.wait([committing, restocking]);

      final p = (await products.getProductById('pk'))!;
      expect(p.stock, 13);
      expect(p.packages.single.packageCount, 1);
      expect(p.looseStock, 1);
    });

    test('runLocked keeps other catalog writers out until it finishes',
        () async {
      final order = <String>[];
      final gate = Completer<void>();
      final outer = products.runLocked(() async {
        order.add('locked');
        await gate.future;
        order.add('released');
      });
      final other =
          products.updateStock('p1', 49).then((_) => order.add('other'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(order, ['locked']);
      gate.complete();
      await Future.wait([outer, other]);
      expect(order, ['locked', 'released', 'other']);
    });
  });

  group('sync-1: payment-triggered reconcile never outranks newer rows', () {
    final t0 = DateTime.now().subtract(const Duration(hours: 2));

    Sale row(String id, {double paid = 0, DateTime? updatedAt, int qty = 10}) =>
        Sale(
          id: id,
          items: [_line('p1', qty, 10)],
          total: qty * 10.0,
          paymentMethod: kPaymentPayLater,
          employeeId: 'till',
          customerId: 'c1',
          amountPaid: paid,
          createdAt: t0,
          updatedAt: updatedAt ?? t0,
        );

    CustomerPaymentEntry payment(String id, String saleId, double amount,
            {String device = 'phone-a'}) =>
        CustomerPaymentEntry(
          id: id,
          customerId: 'c1',
          amount: amount,
          allocations: [
            PaymentAllocation(saleId: saleId, amount: amount, paidBefore: 0),
          ],
          deviceId: device,
          createdAt: t0.add(const Duration(minutes: 1)),
        );

    test(
        'a payment arriving before its receipt repairs the stale row '
        'without a new timestamp; the newer receipt still lands', () async {
      final repo = SaleRepository();
      await repo.upsertSalesFromSync([row('s1')], fromCloud: true);

      final sync = SyncService();
      await sync.importData(
        _payload(payments: [payment('pay-1', 's1', 50)]),
      );
      final repaired = (await repo.getSaleById('s1'))!;
      expect(repaired.amountPaid, 50);
      expect(repaired.updatedAt, t0);
      expect(await repo.getSalesNotBackedUp(), isEmpty);

      // Phone A's edited receipt (newer than the stale row, older than now).
      final edited = row('s1',
          paid: 50, qty: 8, updatedAt: t0.add(const Duration(minutes: 5)));
      await sync.importData(_payload(sales: [edited]));
      final stored = (await repo.getSaleById('s1'))!;
      expect(stored.total, 80);
      expect(stored.amountPaid, 50);
    });

    test('an imported row missing a known payment is raised and pushed',
        () async {
      final repo = SaleRepository();
      await CustomerPaymentRepository().insertEntry(payment('pay-1', 's1', 50));
      await SyncService().importData(_payload(sales: [row('s1')]));
      final stored = (await repo.getSaleById('s1'))!;
      expect(stored.amountPaid, 50);
      expect(stored.updatedAt.isAfter(t0), isTrue);
    });

    test('start-up repair stamps only rows of this phone\'s own payments',
        () async {
      final repo = SaleRepository();
      await repo
          .upsertSalesFromSync([row('mine'), row('theirs')], fromCloud: true);
      await CustomerPaymentRepository()
          .insertEntry(payment('pay-1', 'mine', 30, device: 'me'));
      await CustomerPaymentRepository()
          .insertEntry(payment('pay-2', 'theirs', 20, device: 'other'));

      final raised = await repo.repairPaymentRows(deviceId: 'me');
      expect(raised, hasLength(2));
      final mine = (await repo.getSaleById('mine'))!;
      final theirs = (await repo.getSaleById('theirs'))!;
      expect(mine.amountPaid, 30);
      expect(mine.updatedAt.isAfter(t0), isTrue);
      expect(theirs.amountPaid, 20);
      expect(theirs.updatedAt, t0);
    });

    test(
        'start-up repair with nothing cached reads only paid receipts '
        'and still repairs them', () async {
      final repo = SaleRepository();
      await repo.upsertSalesFromSync(
        [row('mine'), row('theirs'), for (var i = 0; i < 30; i++) row('x$i')],
        fromCloud: true,
      );
      await CustomerPaymentRepository()
          .insertEntry(payment('pay-1', 'mine', 30, device: 'me'));
      await CustomerPaymentRepository()
          .insertEntry(payment('pay-2', 'theirs', 20, device: 'other'));
      // A cold start: the ledger cache is empty, the database is not.
      SaleRepository.debugDropCache();

      final raised = await repo.repairPaymentRows(deviceId: 'me');
      expect(raised.map((s) => s.id), unorderedEquals(['mine', 'theirs']));
      expect(SaleRepository.debugLedgerCached, isFalse);
      final mine = (await repo.getSaleById('mine'))!;
      final theirs = (await repo.getSaleById('theirs'))!;
      expect(mine.amountPaid, 30);
      expect(mine.updatedAt.isAfter(t0), isTrue);
      expect(theirs.amountPaid, 20);
      expect(theirs.updatedAt, t0);
      expect((await repo.getAllSales()), hasLength(32));
    });

    test('the ledger loads whole and newest first across query pages',
        () async {
      final repo = SaleRepository();
      await repo.upsertSalesFromSync([
        for (var i = 0; i < 2500; i++)
          testSale('p$i',
              total: 10, at: t0.subtract(Duration(minutes: i)), customerId: null),
      ], fromCloud: true);
      SaleRepository.debugDropCache();
      final all = await repo.getAllSales();
      expect(all, hasLength(2500));
      expect(all.map((s) => s.id).toSet(), hasLength(2500));
      expect(all.first.id, 'p0');
      expect(all.last.id, 'p2499');
    });
  });
}
