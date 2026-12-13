import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/customer.dart';
import 'package:alex/models/customer_credit_entry.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/customer_credit_repository.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/bonus_engine.dart';
import 'package:alex/services/bonus_rule_service.dart';
import 'package:alex/services/sale_ledger_service.dart';

import 'ledger_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CustomerRepository customers;
  late CustomerCreditRepository credit;
  late SaleRepository sales;

  BonusEngine engine([BonusRule rule = testRule]) => BonusEngine(
        customerRepository: customers,
        creditRepository: credit,
        saleRepository: sales,
        ruleService: FixedBonusRule(rule),
      );

  /// Saves [sale] and applies its customer side, like checkout does.
  Future<BonusApplicationResult?> sell(Sale sale,
      [BonusRule rule = testRule]) async {
    expect(await sales.insertSale(sale), isTrue);
    return engine(rule).applyForNewSale(sale);
  }

  Future<List<CustomerCreditEntry>> bonusLines() async => [
        for (final e in await credit.entriesForCustomer('c1'))
          if (e.type == CustomerCreditEntryType.bonus) e,
      ];

  setUp(() async {
    await resetLedgerStores();
    customers = CustomerRepository();
    credit = CustomerCreditRepository();
    sales = SaleRepository();
    await customers.insertCustomer(
        Customer(id: 'c1', name: 'Aline', joinDate: DateTime(2026)));
  });

  test(
      'crossing the threshold grants one bonus; the next sale in the '
      'window grants none until the next threshold', () async {
    final first = (await sell(testSale('s1', total: 600)))!;
    expect(first.bonusEarned, 0);
    final second = (await sell(testSale('s2', total: 500)))!;
    expect(second.bonusEarned, 50);
    expect(second.creditBalanceAfter, 50);
    final third = (await sell(testSale('s3', total: 300)))!;
    expect(third.bonusEarned, 0);
    expect((await bonusLines()).single.id, 'bonus-s2');
  });

  test('one sale crossing two thresholds gets both in one line', () async {
    final result = (await sell(testSale('big', total: 2100)))!;
    expect(result.bonusEarned, 100);
    expect((await bonusLines()).single.amount, 100);
  });

  test('applying the same sale twice never grants twice', () async {
    final sale = testSale('s1', total: 1200);
    await sell(sale);
    await engine().applyForNewSale(sale);
    expect((await bonusLines()).length, 1);
    expect((await engine().ledgerStats('c1')).creditBalance, 50);
  });

  test('a disabled rule grants nothing', () async {
    final result = (await sell(
      testSale('s1', total: 5000),
      testRule.copyWith(enabled: false),
    ))!;
    expect(result.bonusEarned, 0);
    expect(await bonusLines(), isEmpty);
  });

  test('unpaid Pay Later spend earns no bonus until it is paid', () async {
    final result = (await sell(
      testSale('later', total: 1500, paid: 0, method: 'Pay Later'),
    ))!;
    expect(result.bonusEarned, 0);
    expect(await bonusLines(), isEmpty);

    final outcome = await SaleLedgerService(
      saleRepository: sales,
      bonusEngine: engine(),
      syncTrigger: (_) {},
    ).recordRepayment(customerId: 'c1', amount: 1500);
    expect(outcome.bonusGranted, 50);
    final line = (await bonusLines()).single;
    expect(line.id, startsWith('bonus-pay-'));
    expect(line.saleId, 'later');
  });

  test('partly paid spend counts only the paid part', () async {
    final result = (await sell(testSale('part', total: 1500, paid: 900)))!;
    expect(result.bonusEarned, 0);
  });

  test(
      'checkout credit is a ledger line and the stored copy follows the '
      'ledger', () async {
    await engine().recordManualAdjustment(customerId: 'c1', amount: 30);
    final result = (await sell(testSale('s1', total: 80, credit: 20)))!;
    expect(result.creditBalanceAfter, 10);
    final stored = (await customers.getCustomerById('c1'))!;
    expect(stored.creditBalance, 10);
    expect(stored.totalCreditRedeemed, 20);
    expect(stored.totalPurchases, 1);
    expect(stored.totalSpent, 100);
  });

  test('a manual adjustment changes only the credit balance', () async {
    final updated = (await engine()
        .recordManualAdjustment(customerId: 'c1', amount: 25, reason: 'Gift'))!;
    expect(updated.creditBalance, 25);
    expect(updated.totalBonusEarned, 0);
    expect(updated.totalCreditRedeemed, 0);
    expect(updated.totalPurchases, 0);
  });

  test(
      'an edit below the threshold takes back the bonus the sale earned; '
      'returned credit lowers credit redeemed', () async {
    await engine().recordManualAdjustment(customerId: 'c1', amount: 100);
    final old = testSale('s1', total: 1100, credit: 100);
    await sell(old);
    expect((await engine().ledgerStats('c1')).creditBalance, 50);

    // One line removed: subtotal 900, so the 100 credit stays but the
    // threshold is no longer reached.
    final edited = old.withEditedItems([
      SaleItem(productId: 'p1', productName: 'P1', quantity: 1, price: 900),
    ]);
    expect(await sales.updateSale(edited), isTrue);
    final delta = await engine().adjustForEditedSale(old, edited);
    expect(delta, -50);
    final stats = await engine().ledgerStats('c1');
    expect(stats.creditBalance, 0);
    expect(stats.totalBonusEarned, 0);
    expect((await customers.getCustomerById('c1'))!.totalSpent, 900);

    // Shrinking below the credit returns part of it.
    final smaller = edited.withEditedItems([
      SaleItem(productId: 'p1', productName: 'P1', quantity: 1, price: 60),
    ]);
    expect(await sales.updateSale(smaller), isTrue);
    await engine().adjustForEditedSale(edited, smaller);
    final after = await engine().ledgerStats('c1');
    expect(after.creditBalance, 40);
    expect(after.totalCreditRedeemed, 60);
  });

  test(
      'deleting a sale returns its credit, takes back its bonus and lowers '
      'the totals, once', () async {
    await engine().recordManualAdjustment(customerId: 'c1', amount: 10);
    final sale = testSale('s1', total: 1097, credit: 3);
    await sell(sale);
    expect((await engine().ledgerStats('c1')).creditBalance, 57);

    expect(await sales.deleteSale('s1'), isTrue);
    final after = (await engine().reverseForSale(sale))!;
    expect(after.creditBalance, 10);
    expect(after.totalBonusEarned, 0);
    expect(after.totalCreditRedeemed, 0);
    expect(after.totalPurchases, 0);
    expect(after.totalSpent, 0);

    final again = (await engine().reverseForSale(sale))!;
    expect(again.creditBalance, 10);
    expect(
      (await credit.entriesForCustomer('c1'))
          .where((e) => e.id.startsWith('reversal-'))
          .length,
      2,
    );
  });

  test('a sale without a customer changes nothing', () async {
    final sale = testSale('x', total: 10, customerId: null);
    expect(await engine().applyForNewSale(sale), isNull);
    expect(await engine().reverseForSale(sale), isNull);
  });
}
