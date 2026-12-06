import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/customer.dart';
import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/admin/install_id_service.dart';
import 'package:alex/services/cloud/firestore_paths.dart';
import 'package:alex/services/sync_service.dart';

class _Item {
  const _Item(this.id, this.version, [this.label = '']);
  final String id;
  final DateTime version;
  final String label;
}

SyncMergeOutcome<_Item> _merge(
  List<_Item> existing,
  List<_Item> incoming, {
  Set<String> deleted = const {},
  bool appendOnly = false,
}) {
  return SyncMerge.newerWins<_Item>(
    existing: existing,
    incoming: incoming,
    idOf: (i) => i.id,
    versionOf: (i) => i.version,
    deletedIds: deleted,
    appendOnly: appendOnly,
  );
}

SyncData _payload({
  List<Product> products = const [],
  List<Customer> customers = const [],
  List<Sale> sales = const [],
  List<String> deletedProductIds = const [],
}) {
  return SyncData(
    products: products,
    categories: const [],
    customers: customers,
    employees: const [],
    expenses: const [],
    sales: sales,
    stores: const [],
    deletedProductIds: deletedProductIds,
    deviceId: 'peer',
  );
}

Sale _sale(String id, DateTime createdAt,
    {DateTime? updatedAt, double paid = 10}) {
  return Sale(
    id: id,
    items: [
      SaleItem(productId: 'p', productName: 'P', quantity: 1, price: 10),
    ],
    total: 10,
    amountPaid: paid,
    paymentMethod: 'cash',
    employeeId: 'tester',
    createdAt: createdAt,
    updatedAt: updatedAt ?? createdAt,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final t0 = DateTime(2026, 1, 1, 10);
  final t1 = t0.add(const Duration(minutes: 5));
  final t2 = t0.add(const Duration(minutes: 10));

  group('SyncMerge.newerWins', () {
    test('inserts unknown ids and keeps every local record', () {
      final out = _merge([_Item('a', t0)], [_Item('b', t0)]);
      expect(out.merged.map((i) => i.id), unorderedEquals(['a', 'b']));
      expect(out.applied.map((i) => i.id), ['b']);
    });

    test('newer incoming replaces, older or equal incoming is ignored', () {
      final out = _merge(
        [
          _Item('a', t1, 'local'),
          _Item('b', t1, 'local'),
          _Item('c', t1, 'local')
        ],
        [
          _Item('a', t2, 'remote'),
          _Item('b', t0, 'remote'),
          _Item('c', t1, 'remote')
        ],
      );
      final byId = {for (final i in out.merged) i.id: i.label};
      expect(byId, {'a': 'remote', 'b': 'local', 'c': 'local'});
      expect(out.applied.map((i) => i.id), ['a']);
    });

    test('tombstoned ids are never resurrected', () {
      final out = _merge([], [_Item('dead', t2)], deleted: {'dead'});
      expect(out.merged, isEmpty);
      expect(out.changed, isFalse);
    });

    test('append-only ledgers insert once and never replace', () {
      final out = _merge(
        [_Item('m1', t0, 'first')],
        [_Item('m1', t2, 'edited'), _Item('m2', t1)],
        appendOnly: true,
      );
      final byId = {for (final i in out.merged) i.id: i.label};
      expect(byId['m1'], 'first');
      expect(out.applied.map((i) => i.id), ['m2']);
    });

    test('skipInsert keeps unknown ids out but never blocks an update', () {
      final out = SyncMerge.newerWins<_Item>(
        existing: [_Item('held', t0, 'unpaid')],
        incoming: [_Item('held', t2, 'paid'), _Item('evicted', t2)],
        idOf: (i) => i.id,
        versionOf: (i) => i.version,
        skipInsert: (_) => true,
      );
      final byId = {for (final i in out.merged) i.id: i.label};
      expect(byId, {'held': 'paid'});
      expect(out.applied.map((i) => i.id), ['held']);
    });

    test('duplicate incoming ids resolve to the newest copy', () {
      final out = _merge([], [
        _Item('a', t1, 'mid'),
        _Item('a', t2, 'new'),
        _Item('a', t0, 'old')
      ]);
      expect(out.merged.single.label, 'new');
    });
  });

  group('delta selection', () {
    test('changed when updatedAt or createdAt is at/after since', () {
      expect(SyncService.isChangedSince(t1, t1), isTrue);
      expect(SyncService.isChangedSince(t1, t2), isTrue);
      expect(SyncService.isChangedSince(t1, t0), isFalse);
      expect(SyncService.isChangedSince(t1, t0, t2), isTrue);
      expect(SyncService.isChangedSince(t1, null, t0), isFalse);
    });
  });

  group('peer relay window', () {
    tearDown(SyncService.debugResetPeerImports);

    test('records from a LAN peer are deferred only within the window', () {
      final now = DateTime(2026, 1, 1, 12);
      SyncService.debugRecordPeerImport('products/x', now);
      expect(
        SyncService.importedFromPeerRecently('products/x',
            now: now.add(const Duration(seconds: 10))),
        isTrue,
      );
      expect(
        SyncService.importedFromPeerRecently('products/x',
            now: now.add(SyncService.peerRelayWindow)),
        isFalse,
      );
      expect(SyncService.importedFromPeerRecently('products/y', now: now),
          isFalse);
    });
  });

  group('SyncRecord / SyncDataBuilder', () {
    test('collection keys match the Firestore subcollections', () {
      expect(SyncCollections.all, FirestorePaths.syncedEntityCollections);
    });

    test('versions: updatedAt for mutable entities, createdAt for ledgers', () {
      final p = Product(
          id: 'p1',
          name: 'P',
          price: 1,
          stock: 1,
          createdAt: t0,
          updatedAt: t2);
      final m = InventoryMovement(
        id: 'm1',
        productId: 'p1',
        productName: 'P',
        delta: 1,
        stockBefore: 0,
        stockAfter: 1,
        reason: 'restock',
        createdAt: t1,
      );
      expect(SyncRecord.of(SyncCollections.products, p).version, t2);
      expect(SyncRecord.of(SyncCollections.inventoryMovements, m).version, t1);
      expect(SyncRecord.of(SyncCollections.products, p).key, 'products/p1');
    });

    test('fromMap round-trips and the builder rebuilds a payload', () {
      final p = Product(id: 'p1', name: 'P', price: 1, stock: 1);
      final record = SyncRecord.fromMap(SyncCollections.products, p.toMap())!;
      expect(record.id, 'p1');
      expect(SyncRecord.fromMap(SyncCollections.products, {'bad': 1}), isNull);

      final builder = SyncDataBuilder()
        ..add(record)
        ..addTombstone(SyncCollections.sales, 's-dead');
      final data = builder.build(deviceId: 'cloud');
      expect(data.products.single.id, 'p1');
      expect(data.deletedSaleIds, ['s-dead']);
      expect(data.records().single.key, 'products/p1');
    });
  });

  group('SyncService.importData (upsert, newest wins)', () {
    final service = SyncService();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    String id(String name) => 'merge-test-$stamp-$name';

    setUpAll(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await ProductRepository().replaceAllProducts(const []);
      await CustomerRepository().replaceAllCustomers(const []);
    });
    tearDown(SyncService.debugResetPeerImports);

    test('device id is the stored install id', () async {
      expect(await service.getDeviceId(), await InstallIdService.ensure());
    });

    test('products: newer wins, local-only kept, older ignored', () async {
      final repo = ProductRepository();
      await repo.insertProduct(Product(
          id: id('keep'), name: 'Keep', price: 1, stock: 1, updatedAt: t1));
      await repo.insertProduct(Product(
          id: id('old'),
          name: 'Local newer',
          price: 1,
          stock: 1,
          updatedAt: t2));

      final result = await service.importData(_payload(products: [
        Product(
            id: id('new'), name: 'Remote', price: 1, stock: 1, updatedAt: t1),
        Product(
            id: id('old'),
            name: 'Remote older',
            price: 1,
            stock: 9,
            updatedAt: t0),
      ]));

      expect(result.success, isTrue);
      expect(result.productsImported, 1);
      final byId = {for (final p in await repo.getAllProducts()) p.id: p};
      expect(byId[id('keep')], isNotNull);
      expect(byId[id('new')]!.name, 'Remote');
      expect(byId[id('old')]!.name, 'Local newer');
      expect(SyncService.importedFromPeerRecently('products/${id('new')}'),
          isTrue);
      expect(SyncService.importedFromPeerRecently('products/${id('old')}'),
          isFalse);
    });

    test('a checkout running during an import is not lost', () async {
      final repo = ProductRepository();
      await repo.insertProduct(Product(
          id: id('stock'), name: 'Stock', price: 1, stock: 10, updatedAt: t0));
      final importing = service.importData(_payload(products: [
        Product(
            id: id('other'), name: 'Other', price: 1, stock: 1, updatedAt: t1),
      ]));
      final selling = repo.applyStockChanges({id('stock'): -3}, reason: 'sale');
      await Future.wait([importing, selling]);
      final byId = {for (final p in await repo.getAllProducts()) p.id: p};
      expect(byId[id('stock')]!.stock, 7);
      expect(byId[id('other')], isNotNull);
    });

    test('customers: a later joinDate no longer beats a newer local edit',
        () async {
      final repo = CustomerRepository();
      await repo.insertCustomer(
          Customer(id: id('c'), name: 'Local', joinDate: t0, updatedAt: t2));
      await service.importData(_payload(customers: [
        Customer(id: id('c'), name: 'Remote', joinDate: t1, updatedAt: t1),
      ]));
      final c = await repo.getCustomerById(id('c'));
      expect(c!.name, 'Local');
    });

    test('peer tombstones delete locally and only fresh ones are tracked',
        () async {
      final repo = ProductRepository();
      await repo.insertProduct(
          Product(id: id('gone'), name: 'Gone', price: 1, stock: 1));
      await service.importData(_payload(deletedProductIds: [id('gone')]));
      expect(await repo.getProductById(id('gone')), isNull);
      expect(SyncService.importedFromPeerRecently('products/${id('gone')}'),
          isTrue);

      SyncService.debugResetPeerImports();
      // The same tombstone arriving again (every LAN delta carries all of
      // them) must not keep deferring the cloud upload.
      await service.importData(_payload(deletedProductIds: [id('gone')]));
      expect(SyncService.importedFromPeerRecently('products/${id('gone')}'),
          isFalse);
    });

    test('sales upsert by id: newer wins, tombstones respected', () async {
      final repo = SaleRepository();
      final now = DateTime.now();
      final local = _sale(id('s1'), now, updatedAt: now);
      await repo.insertSale(local);

      final applied = await repo.upsertSalesFromSync([
        _sale(id('s1'), now,
            updatedAt: now.subtract(const Duration(minutes: 1)), paid: 0),
        _sale(id('s2'), now),
      ], fromCloud: false);
      expect(applied, [id('s2')]);
      expect((await repo.getSaleById(id('s1')))!.amountPaid, 10);

      final newer = _sale(id('s1'), now,
          updatedAt: now.add(const Duration(minutes: 1)), paid: 4);
      expect(
          await repo.upsertSalesFromSync([newer], fromCloud: true), [id('s1')]);
      expect((await repo.getSaleById(id('s1')))!.amountPaid, 4);

      await repo.deleteSale(id('s2'));
      expect(
        await repo.upsertSalesFromSync([_sale(id('s2'), now)], fromCloud: true),
        isEmpty,
      );
      expect(await repo.getSaleById(id('s2')), isNull);
    });

    test('a payment on another device applies to an old unpaid sale', () async {
      final repo = SaleRepository();
      // Needs the SQLite ledger (retention watermark lives there).
      if (await repo.getSalesNotBackedUp(limit: 1) == null) return;
      final now = DateTime.now();
      final old = now.subtract(const Duration(days: 30));
      await repo.setRetentionWatermark(now.subtract(const Duration(days: 14)));
      expect(await repo.getRetentionWatermark(), isNotNull);

      await repo.insertSale(_sale(id('old-unpaid'), old, paid: 0));
      final paidElsewhere =
          _sale(id('old-unpaid'), old, updatedAt: now, paid: 10);
      expect(
        await repo.upsertSalesFromSync([paidElsewhere], fromCloud: false),
        [id('old-unpaid')],
      );
      expect((await repo.getSaleById(id('old-unpaid')))!.amountPaid, 10);

      // An old paid sale this phone does not hold stays evicted.
      expect(
        await repo
            .upsertSalesFromSync([_sale(id('old-paid'), old)], fromCloud: true),
        isEmpty,
      );
      expect(await repo.getSaleById(id('old-paid')), isNull);
    });

    test('backed_up bookkeeping is version-aware', () async {
      final repo = SaleRepository();
      Future<bool> pending(String saleId) async {
        final rows = await repo.getSalesNotBackedUp(limit: 1 << 20);
        if (rows == null) return true; // No SQLite: nothing to assert.
        return rows.any((s) => s.id == saleId);
      }

      if (await repo.getSalesNotBackedUp(limit: 1) == null) return;
      final now = DateTime.now();
      final sale = _sale(id('b1'), now);
      await repo.insertSale(sale);
      expect(await pending(id('b1')), isTrue);

      await repo.markSalesBackedUp({sale.id: sale.updatedAt});
      expect(await pending(id('b1')), isFalse);

      // An edit made while an upload was in flight stays pending.
      await repo.updateSale(sale.copyWith(amountPaid: 5));
      await repo.markSalesBackedUp({sale.id: sale.updatedAt});
      expect(await pending(id('b1')), isTrue);

      // The cloud echoing the exact local version marks it backed up.
      final current = (await repo.getSaleById(id('b1')))!;
      expect(
          await repo.upsertSalesFromSync([current], fromCloud: true), isEmpty);
      expect(await pending(id('b1')), isFalse);
    });
  });
}
