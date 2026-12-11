import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/customer.dart';
import 'package:alex/models/customer_credit_entry.dart';
import 'package:alex/models/customer_payment_entry.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/services/customer_ledger.dart';

CustomerCreditEntry _e(
  String id,
  CustomerCreditEntryType type,
  double amount, {
  String customerId = 'c1',
  String? saleId,
  DateTime? at,
}) =>
    CustomerCreditEntry(
      id: id,
      customerId: customerId,
      type: type,
      amount: amount,
      saleId: saleId,
      createdAt: at ?? DateTime(2026, 12, 1),
    );

Sale _sale(
  String id, {
  double total = 100,
  double? paid,
  double credit = 0,
  String? customerId = 'c1',
}) =>
    Sale(
      id: id,
      items: [
        SaleItem(
            productId: 'p',
            productName: 'P',
            quantity: 1,
            price: total + credit),
      ],
      total: total,
      paymentMethod: 'Cash',
      employeeId: 'till',
      customerId: customerId,
      creditApplied: credit,
      amountPaid: paid,
      createdAt: DateTime(2026, 12, 1),
    );

void main() {
  group('CustomerLedger.statsOf', () {
    test('balance, bonus earned and credit redeemed come from the lines', () {
      final stats = CustomerLedger.statsOf([
        _e('adj-1', CustomerCreditEntryType.manualAdjustment, 20),
        _e('bonus-s1', CustomerCreditEntryType.bonus, 5, saleId: 's1'),
        _e('credit-s2', CustomerCreditEntryType.redeem, -8, saleId: 's2'),
        // A receipt edit gave 3 of that credit back.
        _e('edit-s2-1', CustomerCreditEntryType.redeem, 3, saleId: 's2'),
      ]);
      expect(stats.creditBalance, 20);
      expect(stats.totalBonusEarned, 5);
      expect(stats.totalCreditRedeemed, 5);
    });

    test('a deleted receipt (new lines) undoes its credit and bonus', () {
      final stats = CustomerLedger.statsOf([
        _e('adj-1', CustomerCreditEntryType.manualAdjustment, 10),
        _e('bonus-s1', CustomerCreditEntryType.bonus, 5, saleId: 's1'),
        _e('credit-s1', CustomerCreditEntryType.redeem, -3, saleId: 's1'),
        _e('reversal-bonus-s1', CustomerCreditEntryType.bonus, -5,
            saleId: 's1'),
        _e('reversal-s1', CustomerCreditEntryType.redeem, 3, saleId: 's1'),
      ]);
      expect(stats.creditBalance, 10);
      expect(stats.totalBonusEarned, 0);
      expect(stats.totalCreditRedeemed, 0);
    });

    test(
        'an older version\'s net reversal line is split back into credit '
        'returned and bonus taken', () {
      final stats = CustomerLedger.statsOf([
        _e('adj-1', CustomerCreditEntryType.manualAdjustment, 10),
        _e('bonus-s1', CustomerCreditEntryType.bonus, 5, saleId: 's1'),
        _e('credit-s1', CustomerCreditEntryType.redeem, -3, saleId: 's1'),
        // Older versions: credit back (3) minus bonus taken (5) = -2.
        _e('reversal-s1', CustomerCreditEntryType.manualAdjustment, -2,
            saleId: 's1'),
      ]);
      expect(stats.creditBalance, 10);
      expect(stats.totalBonusEarned, 0);
      expect(stats.totalCreditRedeemed, 0);
    });

    test('a line received twice counts once', () {
      final line = _e('bonus-s1', CustomerCreditEntryType.bonus, 5);
      expect(CustomerLedger.statsOf([line, line]).creditBalance, 5);
    });

    test(
        'two phones\' ledgers converge whatever the arrival order, while '
        'their stored counters disagree', () {
      // Phone A sold to the customer using 4 credit; phone B granted a
      // bonus. Each wrote the customer record from its own copy.
      final shared = _e('adj-1', CustomerCreditEntryType.manualAdjustment, 10);
      final fromA =
          _e('credit-sa', CustomerCreditEntryType.redeem, -4, saleId: 'sa');
      final fromB =
          _e('bonus-sb', CustomerCreditEntryType.bonus, 5, saleId: 'sb');
      final onA = CustomerLedger.statsOf([shared, fromA, fromB]);
      final onB = CustomerLedger.statsOf([fromB, shared, fromA]);
      expect(onA.creditBalance, onB.creditBalance);
      expect(onA.creditBalance, 11);
      expect(onA.totalBonusEarned, onB.totalBonusEarned);
      expect(onA.totalCreditRedeemed, onB.totalCreditRedeemed);

      // Last writer wins on the record: A's copy says 6, B's says 15.
      final storedA = Customer(id: 'c1', name: 'Aline', creditBalance: 6);
      final storedB = Customer(id: 'c1', name: 'Aline', creditBalance: 15);
      expect(CustomerLedger.withDerived(storedA, stats: onA).creditBalance, 11);
      expect(CustomerLedger.withDerived(storedB, stats: onB).creditBalance, 11);
    });

    test('statsByCustomer groups by customer', () {
      final stats = CustomerLedger.statsByCustomer([
        _e('a', CustomerCreditEntryType.bonus, 5, customerId: 'c1'),
        _e('b', CustomerCreditEntryType.bonus, 7, customerId: 'c2'),
      ]);
      expect(stats['c1']!.creditBalance, 5);
      expect(stats['c2']!.creditBalance, 7);
    });
  });

  group('spend', () {
    test('only paid money and credit count towards the bonus', () {
      expect(CustomerLedger.paidSpend(_sale('a', total: 100)), 100);
      expect(CustomerLedger.paidSpend(_sale('b', total: 100, paid: 0)), 0);
      expect(CustomerLedger.paidSpend(_sale('c', total: 100, paid: 40)), 40);
      expect(
        CustomerLedger.paidSpend(_sale('d', total: 90, paid: 0, credit: 10)),
        10,
      );
    });

    test(
        'withDerived keeps stored totals as the floor and raises them to '
        'what local sales show', () {
      final stored =
          Customer(id: 'c1', name: 'A', totalPurchases: 10, totalSpent: 500);
      final low = CustomerLedger.withDerived(stored,
          localSpend: (count: 2, spent: 120));
      expect(low.totalPurchases, 10);
      expect(low.totalSpent, 500);
      final high = CustomerLedger.withDerived(stored,
          localSpend: (count: 12, spent: 640));
      expect(high.totalPurchases, 12);
      expect(high.totalSpent, 640);
      // No ledger lines: no credit, whatever the stored copy says.
      expect(
        CustomerLedger.withDerived(stored.copyWith(creditBalance: 9))
            .creditBalance,
        0,
      );
    });
  });

  group('PaymentLedger.effectiveAmountPaid', () {
    PaymentAllocation a(double amount, double paidBefore) =>
        PaymentAllocation(saleId: 's', amount: amount, paidBefore: paidBefore);

    test('sequential payments: the second saw the first', () {
      final sale = _sale('s', total: 2000, paid: 1500);
      expect(
        PaymentLedger.effectiveAmountPaid(sale, [a(1000, 0), a(500, 1000)]),
        1500,
      );
    });

    test('concurrent payments on two phones both count', () {
      // The row that won last-writer-wins only knows phone B's 500.
      final sale = _sale('s', total: 2000, paid: 500);
      expect(
        PaymentLedger.effectiveAmountPaid(sale, [a(1000, 0), a(500, 0)]),
        1500,
      );
    });

    test('keeps an up-front part and never passes the total', () {
      final sale = _sale('s', total: 1000, paid: 300);
      expect(PaymentLedger.effectiveAmountPaid(sale, [a(400, 300)]), 700);
      expect(
        PaymentLedger.effectiveAmountPaid(sale, [a(600, 300), a(600, 300)]),
        1000,
      );
    });

    test('never lowers a row an older phone raised without an entry', () {
      final sale = _sale('s', total: 1000, paid: 900);
      expect(PaymentLedger.effectiveAmountPaid(sale, [a(200, 0)]), 900);
    });

    test('collected: up-front money of the day plus repayments of the day', () {
      final day = DateTime(2026, 12, 1);
      final next = DateTime(2026, 12, 2);
      final paidNow = _sale('cash', total: 100);
      final payLater = _sale('later', total: 200, paid: 50);
      final payment = CustomerPaymentEntry(
        id: 'pay-1',
        customerId: 'c1',
        amount: 50,
        creditedAmount: 5,
        allocations: const [
          PaymentAllocation(saleId: 'later', amount: 50, paidBefore: 0),
        ],
        deviceId: 'A',
        createdAt: DateTime(2026, 12, 1, 15),
      );
      expect(
        PaymentLedger.collectedIn(
          sales: [paidNow, payLater],
          payments: [payment],
          start: day,
          end: next,
        ),
        // 100 cash + 0 up-front on the Pay Later sale + 55 repaid.
        155,
      );
    });
  });

  test('payment entries round-trip and ride in the sync envelope', () {
    final entry = CustomerPaymentEntry(
      id: 'pay-1',
      customerId: 'c1',
      amount: 30,
      allocations: const [
        PaymentAllocation(saleId: 's1', amount: 30, paidBefore: 10),
      ],
      deviceId: 'A',
      createdAt: DateTime(2026, 12, 1),
    );
    final data = SyncData(
      products: const [],
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      customerPayments: [entry],
      deviceId: 'A',
    );
    final back = SyncData.fromJson(data.toJson());
    expect(back.customerPayments.single.allocations.single.paidBefore, 10);
    expect(back.records().single.collection, SyncCollections.customerPayments);
    expect(
        SyncCollections.appendOnly, contains(SyncCollections.customerPayments));
    // An older payload (no key) still parses.
    final legacy = data.toJson()..remove('customerPayments');
    expect(SyncData.fromJson(legacy).customerPayments, isEmpty);
  });
}
