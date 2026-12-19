import 'package:alex/models/product.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:flutter_test/flutter_test.dart';

/// Whole packages added through "Add stock" land in their sealed counts.
void main() {
  final drink = Product(
    id: 'drink',
    name: 'Drink',
    price: 1,
    stock: 10,
    looseStock: 4,
    packages: [
      ProductPackage(
          id: 'crate', name: 'Crate', unitsPerPackage: 24, packageCount: 0),
      ProductPackage(
          id: 'pack', name: 'Pack', unitsPerPackage: 6, packageCount: 1),
    ],
  );

  test('received packages move from loose units into sealed counts', () {
    // 3 crates, 2 packs and 5 singles arrive: 89 units.
    final added = ProductRepository.withStock(drink, drink.stock + 89);
    final sealed = ProductRepository.withSealedPackages(
        added, const {'crate': 3, 'pack': 2});
    expect(sealed.stock, 99);
    expect(sealed.packages.firstWhere((p) => p.id == 'crate').packageCount, 3);
    expect(sealed.packages.firstWhere((p) => p.id == 'pack').packageCount, 3);
    expect(sealed.looseStock, 4 + 5);
    expect(totalBaseUnitsStock(sealed), sealed.stock);
  });

  test('never seals more than the loose units hold', () {
    final sealed = ProductRepository.withSealedPackages(
        drink, const {'crate': 5, 'unknown': 2});
    expect(sealed.packages.firstWhere((p) => p.id == 'crate').packageCount, 0);
    expect(sealed.looseStock, drink.looseStock);
    expect(totalBaseUnitsStock(sealed), sealed.stock);
  });
}
