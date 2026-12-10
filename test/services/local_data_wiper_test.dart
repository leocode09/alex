import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show inMemoryDatabasePath;

import 'package:alex/models/customer.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/category_repository.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/admin/install_id_service.dart';
import 'package:alex/services/cloud/cloud_entity_mapper.dart';
import 'package:alex/services/cloud/cloud_sync_service.dart';
import 'package:alex/services/database_helper.dart';
import 'package:alex/services/db/app_database.dart';
import 'package:alex/services/local_data_wiper.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await AppDatabase.instance.debugReset(path: inMemoryDatabasePath);
    SaleRepository.debugReset();
  });

  tearDown(() async {
    await AppDatabase.instance.debugReset();
    SaleRepository.debugReset();
  });

  test('wipes business data everywhere but keeps device identity', () async {
    final installId = await InstallIdService.ensure();
    await StorageHelper().saveData('unrelated_pref', 'kept');
    final now = DateTime.now();

    final products = ProductRepository();
    await products.insertProduct(
        Product(id: 'p1', name: 'Soap', price: 1, stock: 3, updatedAt: now));
    await products.insertProduct(
        Product(id: 'p2', name: 'Salt', price: 1, stock: 3, updatedAt: now));
    await products.deleteProduct('p2');
    await CustomerRepository()
        .insertCustomer(Customer(id: 'c1', name: 'Ann', joinDate: now));
    await SaleRepository().insertSale(Sale(
      id: 's1',
      items: [SaleItem(productId: 'p1', productName: 'Soap', quantity: 1, price: 1)],
      total: 1,
      paymentMethod: 'cash',
      employeeId: 'tester',
      createdAt: now,
    ));
    final categories = await CategoryRepository().getAllCategories();
    await CategoryRepository().deleteCategory(categories.first.id);

    await const LocalDataWiper().wipeStoredData();

    expect(await products.getAllProducts(), isEmpty);
    expect(await CustomerRepository().getAllCustomers(), isEmpty);
    expect(await SaleRepository().getAllSales(), isEmpty);
    // Categories start over from the defaults (minus deleted ones).
    final after = await CategoryRepository().getAllCategories();
    expect(after.map((c) => c.id), isNot(contains(categories.first.id)));
    // Tombstones stay so peers cannot resurrect deleted records.
    expect(await products.getDeletedProductIds(), contains('p2'));
    // Identity and unrelated preferences are untouched.
    expect(await InstallIdService.ensure(), installId);
    expect(await StorageHelper().getData('unrelated_pref'), 'kept');
  });

  test('a fresh pull forgets cursors; only uploaded tombstones stay marked',
      () async {
    final products = ProductRepository();
    await products.insertProduct(
        Product(id: 'gone', name: 'Gone', price: 1, stock: 1));
    await products.deleteProduct('gone');

    final state = await CloudSyncState.load('shop-wipe-test');
    state
      ..pushWatermarkMs = 123
      ..cursors['products'] = 456
      ..knownRemote['products/x'] = 1
      ..pushedTombstones.add('products/uploaded');

    await CloudSyncService().resetForFreshPull('shop-wipe-test');

    expect(state.pushWatermarkMs, isNull);
    expect(state.cursors, isEmpty);
    expect(state.knownRemote, isEmpty);
    expect(state.pushedTombstones, contains('products/uploaded'));
    // Deleted offline, never uploaded: the next push still sends it.
    expect(state.pushedTombstones, isNot(contains('products/gone')));
  });

  test('counts local changes the cloud has not confirmed', () async {
    const shopId = 'shop-unsynced-test';
    final cloud = CloudSyncService();
    final state = await CloudSyncState.load(shopId);
    // The default categories (seeded on first read) were never uploaded.
    final baseline = await cloud.countUnsyncedChanges(shopId);

    final now = DateTime.now();
    final product =
        Product(id: 'u1', name: 'Soap', price: 1, stock: 3, updatedAt: now);
    await ProductRepository().insertProduct(product);
    final sale = Sale(
      id: 'us1',
      items: [SaleItem(productId: 'u1', productName: 'Soap', quantity: 1, price: 1)],
      total: 1,
      paymentMethod: 'cash',
      employeeId: 'tester',
      createdAt: now,
    );
    await SaleRepository().insertSale(sale);
    await ProductRepository().insertProduct(
        Product(id: 'u2', name: 'Salt', price: 1, stock: 1, updatedAt: now));
    await ProductRepository().deleteProduct('u2');
    // The product, the sale and the deletion.
    expect(await cloud.countUnsyncedChanges(shopId), baseline + 3);

    // What the cloud acknowledged no longer counts.
    final stored = (await ProductRepository().getProductById('u1'))!;
    state.rememberRemote(
        'products/u1', stored.updatedAt.millisecondsSinceEpoch);
    await SaleRepository().markSalesBackedUp({sale.id: sale.updatedAt});
    state.pushedTombstones.add('products/u2');
    expect(await cloud.countUnsyncedChanges(shopId), baseline);
  });
}
