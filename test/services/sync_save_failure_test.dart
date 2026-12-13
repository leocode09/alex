import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/database_helper.dart';
import 'package:alex/services/stock_baseline_store.dart';
import 'package:alex/services/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

SyncData _payload({
  List<Product> products = const [],
  List<InventoryMovement> movements = const [],
}) =>
    SyncData(
      products: products,
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      inventoryMovements: movements,
      deviceId: 'peer',
    );

/// An import whose merged records stay in memory because storage refused
/// the save must still run its follow-up steps (a re-delivery reports
/// nothing new), fail so the cursor stays, and land once storage works.
void main() {
  final service = SyncService();
  final refused = <String>{};

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    StorageHelper.debugRefuseSave = refused.contains;
    await ProductRepository().replaceAllProducts(const []);
    await InventoryMovementRepository().replaceAllMovements(const []);
  });
  tearDown(() {
    refused.clear();
    SyncService.debugResetPeerImports();
  });
  tearDownAll(() => StorageHelper.debugRefuseSave = null);

  test('a peer sale reaches the stock even when the log save fails',
      () async {
    final repo = ProductRepository();
    await repo.insertProduct(Product(
        id: 'soap', name: 'Soap', price: 1, stock: 10,
        updatedAt: DateTime(2026, 1, 1)));
    final sale = InventoryMovement(
      id: 'peer-sale',
      productId: 'soap',
      productName: 'Soap',
      delta: -2,
      stockBefore: 10,
      stockAfter: 8,
      reason: 'sale',
      createdAt: DateTime.now(),
    );

    refused.add('inventory_movements');
    final first = await service.importData(_payload(movements: [sale]));
    expect(first.success, isFalse);
    expect((await repo.getProductById('soap'))!.stock, 8);

    // Re-delivered while storage still refuses: not applied twice, and
    // still a failure (the log is not on disk yet).
    final again = await service.importData(_payload(movements: [sale]));
    expect(again.success, isFalse);
    expect((await repo.getProductById('soap'))!.stock, 8);

    // Storage works again: the re-delivery saves the log and succeeds.
    refused.clear();
    final last = await service.importData(_payload(movements: [sale]));
    expect(last.success, isTrue);
    expect((await repo.getProductById('soap'))!.stock, 8);
    expect(await StorageHelper().getData('inventory_movements'),
        contains('peer-sale'));
  });

  test('a product new to this phone gets its baseline when the save fails',
      () async {
    final made = DateTime.now().subtract(const Duration(minutes: 1));
    refused.add('products');
    final result = await service.importData(_payload(products: [
      Product(id: 'rice', name: 'Rice', price: 1, stock: 5, updatedAt: made),
    ]));
    expect(result.success, isFalse);
    expect(result.productsImported, 1);
    expect((await StockBaselineStore.instance.load())['rice'], made);
    expect((await ProductRepository().getProductById('rice'))!.stock, 5);

    refused.clear();
    final retry = await service.importData(_payload(products: [
      Product(id: 'rice', name: 'Rice', price: 1, stock: 5, updatedAt: made),
    ]));
    expect(retry.success, isTrue);
    expect(await StorageHelper().getData('products'), contains('rice'));
  });
}
