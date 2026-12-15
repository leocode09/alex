import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/sync_service.dart';

import 'ledger_fixture.dart';

Product _product(int i, DateTime now) => Product(
      id: 'p$i',
      name: 'Product $i',
      price: 100.0 + i,
      stock: 5,
      createdAt: now,
      updatedAt: now,
    );

SyncData _data(List<Product> products, {List<String> deleted = const []}) =>
    SyncData(
      products: products,
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deletedProductIds: deleted,
      deviceId: 'peer',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('small data is imported as one slice', () {
    final now = DateTime(2026, 12, 15);
    final data = _data([for (var i = 0; i < 20; i++) _product(i, now)]);
    expect(SyncService.sliceForImport(data), [same(data)]);
  });

  test('big data is sliced by collection, tombstones first', () {
    final now = DateTime(2026, 12, 15);
    final data = _data(
      [for (var i = 0; i < 250; i++) _product(i, now)],
      deleted: ['gone'],
    );
    final slices = SyncService.sliceForImport(data);
    expect(slices.length, 4);
    expect(slices.first.products, isEmpty);
    expect(slices.first.deletedProductIds, ['gone']);
    expect([for (final s in slices.skip(1)) s.products.length], [100, 100, 50]);
    for (final s in slices.skip(1)) {
      expect(s.deletedProductIds, isEmpty);
    }
  });

  test('a sliced import keeps every record', () async {
    await resetLedgerStores();
    final now = DateTime(2026, 12, 15);
    final result = await SyncService().importData(
      _data([for (var i = 0; i < 230; i++) _product(i, now)]),
    );
    expect(result.success, isTrue);
    expect(result.productsImported, 230);
    expect(result.changed, isTrue);
    expect((await ProductRepository().getAllProducts()).length, 230);
  });
}
