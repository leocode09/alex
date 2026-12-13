import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/ui/pages/products/product_catalog_page.dart';
import 'package:alex/utils/money_format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final rice = Product(
    id: 'p1',
    name: 'Basmati Rice',
    price: 5,
    stock: 25,
    barcode: '600123',
    sku: 'RICE-5KG',
    category: 'Groceries',
  );

  group('productMatchesQuery', () {
    test('matches name, barcode, SKU and category, case-insensitive', () {
      expect(productMatchesQuery(rice, 'basmati'), isTrue);
      expect(productMatchesQuery(rice, '6001'), isTrue);
      expect(productMatchesQuery(rice, 'rice-5'), isTrue);
      expect(productMatchesQuery(rice, 'GROC'), isTrue);
      expect(productMatchesQuery(rice, 'soap'), isFalse);
    });

    test('an empty or blank query matches everything', () {
      expect(productMatchesQuery(rice, ''), isTrue);
      expect(productMatchesQuery(rice, '   '), isTrue);
    });

    test('trims the query and tolerates missing fields', () {
      final bare = Product(id: 'p2', name: 'Soap', price: 1, stock: 0);
      expect(productMatchesQuery(bare, '  soap '), isTrue);
      expect(productMatchesQuery(bare, 'groceries'), isFalse);
    });
  });

  group('packsAvailable', () {
    ProductPackage pack(int units, {int count = 0}) => ProductPackage(
          id: 'k$units',
          name: '$units-pack',
          unitsPerPackage: units,
          packageCount: count,
        );

    test('is what the total stock could make, not the sealed count', () {
      // No sealed packs typed, yet 25 units make two 12-packs.
      expect(packsAvailable(rice, pack(12)), 2);
      expect(packsAvailable(rice, pack(6, count: 1)), 4);
    });

    test('is zero for empty stock or a bad pack size', () {
      final empty = Product(id: 'e', name: 'E', price: 1, stock: 0);
      expect(packsAvailable(empty, pack(12)), 0);
      expect(packsAvailable(rice, pack(0)), 0);
    });
  });

  group('InventoryMovement.reasonLabel', () {
    test('labels known reasons one way everywhere', () {
      expect(InventoryMovement.reasonLabel('restock'), 'Restock');
      expect(InventoryMovement.reasonLabel('stock_set'), 'Manual Stock Set');
      expect(InventoryMovement.reasonLabel('delivery'), 'Delivery');
      expect(InventoryMovement.reasonLabel('sale_rollback'), 'Sale Not Saved');
      expect(InventoryMovement.reasonLabel('variance_count'), 'Cycle Count');
      expect(InventoryMovement.reasonLabel('variance_damage'),
          'Variance - Damage');
    });

    test('title-cases unknown reasons', () {
      expect(InventoryMovement.reasonLabel('bulk_restock'), 'Bulk Restock');
      expect(InventoryMovement.reasonLabel('some_new_reason'),
          'Some New Reason');
      expect(InventoryMovement.reasonLabel('variance_lost_in_move'),
          'Variance - Lost In Move');
    });
  });

  group('formatSignedMoney', () {
    late MoneyFormat saved;
    setUp(() {
      saved = MoneyFormat.current;
      MoneyFormat.current = const MoneyFormat();
    });
    tearDown(() => MoneyFormat.current = saved);

    test('puts the sign in front of the currency', () {
      expect(formatSignedMoney(2), '+\$2.00');
      expect(formatSignedMoney(-2), '−\$2.00');
      expect(formatSignedMoney(0), '+\$0.00');
    });
  });
}
