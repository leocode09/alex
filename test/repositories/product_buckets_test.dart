import 'dart:convert';

import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/database_helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

int _buckets(Product p) =>
    p.looseStock +
    p.packages.fold<int>(0, (s, k) => s + k.packageCount * k.unitsPerPackage);

Product _crate({int packs = 2, int loose = 0}) => Product(
      id: 'soda',
      name: 'Soda',
      price: 1,
      stock: packs * 12 + loose,
      looseStock: loose,
      category: 'Drinks',
      sku: 'SKU-1',
      description: 'Glass bottles',
      createdAt: DateTime(2026, 1, 1),
      packages: [
        ProductPackage(
          id: 'crate',
          name: 'Crate',
          unitsPerPackage: 12,
          packageCount: packs,
        ),
      ],
    );

void main() {
  late ProductRepository repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    repo = ProductRepository();
    await repo.replaceAllProducts(const []);
  });

  test('selling singles beyond the loose units opens a package', () async {
    await repo.insertProduct(_crate());
    await repo.applyStockChanges({'soda': -4},
        reason: 'sale', absorbInventoryDrift: false);
    await repo.reconcilePackageBucketsAfterSale(deduct: [
      SaleItem(
        productId: 'soda',
        productName: 'Soda',
        quantity: 4,
        price: 1,
      ),
    ]);
    final p = (await repo.getProductById('soda'))!;
    expect(p.stock, 20);
    expect(p.packages.single.packageCount, 1);
    expect(p.looseStock, 8);
    expect(_buckets(p), p.stock);
  });

  test('a stock decrease keeps loose units and packages in step', () async {
    await repo.insertProduct(_crate(packs: 2, loose: 3));
    await repo.applyStockChanges({'soda': -5}, reason: 'stock_adjustment');
    final p = (await repo.getProductById('soda'))!;
    expect(p.stock, 22);
    expect(_buckets(p), 22);
    expect(p.looseStock, greaterThanOrEqualTo(0));
  });

  test('setting stock reads the current value inside the lock', () async {
    await repo.insertProduct(_crate());
    expect(await repo.updateStock('soda', 20), 1);
    final p = (await repo.getProductById('soda'))!;
    expect(p.stock, 20);
    expect(_buckets(p), 20);
  });

  test('editing with keepStock keeps the stored stock and other fields',
      () async {
    await repo.insertProduct(_crate());
    await repo.applyStockChanges({'soda': -2}, reason: 'sale');
    final edited = Product(
      id: 'soda',
      name: 'Soda 30cl',
      price: 1.5,
      stock: 24, // stale copy from when the form opened
      category: 'Drinks',
      sku: 'SKU-1',
      description: 'Glass bottles',
      createdAt: DateTime(2026, 1, 1),
      packages: _crate().packages,
    );
    expect(await repo.updateProduct(edited, keepStock: true), 1);
    final p = (await repo.getProductById('soda'))!;
    expect(p.name, 'Soda 30cl');
    expect(p.stock, 22);
    expect(_buckets(p), 22);
    expect(p.sku, 'SKU-1');
    expect(p.description, 'Glass bottles');
    expect(p.createdAt, DateTime(2026, 1, 1));
  });

  test('renaming a category moves its products', () async {
    await repo.insertProduct(_crate());
    expect(await repo.renameCategory('Drinks', 'Beverages'), 1);
    expect((await repo.getProductById('soda'))!.category, 'Beverages');
  });

  group('package counts saved by older app versions', () {
    // The old form stored total ~/ unitsPerPackage in every package and no
    // loose units: 24 units with a 6-pack and a 12-pack claimed 4 + 2
    // packages (48 units).
    Product legacy({DateTime? updatedAt}) => Product(
          id: 'juice',
          name: 'Juice',
          price: 1,
          stock: 24,
          looseStock: 0,
          updatedAt: updatedAt,
          packages: [
            ProductPackage(
                id: 'six', name: 'Six', unitsPerPackage: 6, packageCount: 4),
            ProductPackage(
                id: 'twelve',
                name: 'Twelve',
                unitsPerPackage: 12,
                packageCount: 2),
          ],
        );

    test('withConsistentBuckets refits them and keeps the stock', () {
      final p = ProductRepository.withConsistentBuckets(legacy());
      expect(p.stock, 24);
      expect(_buckets(p), 24);
      // Smallest packages are opened first.
      expect(p.packages.map((k) => k.packageCount), [0, 2]);
      // Consistent data is returned as it is.
      final ok = _crate(packs: 2, loose: 3);
      expect(identical(ProductRepository.withConsistentBuckets(ok), ok), isTrue);
    });

    test('a product new to this phone arrives refitted', () async {
      expect(await repo.upsertFromSync([legacy()]), ['juice']);
      final p = (await repo.getProductById('juice'))!;
      expect(p.stock, 24);
      expect(_buckets(p), 24);
    });

    test('a known product with the same stock is refitted too', () async {
      await repo.insertProduct(legacy(updatedAt: DateTime(2026, 1, 1))
          .copyWith(packages: const [], looseStock: 24));
      await repo.upsertFromSync([legacy(updatedAt: DateTime(2026, 2, 1))]);
      final p = (await repo.getProductById('juice'))!;
      expect(p.stock, 24);
      expect(p.packages, hasLength(2));
      expect(_buckets(p), 24);
    });

    test('a stored catalog is read refitted', () async {
      final map = legacy().toMap()..remove('looseStock');
      await StorageHelper().saveData('products', jsonEncode([map]));
      ProductRepository.debugResetCache();
      final p = (await repo.getProductById('juice'))!;
      expect(p.stock, 24);
      expect(_buckets(p), 24);
    });
  });

  test('StockLevels share one threshold', () {
    expect(StockLevels.isOut(0), isTrue);
    expect(StockLevels.isLow(StockLevels.lowThreshold), isTrue);
    expect(StockLevels.isLow(StockLevels.lowThreshold + 1), isFalse);
    expect(StockLevels.needsReorder(0), isTrue);
  });
}
