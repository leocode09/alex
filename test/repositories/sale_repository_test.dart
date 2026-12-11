import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:alex/models/sale.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/database_helper.dart';
import 'package:alex/services/db/app_database.dart';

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

  late Directory tmp;
  final storage = StorageHelper();

  /// Fresh empty ledger in memory, as if the app had just been installed.
  Future<void> openFresh({String path = inMemoryDatabasePath}) async {
    await AppDatabase.instance.debugReset(path: path, archiveDir: tmp);
    SaleRepository.debugReset();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    for (final key in [
      AppDatabase.legacySalesKey,
      AppDatabase.legacyDeletedSaleIdsKey,
      AppDatabase.fallbackSalesKey,
      AppDatabase.fallbackDeletedSaleIdsKey,
    ]) {
      await storage.deleteData(key);
    }
    tmp = Directory.systemTemp.createTempSync('alex_sales_test');
    await openFresh();
  });

  tearDown(() async {
    await AppDatabase.instance.debugReset();
    SaleRepository.debugReset();
    tmp.deleteSync(recursive: true);
  });

  test('uses SQLite and keeps reads in step with writes', () async {
    final repo = SaleRepository();
    final now = DateTime.now();
    expect(await repo.getSalesNotBackedUp(limit: 1), isNotNull);
    expect(await repo.insertSale(_sale('a', now)), isTrue);
    expect(await repo.insertSale(_sale('b', now.add(const Duration(seconds: 1)))),
        isTrue);
    expect((await repo.getAllSales()).map((s) => s.id), ['b', 'a']);
    expect(await repo.updateSale(_sale('a', now, paid: 4)), isTrue);
    expect((await repo.getSaleById('a'))!.amountPaid, 4);
    expect(await repo.updateSale(_sale('missing', now)), isFalse);
    // Nothing is written to SharedPreferences once SQLite is open.
    expect(await storage.hasData(AppDatabase.legacySalesKey), isFalse);
  });

  test('the cache survives a restart (rows reload from the table)', () async {
    final file = '${tmp.path}${Platform.pathSeparator}ledger.db';
    await openFresh(path: file);
    final now = DateTime.now();
    await SaleRepository().insertSale(_sale('kept', now));
    await openFresh(path: file);
    expect((await SaleRepository().getAllSales()).single.id, 'kept');
  });

  test('deleteSale removes the row and records a tombstone', () async {
    final repo = SaleRepository();
    final now = DateTime.now();
    await repo.insertSale(_sale('gone', now));
    expect(await repo.deleteSale('gone'), isTrue);
    expect(await repo.getSaleById('gone'), isNull);
    expect(await repo.getDeletedSaleIds(), contains('gone'));
    expect(
      await repo.upsertSalesFromSync([_sale('gone', now)], fromCloud: true),
      isEmpty,
    );
  });

  test('retention watermark only moves forward', () async {
    final repo = SaleRepository();
    final later = DateTime(2026, 6, 1);
    await repo.setRetentionWatermark(later);
    await repo.setRetentionWatermark(DateTime(2026, 1, 1));
    expect(await repo.getRetentionWatermark(), later);
  });

  test('eviction drops backed-up paid sales without tombstones', () async {
    final repo = SaleRepository();
    final now = DateTime.now();
    final old = now.subtract(const Duration(days: 30));
    final paid = _sale('old-paid', old);
    final unpaid = _sale('old-unpaid', old, paid: 0);
    final pending = _sale('old-pending', old);
    for (final s in [paid, unpaid, pending]) {
      await repo.insertSale(s);
    }
    await repo.markSalesBackedUp({
      paid.id: paid.updatedAt,
      unpaid.id: unpaid.updatedAt,
    });

    final cutoff = now.subtract(const Duration(days: 14));
    final evictable = await repo.getEvictableSaleIds(cutoff);
    // Unpaid and not-yet-uploaded sales are never evicted.
    expect(evictable, ['old-paid']);
    expect(await repo.evictSalesLocally(evictable), 1);
    await repo.setRetentionWatermark(cutoff);

    expect(await repo.getSaleById('old-paid'), isNull);
    expect(await repo.getDeletedSaleIds(), isNot(contains('old-paid')));
    // The cloud sending it back does not bring it back...
    expect(await repo.upsertSalesFromSync([paid], fromCloud: true), isEmpty);
    expect(await repo.getSaleById('old-paid'), isNull);
    // ...but a payment made elsewhere on an old unpaid sale applies.
    final paidElsewhere = _sale('old-unpaid', old, updatedAt: now, paid: 10);
    expect(await repo.upsertSalesFromSync([paidElsewhere], fromCloud: false),
        ['old-unpaid']);
    expect((await repo.getSaleById('old-unpaid'))!.amountPaid, 10);
  });

  test('backed_up bookkeeping is version-aware', () async {
    final repo = SaleRepository();
    Future<bool> pending(String id) async =>
        (await repo.getSalesNotBackedUp(limit: 1 << 20))!
            .any((s) => s.id == id);

    final now = DateTime.now();
    final sale = _sale('b1', now);
    await repo.insertSale(sale);
    expect(await pending('b1'), isTrue);
    await repo.markSalesBackedUp({sale.id: sale.updatedAt});
    expect(await pending('b1'), isFalse);

    // An edit made while an upload was in flight stays pending.
    final edited = _sale('b1', now,
        updatedAt: now.add(const Duration(seconds: 1)), paid: 5);
    await repo.updateSale(edited);
    await repo.markSalesBackedUp({sale.id: sale.updatedAt});
    expect(await pending('b1'), isTrue);

    // The cloud echoing the exact local version marks it backed up.
    final current = (await repo.getSaleById('b1'))!;
    expect(await repo.upsertSalesFromSync([current], fromCloud: true), isEmpty);
    expect(await pending('b1'), isFalse);
  });

  test('requeueUnpaidSalesOnce re-queues backed-up unpaid sales, once',
      () async {
    final repo = SaleRepository();
    Future<Set<String>> pending() async => {
          for (final s in (await repo.getSalesNotBackedUp(limit: 1 << 20))!)
            s.id,
        };

    final now = DateTime.now();
    final unpaidUp = _sale('unpaid-up', now, paid: 0);
    final partialUp = _sale('partial-up', now, paid: 4);
    final paidUp = _sale('paid-up', now);
    final unpaidLocal = _sale('unpaid-local', now, paid: 0);
    for (final s in [unpaidUp, partialUp, paidUp, unpaidLocal]) {
      await repo.insertSale(s);
    }
    await repo.markSalesBackedUp({
      for (final s in [unpaidUp, partialUp, paidUp]) s.id: s.updatedAt,
    });
    expect(await pending(), {'unpaid-local'});

    // Only backed-up rows with money due count (and go back in the queue).
    expect(await repo.requeueUnpaidSalesOnce(), 2);
    expect(await pending(), {'unpaid-up', 'partial-up', 'unpaid-local'});

    // The prefs flag makes it a one-time migration.
    await repo.markSalesBackedUp({unpaidUp.id: unpaidUp.updatedAt});
    expect(await repo.requeueUnpaidSalesOnce(), 0);
    expect(await pending(), isNot(contains('unpaid-up')));
  });

  test('clearAllLocalSales empties the ledger and its cache', () async {
    final repo = SaleRepository();
    await repo.insertSale(_sale('x', DateTime.now()));
    await repo.clearAllLocalSales();
    expect(await repo.getAllSales(), isEmpty);
    expect(await repo.getTotalSalesCount(), 0);
  });

  group('legacy SharedPreferences ledger', () {
    test('is migrated, archived to a file and removed from prefs', () async {
      final now = DateTime.now();
      await storage.saveData(
        AppDatabase.legacySalesKey,
        jsonEncode([
          _sale('l1', now).toMap(),
          _sale('l-dead', now).toMap(),
          {'broken': true},
        ]),
      );
      await storage.saveData(
          AppDatabase.legacyDeletedSaleIdsKey, jsonEncode(['l-dead']));
      await openFresh();

      final repo = SaleRepository();
      expect((await repo.getAllSales()).map((s) => s.id), ['l1']);
      expect(await repo.getDeletedSaleIds(), contains('l-dead'));
      expect(await storage.hasData(AppDatabase.legacySalesKey), isFalse);
      expect(await storage.hasData(AppDatabase.legacyDeletedSaleIdsKey),
          isFalse);
      final archive = File(
          '${tmp.path}${Platform.pathSeparator}legacy_sales_backup.json');
      expect(archive.readAsStringSync(), contains('l1'));
    });

    test('after an older app migrated, only rows it wrote later are copied',
        () async {
      final file = '${tmp.path}${Platform.pathSeparator}upgrade.db';
      await openFresh(path: file);
      final repo = SaleRepository();
      final t0 = DateTime.now().subtract(const Duration(days: 2));
      final kept = _sale('kept', t0, paid: 4);
      await repo.insertSale(kept);
      await AppDatabase.instance.setMeta(AppDatabase.metaSalesMigrated, '1');

      // The old app never removed the blob: it still holds the migrated
      // history, a sale cleared with another shop's data (older, not in
      // SQLite), a repayment and a sale it wrote after a SQLite write failed.
      await storage.saveData(
        AppDatabase.legacySalesKey,
        jsonEncode([
          _sale('kept', t0,
                  updatedAt: t0.add(const Duration(hours: 2)), paid: 10)
              .toMap(),
          _sale('other-shop', t0.subtract(const Duration(hours: 1))).toMap(),
          _sale('late', t0.add(const Duration(hours: 1))).toMap(),
        ]),
      );
      await openFresh(path: file);

      final ids = (await SaleRepository().getAllSales()).map((s) => s.id);
      expect(ids, unorderedEquals(['kept', 'late']));
      // The newer blob version wins and is queued for upload.
      expect((await SaleRepository().getSaleById('kept'))!.amountPaid, 10);
      final pending = (await SaleRepository().getSalesNotBackedUp())!
          .map((s) => s.id);
      expect(pending, containsAll(['kept', 'late']));
      expect(await storage.hasData(AppDatabase.legacySalesKey), isFalse);
    });

    test('a migrated ledger with no legacy row left copies nothing', () async {
      final file = '${tmp.path}${Platform.pathSeparator}switched.db';
      await openFresh(path: file);
      await AppDatabase.instance.setMeta(AppDatabase.metaSalesMigrated, '1');
      // Every blob row is another shop's (SQLite was cleared on the switch).
      await storage.saveData(
        AppDatabase.legacySalesKey,
        jsonEncode([_sale('previous-shop', DateTime.now()).toMap()]),
      );
      await openFresh(path: file);
      expect(await SaleRepository().getAllSales(), isEmpty);
      expect(await storage.hasData(AppDatabase.legacySalesKey), isFalse);
    });

    test('a failed open falls back to prefs and switches back to SQLite',
        () async {
      // A directory is not a database file: the open fails.
      await openFresh(path: tmp.path);
      final repo = SaleRepository();
      final now = DateTime.now();
      expect(await repo.insertSale(_sale('offline', now)), isTrue);
      expect((await repo.getAllSales()).single.id, 'offline');
      expect(await storage.hasData(AppDatabase.fallbackSalesKey), isTrue);

      // SQLite works again: the next attempt opens it and merges the blob.
      await AppDatabase.instance.debugReset(
          path: inMemoryDatabasePath, archiveDir: tmp);
      SaleRepository.debugExpireSqliteRetry();
      expect(await repo.getSalesNotBackedUp(), isNotNull);
      expect((await repo.getAllSales()).single.id, 'offline');
      expect(await storage.hasData(AppDatabase.fallbackSalesKey), isFalse);
      expect(await repo.insertSale(_sale('online', now)), isTrue);
      expect(await storage.hasData(AppDatabase.fallbackSalesKey), isFalse);
    });

    test('an unreadable blob is left in place and not marked migrated',
        () async {
      await storage.saveData(AppDatabase.legacySalesKey, '{not json');
      await openFresh();
      expect(await SaleRepository().getAllSales(), isEmpty);
      expect(await storage.getData(AppDatabase.legacySalesKey), '{not json');
      expect(await AppDatabase.instance.getMeta(AppDatabase.metaSalesMigrated),
          isNot('1'));
    });
  });
}
