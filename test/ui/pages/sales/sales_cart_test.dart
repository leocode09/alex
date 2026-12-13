import 'package:alex/models/customer.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/ui/pages/sales/catalog_entry.dart';
import 'package:alex/ui/pages/sales/checkout_sheet.dart';
import 'package:alex/ui/pages/sales/sales_cart.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Product _product({
  int stock = 10,
  int loose = 10,
  List<ProductPackage> packages = const [],
  double price = 2,
  String? barcode,
  String? sku,
}) =>
    Product(
      id: 'p1',
      name: 'Rice',
      price: price,
      stock: stock,
      looseStock: loose,
      packages: packages,
      barcode: barcode,
      sku: sku,
    );

ProductPackage _box({int count = 0}) => ProductPackage(
      id: 'box',
      name: 'Box',
      unitsPerPackage: 6,
      packagePrice: 10,
      packageCount: count,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('SalesCart', () {
    test('caps by base units across every line of a product', () {
      final cart = SalesCart(persist: false);
      final product = _product(stock: 8, packages: [_box()]);
      expect(cart.add(product, package: _box()), isTrue); // 6 units
      expect(cart.add(product), isTrue); // 7
      expect(cart.add(product), isTrue); // 8
      expect(cart.add(product), isFalse);
      expect(cart.baseUnitsInCart('p1'), 8);
      expect(cart.subtotal, 10 + 2 * 2);
      expect(cart.quantityOf('p1', 'box'), 1);
      expect(cart.lines.first.name, 'Rice (Box)');
      expect(cart.lines.first.displayName, 'Rice');
    });

    test('typed quantity is capped by stock; 0 removes the line', () {
      final cart = SalesCart(persist: false);
      final product = _product(stock: 5);
      cart.add(product);
      expect(cart.setQuantity(0, 9, product), CartQuantityResult.capped);
      expect(cart.lines.single.quantity, 5);
      expect(cart.setQuantity(0, 3, product), CartQuantityResult.updated);
      expect(cart.setQuantity(0, 0, product), CartQuantityResult.removed);
      expect(cart.isEmpty, isTrue);
    });

    test('credit is capped by the balance and the subtotal', () {
      final cart = SalesCart(persist: false)
        ..add(_product(stock: 5, price: 10))
        ..setCustomer(Customer(
            id: 'c1', name: 'A', creditBalance: 25, joinDate: DateTime(2026)))
        ..requestCredit(40);
      expect(cart.effectiveCredit, 10);
      expect(cart.total, 0);
      cart.add(_product(stock: 5, price: 10));
      expect(cart.effectiveCredit, 20);
      cart.setCustomer(null);
      expect(cart.effectiveCredit, 0);
    });

    test('sale items keep package, units and cost per base unit', () {
      final cart = SalesCart(persist: false);
      final box = ProductPackage(
        id: 'box',
        name: 'Box',
        unitsPerPackage: 6,
        packagePrice: 10,
        packageCostPrice: 6,
      );
      cart.add(_product(packages: [box]), package: box);
      final item = cart.toSaleItems().single;
      expect(item.packageId, 'box');
      expect(item.unitsPerPackage, 6);
      expect(item.costPrice, 1);
      expect(item.baseUnitsSold, 6);
    });

    test('saved cart survives a restart with the historical keys', () async {
      SalesCart().add(_product());
      await Future<void>.delayed(Duration.zero);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(SalesCart.prefsKey), contains('"id":"p1"'));

      final again = SalesCart();
      await again.restore();
      expect(again.lines.single.productId, 'p1');
      expect(again.lines.single.quantity, 1);
    });

    test('an unreadable saved cart is dropped', () async {
      SharedPreferences.setMockInitialValues(
          {SalesCart.prefsKey: '[{"id": 3}, "x"]'});
      final cart = SalesCart();
      await cart.restore();
      expect(cart.isEmpty, isTrue);
    });
  });

  group('CatalogEntry', () {
    test('stock comes from base units, not the package buckets', () {
      // Package counts were never typed in: 20 units, all loose.
      final product = _product(stock: 20, loose: 20, packages: [_box()]);
      final entries = buildCatalogEntries([product]);
      expect(entries.map((e) => e.package?.name), ['Single', 'Box']);
      expect(entries[0].sellableCount, 20);
      expect(entries[1].sellableCount, 3);
      expect(entries[1].stockLabel, 'Stock: 3 pks');
      expect(entries[0].stockLabel, 'Stock: 20');
    });

    test('search matches name, barcode and SKU', () {
      final product = _product(barcode: '600123', sku: 'RICE-5');
      expect(productMatchesQuery(product, ''), isTrue);
      expect(productMatchesQuery(product, 'ric'), isTrue);
      expect(productMatchesQuery(product, '6001'), isTrue);
      expect(productMatchesQuery(product, 'rice-5'), isTrue);
      expect(productMatchesQuery(product, 'soap'), isFalse);
    });
  });

  group('amountPaidUpFront', () {
    test('Pay Later pays nothing, short cash pays the cash', () {
      expect(amountPaidUpFront(kPaymentPayLater, 50), 0);
      expect(amountPaidUpFront(kPaymentCash, 50, cash: 20), 20);
      expect(amountPaidUpFront(kPaymentCash, 50, cash: 80), 50);
      expect(amountPaidUpFront(kPaymentCash, 50), 50);
      expect(amountPaidUpFront(kPaymentCard, 50, cash: 20), 50);
    });
  });
}
