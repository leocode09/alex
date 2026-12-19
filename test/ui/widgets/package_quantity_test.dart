import 'package:alex/models/product.dart';
import 'package:alex/ui/pages/inventory/widgets/package_quantity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final drink = Product(
    id: 'drink',
    name: 'Drink',
    price: 1,
    stock: 0,
    packages: [
      ProductPackage(id: 'crate', name: 'Crate', unitsPerPackage: 24),
      ProductPackage(id: 'empty', name: 'Broken', unitsPerPackage: 0),
    ],
  );

  test('totals packages and singles, skipping packages without units', () {
    final c = PackageQuantityController(drink);
    addTearDown(c.dispose);
    expect(c.packages.map((p) => p.id), ['crate']);
    expect(c.typedAnything, isFalse);
    c.boxFor(c.packages.first).text = '3';
    c.singles.text = '5';
    expect(c.total, 77);
    final v = c.value;
    expect(v.packages, {'crate': 3});
    expect(v.describe(drink), '3 Crate, 5 singles (77 units)');
    c.reset('9');
    expect(c.total, 9);
    expect(c.value.packages, isEmpty);
    expect(c.value.describe(drink), '9 units');
  });
}
