import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/customer_payment_entry.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/customer_payment_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/sync_service.dart';

import '../services/ledger_fixture.dart';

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
      deviceId: 'phone-b',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SaleRepository sales;
  late CustomerPaymentRepository payments;

  setUp(() async {
    await resetLedgerStores();
    sales = SaleRepository();
    payments = CustomerPaymentRepository();
  });
  tearDown(SyncService.debugResetPeerImports);

  group('recordCustomerPayment', () {
    test('pays the oldest unpaid sale first and reports the leftover',
        () async {
      await sales.insertSale(
          testSale('new', total: 100, paid: 0, at: DateTime(2026, 12, 3)));
      await sales.insertSale(
          testSale('old', total: 50, paid: 10, at: DateTime(2026, 12, 1)));
      await sales
          .insertSale(testSale('paid', total: 70, at: DateTime(2026, 11, 1)));

      final result = await sales.recordCustomerPayment(
        customerId: 'c1',
        amount: 200,
      );
      expect(result.totalApplied, 140);
      expect(result.leftover, 60);
      expect(result.updatedSales.map((s) => s.id), ['old', 'new']);
      expect((await sales.getSaleById('old'))!.isPaidInFull, isTrue);
      expect((await sales.getSaleById('new'))!.amountPaid, 100);

      final entry = (await payments.getAll()).single;
      expect(entry.amount, 140);
      expect(entry.creditedAmount, 0);
      expect(entry.saleIds, ['old', 'new']);
      expect(entry.allocations.first.paidBefore, 10);
      expect(entry.deviceId, isNotEmpty);
    });

    test(
        'honours the saleId restriction and can record the leftover as '
        'credit', () async {
      await sales.insertSale(
          testSale('a', total: 100, paid: 0, at: DateTime(2026, 12, 1)));
      await sales.insertSale(
          testSale('b', total: 100, paid: 0, at: DateTime(2026, 12, 2)));
      final result = await sales.recordCustomerPayment(
        customerId: 'c1',
        amount: 130,
        saleId: 'b',
        keepLeftoverAsCredit: true,
      );
      expect(result.updatedSales.single.id, 'b');
      expect(result.leftover, 30);
      expect((await sales.getSaleById('a'))!.amountPaid, 0);
      expect(result.payment!.creditedAmount, 30);
      expect(result.payment!.collected, 130);
    });

    test('nothing due and nothing kept: no entry', () async {
      final result =
          await sales.recordCustomerPayment(customerId: 'c1', amount: 20);
      expect(result.didApplyAnything, isFalse);
      expect(result.leftover, 20);
      expect(await payments.getAll(), isEmpty);
    });
  });

  group('concurrent repayments', () {
    final sync = SyncService();

    Future<CustomerPaymentEntry> phoneBPayment() async => CustomerPaymentEntry(
          id: 'pay-from-b',
          customerId: 'c1',
          amount: 500,
          allocations: const [
            PaymentAllocation(saleId: 'debt', amount: 500, paidBefore: 0),
          ],
          deviceId: 'phone-b',
          createdAt: DateTime.now(),
        );

    Sale phoneBRow(Sale base) => base.copyWith(
          amountPaid: 500,
          updatedAt: DateTime.now().add(const Duration(minutes: 1)),
        );

    test('two phones repaying the same receipt both keep their payment',
        () async {
      final base = testSale('debt',
          total: 2000, paid: 0, method: 'Pay Later', at: DateTime(2026, 12, 1));
      await sales.insertSale(base);
      // Phone A (this one) records 1000.
      await sales.recordCustomerPayment(customerId: 'c1', amount: 1000);
      expect((await sales.getSaleById('debt'))!.amountPaid, 1000);

      // Phone B recorded 500 on its own copy; its newer row wins
      // last-writer-wins, but the payment log keeps both.
      final result = await sync.importData(_payload(
        sales: [phoneBRow(base)],
        payments: [await phoneBPayment()],
      ));
      expect(result.success, isTrue);
      expect((await sales.getSaleById('debt'))!.amountPaid, 1500);

      // Importing the same again changes nothing.
      final again = await sync.importData(_payload(
        payments: [await phoneBPayment()],
      ));
      expect(again.changed, isFalse);
      expect((await sales.getSaleById('debt'))!.amountPaid, 1500);
    });

    test('the row and the entry may arrive separately', () async {
      final base = testSale('debt',
          total: 2000, paid: 0, method: 'Pay Later', at: DateTime(2026, 12, 1));
      await sales.insertSale(base);
      await sales.recordCustomerPayment(customerId: 'c1', amount: 1000);

      // Phone B's row first: it is raised back to this phone's payment.
      await sync.importData(_payload(sales: [phoneBRow(base)]));
      expect((await sales.getSaleById('debt'))!.amountPaid, 1000);

      // Then its payment entry.
      await sync.importData(_payload(payments: [await phoneBPayment()]));
      expect((await sales.getSaleById('debt'))!.amountPaid, 1500);
    });
  });
}
