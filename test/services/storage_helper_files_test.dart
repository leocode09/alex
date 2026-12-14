import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/product.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/database_helper.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('alex_store_test');
    SharedPreferences.setMockInitialValues({});
    StorageHelper.debugDirectory = dir;
    StorageHelper.debugReset();
  });

  tearDown(() async {
    StorageHelper.debugDirectory = null;
    StorageHelper.debugReset();
    await dir.delete(recursive: true);
  });

  File fileFor(String key) =>
      File('${dir.path}/store/${Uri.encodeComponent(key)}.json');

  test('saves each key to its own file, not SharedPreferences', () async {
    final storage = StorageHelper();
    expect(await storage.saveData('products', '[1]'), isTrue);
    expect(await storage.saveData('cloud_sync_v2.shop/1.known', '[2]'),
        isTrue);
    expect(await storage.getData('products'), '[1]');
    expect(await storage.getData('cloud_sync_v2.shop/1.known'), '[2]');
    expect(await fileFor('products').readAsString(), '[1]');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('products'), isFalse);
    // Overwrites replace the file.
    expect(await storage.saveData('products', '[1,2]'), isTrue);
    expect(await storage.getData('products'), '[1,2]');
    expect(await storage.hasData('products'), isTrue);
    expect(await storage.hasData('missing'), isFalse);
    expect(await storage.getData('missing'), isNull);
  });

  test('moves a value an older version left in SharedPreferences', () async {
    SharedPreferences.setMockInitialValues({'customers': '["old"]'});
    final storage = StorageHelper();
    expect(await storage.hasData('customers'), isTrue);
    expect(await storage.getData('customers'), '["old"]');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('customers'), isFalse);
    expect(await fileFor('customers').readAsString(), '["old"]');
    expect(await storage.getData('customers'), '["old"]');
  });

  test('a save replaces a value still in SharedPreferences', () async {
    SharedPreferences.setMockInitialValues({'expenses': '["old"]'});
    final storage = StorageHelper();
    expect(await storage.saveData('expenses', '["new"]'), isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('expenses'), isFalse);
    expect(await storage.getData('expenses'), '["new"]');
  });

  test('delete removes the file and any SharedPreferences copy', () async {
    SharedPreferences.setMockInitialValues({'stores': '["old"]'});
    final storage = StorageHelper();
    await storage.saveData('categories', '[]');
    expect(await storage.deleteData('categories'), isTrue);
    expect(await storage.deleteData('stores'), isTrue);
    expect(await storage.hasData('categories'), isFalse);
    expect(await storage.hasData('stores'), isFalse);
    expect(await storage.getData('stores'), isNull);
  });

  test('operations on one key keep their order', () async {
    final storage = StorageHelper();
    final writes = [
      for (var i = 0; i < 20; i++) storage.saveData('k', '[$i]'),
    ];
    final read = storage.getData('k');
    final late = storage.saveData('k', '["last"]');
    await Future.wait(writes);
    expect(await read, '[19]');
    await late;
    expect(await storage.getData('k'), '["last"]');
  });

  test('a blob store reads back what it saved after a restart', () async {
    final repo = ProductRepository();
    await repo.replaceAllProducts([
      for (var i = 0; i < 500; i++)
        Product(id: 'p$i', name: 'Product $i', price: 10, stock: i),
    ]);
    expect(fileFor('products').existsSync(), isTrue);
    ProductRepository.debugResetCache(); // App restart: memory gone.
    final again = await repo.getAllProducts();
    expect(again.length, 500);
    expect(again.firstWhere((p) => p.id == 'p499').stock, 499);
  });
}