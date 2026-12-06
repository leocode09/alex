import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/category_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/sync_service.dart';

SyncData _products(List<Product> products) => SyncData(
      products: products,
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deviceId: 'peer',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SyncService.debugForgetPendingRelayCache();
    SyncService.debugResetPeerImports();
  });

  test('default categories never look like fresh edits', () async {
    final repo = CategoryRepository();
    final first = await repo.getAllCategories();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final second = await repo.getAllCategories();
    expect(first, isNotEmpty);
    for (final c in [...first, ...second]) {
      expect(c.updatedAt, CategoryRepository.defaultsVersion);
      expect(c.createdAt, CategoryRepository.defaultsVersion);
    }
    // Excluded from every delta, so they are never re-pushed / echoed.
    final delta = await SyncService().exportChangedSince(
      DateTime.now().subtract(const Duration(days: 1)),
    );
    expect(delta.categories, isEmpty);
    // An owner's rename (any real timestamp) beats the seed.
    final renamed = first.first.copyWith(
      name: 'Renamed',
      updatedAt: DateTime(2024),
    );
    final outcome = SyncMerge.newerWins(
      existing: [renamed],
      incoming: [first.first],
      idOf: (c) => c.id,
      versionOf: (c) => c.updatedAt,
    );
    expect(outcome.changed, isFalse);
  });

  test('local data shop rule: adopt, keep, or refuse another shop', () async {
    final service = SyncService();
    await ProductRepository().insertProduct(
      Product(id: 'owned-by-shop-a', name: 'A', price: 1, stock: 1),
    );

    // No marker (first shop on this phone / upgrade): adopt, even with data.
    expect(await service.checkLocalDataShop('shop-a'), ShopDataCheck.adopted);
    expect(await service.localDataShopId(), 'shop-a');
    expect(await service.pendingAdoption('shop-a'), isEmpty);
    expect(await service.pendingAdoption('shop-b'), isNull);

    expect(await service.checkLocalDataShop('shop-a'), ShopDataCheck.ok);

    // Another shop's data on the phone: refused, marker untouched.
    expect(await service.checkLocalDataShop('shop-b'), ShopDataCheck.mismatch);
    expect(await service.localDataShopId(), 'shop-a');

    await service.completeAdoption('shop-a');
    expect(await service.pendingAdoption('shop-a'), isNull);
  });

  test('records imported from LAN peers wait for the cloud relay', () async {
    final service = SyncService();
    final old = DateTime(2025, 1, 1);
    await service.importData(_products([
      Product(
        id: 'relay-old',
        name: 'Old peer record',
        price: 1,
        stock: 1,
        createdAt: old,
        updatedAt: old,
      ),
    ]));
    expect(
        await SyncService.pendingCloudRelay(), contains('products/relay-old'));

    // Survives a restart (persisted), and resolves to the local record.
    SyncService.debugForgetPendingRelayCache();
    final keys = await SyncService.pendingCloudRelay();
    expect(keys, contains('products/relay-old'));
    final records = await service.recordsForKeys(keys);
    expect(records.map((r) => r.key), contains('products/relay-old'));

    await SyncService.clearPendingCloudRelay(['products/relay-old']);
    expect(await SyncService.pendingCloudRelay(),
        isNot(contains('products/relay-old')));

    // Cloud imports are already in the cloud: nothing to relay.
    await service.importData(
      _products([
        Product(id: 'from-cloud', name: 'Cloud', price: 1, stock: 1),
      ]),
      origin: ImportOrigin.cloud,
    );
    expect(await SyncService.pendingCloudRelay(),
        isNot(contains('products/from-cloud')));
  });
}
