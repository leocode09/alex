import 'package:alex/models/customer.dart';
import 'package:alex/models/customer_credit_entry.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/customer_credit_repository.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/services/bonus_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late CustomerRepository customers;
  late CustomerCreditRepository credit;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    customers = CustomerRepository();
    credit = CustomerCreditRepository();
    await customers.replaceAllCustomers(const []);
    await credit.replaceAll(const []);
  });

  Sale sale({double credit = 0}) => Sale(
        id: 'sale1',
        items: [
          SaleItem(productId: 'p', productName: 'P', quantity: 1, price: 50),
        ],
        total: 50 - credit,
        paymentMethod: 'Cash',
        employeeId: 'till',
        customerId: 'c1',
        creditApplied: credit,
      );

  test('deleting a sale returns its credit, takes back its bonus, and lowers '
      'the totals once', () async {
    await customers.insertCustomer(Customer(
      id: 'c1',
      name: 'Aline',
      creditBalance: 12, // 10 left + a 5 bonus from this sale - 3 spent
      totalBonusEarned: 5,
      totalCreditRedeemed: 3,
      totalPurchases: 4,
      totalSpent: 200,
      joinDate: DateTime(2026),
    ));
    await credit.insertEntry(CustomerCreditEntry(
      id: 'bonus-sale1',
      customerId: 'c1',
      type: CustomerCreditEntryType.bonus,
      amount: 5,
      saleId: 'sale1',
      createdAt: DateTime(2026, 12, 1),
    ));

    final engine = BonusEngine(
      customerRepository: customers,
      creditRepository: credit,
    );
    final s = sale(credit: 3);
    final after = (await engine.reverseForSale(s))!;
    expect(after.creditBalance, 10); // +3 returned, -5 bonus
    expect(after.totalBonusEarned, 0);
    expect(after.totalCreditRedeemed, 0);
    expect(after.totalPurchases, 3);
    expect(after.totalSpent, 150);

    final again = (await engine.reverseForSale(s))!;
    expect(again.creditBalance, 10);
    expect(again.totalPurchases, 3);
  });

  test('a sale without a customer changes nothing', () async {
    final engine = BonusEngine(
      customerRepository: customers,
      creditRepository: credit,
    );
    final s = Sale(
      id: 'x',
      items: const [],
      total: 0,
      paymentMethod: 'Cash',
      employeeId: 'till',
    );
    expect(await engine.reverseForSale(s), isNull);
  });
}
