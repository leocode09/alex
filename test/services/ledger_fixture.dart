import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show inMemoryDatabasePath;

import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/customer_credit_repository.dart';
import 'package:alex/repositories/customer_payment_repository.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/bonus_rule_service.dart';
import 'package:alex/services/db/app_database.dart';

/// Empties every store the sale / customer ledgers touch: an in-memory
/// SQLite sales ledger and empty blob collections.
Future<void> resetLedgerStores() async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  await AppDatabase.instance.debugReset(path: inMemoryDatabasePath);
  SaleRepository.debugReset();
  await CustomerRepository().replaceAllCustomers(const []);
  await CustomerCreditRepository().replaceAll(const []);
  await CustomerPaymentRepository().replaceAll(const []);
  await ProductRepository().replaceAllProducts(const []);
  await InventoryMovementRepository().replaceAllMovements(const []);
}

/// A bonus rule fixed by the test instead of read from prefs.
class FixedBonusRule extends BonusRuleService {
  FixedBonusRule(this.rule);
  final BonusRule rule;

  @override
  Future<BonusRule> load() async => rule;
}

const BonusRule testRule = BonusRule(
  enabled: true,
  windowDays: 7,
  thresholdAmount: 1000,
  bonusAmount: 50,
);

Sale testSale(
  String id, {
  required double total,
  double? paid,
  double credit = 0,
  String? customerId = 'c1',
  String method = 'Cash',
  DateTime? at,
  List<SaleItem>? items,
}) =>
    Sale(
      id: id,
      items: items ??
          [
            SaleItem(
              productId: 'p1',
              productName: 'P1',
              quantity: 1,
              price: total + credit,
            ),
          ],
      total: total,
      paymentMethod: method,
      employeeId: 'till',
      customerId: customerId,
      creditApplied: credit,
      amountPaid: paid,
      createdAt: at ?? DateTime.now(),
    );

Product testProduct(String id, {int stock = 10, double price = 100}) => Product(
    id: id,
    name: id.toUpperCase(),
    price: price,
    stock: stock,
    looseStock: stock);
