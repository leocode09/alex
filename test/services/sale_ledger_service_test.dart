import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/customer.dart';
import 'package:alex/models/customer_credit_entry.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/customer_credit_repository.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/bonus_engine.dart';
import 'package:alex/services/sale_ledger_service.dart';

import 'ledger_fixture.dart';

/// A ledger whose writes fail, to exercise the stock rollback.
class _FailingSales extends SaleRepository {
  bool failInsert = false;
  bool failUpdate = false;
  bool failDelete = false;

  /// The next this many row updates fail.
  int failNextUpdates = 0;

  @override
  Future<bool> insertSale(Sale sale) =>
      failInsert ? Future<bool>.value(false) : super.insertSale(sale);

  @override
  Future<bool> updateSale(Sale updatedSale) {
    if (failNextUpdates > 0) {
      failNextUpdates--;
      return Future<bool>.value(false);
    }
    return failUpdate
        ? Future<bool>.value(false)
        : super.updateSale(updatedSale);
  }

  @override
  Future<bool> deleteSale(String id) =>
      failDelete ? Future<bool>.value(false) : super.deleteSale(id);
}

SaleItem _line(String productId, int qty, double price) => SaleItem(
      productId: productId,
      productName: productId.toUpperCase(),
      quantity: qty,
      price: price,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProductRepository products;
  late _FailingSales sales;
  late BonusEngine bonus;
  late SaleLedgerService service;
  late List<String> syncReasons;

  Future<int> stockOf(String id) async =>
      (await products.getProductById(id))!.stock;

  setUp(() async {
    await resetLedgerStores();
    products = ProductRepository();
    sales = _FailingSales();
    bonus = BonusEngine(
      saleRepository: sales,
      ruleService: FixedBonusRule(testRule),
    );
    syncReasons = <String>[];
    service = SaleLedgerService(
      productRepository: products,
      saleRepository: sales,
      bonusEngine: bonus,
      syncTrigger: syncReasons.add,
    );
    await products.insertProduct(testProduct('p1', stock: 10));
    await products.insertProduct(testProduct('p2', stock: 5));
    await CustomerRepository().insertCustomer(
        Customer(id: 'c1', name: 'Aline', joinDate: DateTime(2026)));
  });

  test('stock deltas: positive goes back into stock', () {
    final deltas = SaleLedgerService.stockDeltas(
      oldItems: [_line('p1', 3, 1), _line('p2', 1, 1)],
      newItems: [_line('p1', 1, 1), _line('p3', 2, 1)],
    );
    expect(deltas, {'p1': 2, 'p2': 1, 'p3': -2});
  });

  group('commitSale', () {
    test(
        'deducts stock, saves the sale, spends credit and stamps the '
        'customer snapshots', () async {
      await bonus.recordManualAdjustment(customerId: 'c1', amount: 40);
      final sale =
          testSale('s1', total: 160, credit: 40, items: [_line('p1', 2, 100)]);
      final result = await service.commitSale(sale);
      expect(result.customerWarning, isNull);
      expect(await stockOf('p1'), 8);
      final saved = (await sales.getSaleById('s1'))!;
      expect(saved.customerCreditBalanceAfter, 0);
      expect(saved.customerTotalSpentAfter, 200);
      expect((await bonus.ledgerStats('c1')).creditBalance, 0);
      expect(syncReasons, ['sale_created']);
    });

    test('Pay Later keeps the whole total due', () async {
      final sale = testSale('later',
          total: 200,
          paid: 0,
          method: 'Pay Later',
          items: [_line('p1', 2, 100)]);
      await service.commitSale(sale);
      expect((await sales.getSaleById('later'))!.amountDue, 200);
    });

    test(
        'refuses credit the customer no longer has, before touching '
        'stock', () async {
      final sale =
          testSale('s1', total: 50, credit: 50, items: [_line('p1', 1, 100)]);
      await expectLater(
        service.commitSale(sale),
        throwsA(isA<SaleLedgerException>()),
      );
      expect(await stockOf('p1'), 10);
      expect(await sales.getSaleById('s1'), isNull);
    });

    test('puts the stock back when the sale cannot be saved', () async {
      sales.failInsert = true;
      final sale = testSale('s1', total: 300, items: [_line('p1', 3, 100)]);
      await expectLater(
        service.commitSale(sale),
        throwsA(isA<SaleLedgerException>()),
      );
      expect(await stockOf('p1'), 10);
      expect(syncReasons, isEmpty);
    });

    test('gives the credit back when the sale cannot be saved', () async {
      await bonus.recordManualAdjustment(customerId: 'c1', amount: 40);
      sales.failInsert = true;
      final sale =
          testSale('s1', total: 160, credit: 40, items: [_line('p1', 2, 100)]);
      await expectLater(
        service.commitSale(sale),
        throwsA(isA<SaleLedgerException>()),
      );
      expect((await bonus.ledgerStats('c1')).creditBalance, 40);
    });

    test(
        'records the credit spent even when the customer record is not on '
        'this phone', () async {
      await CustomerCreditRepository().insertEntry(CustomerCreditEntry(
        id: 'adj-ghost',
        customerId: 'ghost',
        type: CustomerCreditEntryType.manualAdjustment,
        amount: 40,
      ));
      final sale = testSale('s1',
          total: 160,
          credit: 40,
          customerId: 'ghost',
          items: [_line('p1', 2, 100)]);
      await service.commitSale(sale);
      expect((await bonus.ledgerStats('ghost')).creditBalance, 0);
    });
  });

  group('updateSaleItems', () {
    test('moves stock by the difference and returns unused credit', () async {
      await bonus.recordManualAdjustment(customerId: 'c1', amount: 150);
      final sale =
          testSale('s1', total: 150, credit: 150, items: [_line('p1', 3, 100)]);
      await service.commitSale(sale);
      expect(await stockOf('p1'), 7);

      final result = await service.updateSaleItems(
        (await sales.getSaleById('s1'))!,
        [_line('p1', 1, 100)],
      );
      expect(await stockOf('p1'), 9);
      expect(result.sale.total, 0);
      expect(result.sale.creditApplied, 100);
      // 150 - 150 spent + 50 returned.
      expect((await bonus.ledgerStats('c1')).creditBalance, 50);
    });

    test('edits the stored row, keeping a repayment synced in meanwhile',
        () async {
      final page = testSale('s1',
          total: 200,
          paid: 0,
          method: kPaymentPayLater,
          items: [_line('p1', 2, 100)]);
      await service.commitSale(page);
      await service.recordRepayment(customerId: 'c1', amount: 50);

      // The receipt page still holds the copy from before the payment.
      final result = await service.updateSaleItems(page, [_line('p1', 1, 100)]);
      expect(result.sale.total, 100);
      expect(result.sale.amountPaid, 50);
      expect(await stockOf('p1'), 9);
    });

    test('puts the stock back when the receipt cannot be saved', () async {
      final sale = testSale('s1', total: 300, items: [_line('p1', 3, 100)]);
      await service.commitSale(sale);
      sales.failUpdate = true;
      await expectLater(
        service
            .updateSaleItems(sale, [_line('p1', 1, 100), _line('p2', 2, 10)]),
        throwsA(isA<SaleLedgerException>()),
      );
      expect(await stockOf('p1'), 7);
      expect(await stockOf('p2'), 5);
    });
  });

  group('deleteSale', () {
    test('restocks, reverses the customer and counts missing products',
        () async {
      await bonus.recordManualAdjustment(customerId: 'c1', amount: 20);
      final sale = testSale('s1', total: 210, credit: 20, items: [
        _line('p1', 2, 100),
        _line('gone', 1, 30),
      ]);
      // A product that no longer exists cannot be deducted: sell p1 only,
      // then add the gone line to the stored receipt.
      await service.commitSale(
          testSale('s1', total: 180, credit: 20, items: [_line('p1', 2, 100)]));
      await sales.updateSale(sale);
      expect(await stockOf('p1'), 8);

      final result = await service.deleteSale(sale);
      expect(result.missingProducts, 1);
      expect(await stockOf('p1'), 10);
      expect(await sales.getSaleById('s1'), isNull);
      expect((await bonus.ledgerStats('c1')).creditBalance, 20);
      expect(syncReasons.last, 'receipt_deleted');
    });

    test('puts the stock back when the delete fails', () async {
      final sale = testSale('s1', total: 200, items: [_line('p1', 2, 100)]);
      await service.commitSale(sale);
      sales.failDelete = true;
      await expectLater(
        service.deleteSale(sale),
        throwsA(isA<SaleLedgerException>()),
      );
      expect(await stockOf('p1'), 8);
      expect(await sales.getSaleById('s1'), isNotNull);
    });
  });

  group('cloud-only receipts', () {
    test('edits and deletes of a receipt not on this phone change nothing',
        () async {
      final sale = testSale('cloud', total: 200, items: [_line('p1', 2, 100)]);
      await expectLater(
        service.updateSaleItems(sale, [_line('p1', 1, 100)]),
        throwsA(isA<SaleLedgerException>()),
      );
      await expectLater(
        service.deleteSale(sale),
        throwsA(isA<SaleLedgerException>()),
      );
      await expectLater(
        service.updateSaleDetails(sale, sale.withPaymentMethod('Card')),
        throwsA(isA<SaleLedgerException>()),
      );
      expect(await stockOf('p1'), 10);
      expect(await sales.getSaleById('cloud'), isNull);
    });
  });

  group('updateSaleDetails', () {
    test('moves a paid sale between paid methods', () async {
      final sale = testSale('s1', total: 100, items: [_line('p1', 1, 100)]);
      await service.commitSale(sale);
      final result =
          await service.updateSaleDetails(sale, sale.withPaymentMethod('Card'));
      expect(result.sale.paymentMethod, 'Card');
      expect(result.sale.isPaidInFull, isTrue);
      expect(syncReasons.last, 'receipt_details_updated');
    });

    test('a paid sale is never moved to Pay Later', () async {
      // Looks paid, but may hold a repayment an older version made with
      // no payment log entry: Pay Later would book it due again.
      final sale = testSale('s1', total: 100, items: [_line('p1', 1, 100)]);
      await service.commitSale(sale);
      await expectLater(
        service.updateSaleDetails(
            sale, sale.copyWith(paymentMethod: kPaymentPayLater)),
        throwsA(isA<SaleLedgerException>()),
      );
      final stored = (await sales.getSaleById('s1'))!;
      expect(stored.paymentMethod, 'Cash');
      expect(stored.amountDue, 0);
    });

    test('applies the edit onto the stored row', () async {
      final page = testSale('s1',
          total: 100,
          paid: 0,
          method: kPaymentPayLater,
          items: [_line('p1', 1, 100)]);
      await service.commitSale(page);
      await service.recordRepayment(customerId: 'c1', amount: 100);

      // The dialog was built from the copy before the repayment; only the
      // date changed, so the stored payment is kept.
      final moved = DateTime(2026, 3, 4, 10, 30);
      final result =
          await service.updateSaleDetails(page, page.copyWith(createdAt: moved));
      expect(result.sale.createdAt, moved);
      expect(result.sale.amountPaid, 100);
    });

    test('moving the customer moves the purchase between their totals',
        () async {
      await CustomerRepository().insertCustomer(
          Customer(id: 'c2', name: 'Bosco', joinDate: DateTime(2026)));
      final sale = testSale('s1', total: 100, items: [_line('p1', 1, 100)]);
      await service.commitSale(sale);
      expect((await CustomerRepository().getCustomerById('c1'))!.totalSpent,
          100);

      await service.updateSaleDetails(
        sale,
        sale.copyWith(customerId: 'c2', customerNameSnapshot: 'Bosco'),
      );
      final c1 = (await CustomerRepository().getCustomerById('c1'))!;
      final c2 = (await CustomerRepository().getCustomerById('c2'))!;
      expect(c1.totalPurchases, 0);
      expect(c1.totalSpent, 0);
      expect(c2.totalPurchases, 1);
      expect(c2.totalSpent, 100);
    });

    test('a receipt that earned a bonus keeps its customer', () async {
      await CustomerRepository().insertCustomer(
          Customer(id: 'c2', name: 'Bosco', joinDate: DateTime(2026)));
      final sale = testSale('s1', total: 1000, items: [_line('p1', 10, 100)]);
      final committed = await service.commitSale(sale);
      expect(committed.sale.bonusEarned, 50);

      await expectLater(
        service.updateSaleDetails(
            committed.sale, committed.sale.copyWith(customerId: 'c2')),
        throwsA(isA<SaleLedgerException>()),
      );
      expect((await sales.getSaleById('s1'))!.customerId, 'c1');
      expect(await service.canChangeCustomer(committed.sale), isFalse);
    });
  });

  group('recordRepayment', () {
    test('repairs a sale row that could not be written at once', () async {
      final sale = testSale('s1',
          total: 100,
          paid: 0,
          method: kPaymentPayLater,
          items: [_line('p1', 1, 100)]);
      await service.commitSale(sale);
      sales.failNextUpdates = 1;
      await service.recordRepayment(customerId: 'c1', amount: 100);
      expect((await sales.getSaleById('s1'))!.isPaidInFull, isTrue);
    });
  });
}
