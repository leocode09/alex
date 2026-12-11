import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/customer_credit_entry.dart';
import 'package:alex/models/employee.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/services/cloud/cloud_entity_mapper.dart';

final _t0 = DateTime(2026, 3, 1, 9);
final _t1 = _t0.add(const Duration(minutes: 1));
final _t2 = _t0.add(const Duration(minutes: 2));

SyncRecord _product(String id, DateTime updatedAt) => SyncRecord.of(
      SyncCollections.products,
      Product(id: id, name: id, price: 1, stock: 1, updatedAt: updatedAt),
    );

SyncRecord _sale(String id, DateTime updatedAt) => SyncRecord.of(
      SyncCollections.sales,
      Sale(
        id: id,
        items: [
          SaleItem(productId: 'p', productName: 'P', quantity: 1, price: 5)
        ],
        total: 5,
        paymentMethod: 'cash',
        employeeId: 'e',
        createdAt: updatedAt,
        updatedAt: updatedAt,
      ),
    );

CloudPushPlan _plan({
  List<SyncRecord> records = const [],
  Map<String, List<String>> tombstones = const {},
  Map<String, int> known = const {},
  Set<String> pushed = const {},
  bool Function(String)? deferred,
}) {
  return CloudPushPlanner.plan(
    records: records,
    tombstones: tombstones,
    knownRemoteVersions: known,
    pushedTombstones: pushed,
    isDeferred: deferred,
  );
}

void main() {
  group('echo suppression (known remote versions)', () {
    test('skips versions the cloud already has, uploads newer local edits', () {
      final plan = _plan(
        records: [
          _product('same', _t1),
          _product('older-local', _t0),
          _product('newer-local', _t2),
          _product('unknown', _t0),
        ],
        known: {
          'products/same': _t1.millisecondsSinceEpoch,
          'products/older-local': _t1.millisecondsSinceEpoch,
          'products/newer-local': _t1.millisecondsSinceEpoch,
        },
      );
      expect(plan.writes.map((w) => w.key),
          ['products/newer-local', 'products/unknown']);
    });

    test('an empty delta plans no writes', () {
      final plan = _plan();
      expect(plan.isEmpty, isTrue);
      expect(plan.deferredCount, 0);
    });

    test('duplicate records in one delta are written once', () {
      final plan = _plan(records: [_product('a', _t1), _product('a', _t1)]);
      expect(plan.writes, hasLength(1));
    });
  });

  group('tombstones', () {
    test('uploaded once: already-pushed tombstones are skipped', () {
      final plan = _plan(
        tombstones: {
          SyncCollections.products: ['x', 'y'],
          SyncCollections.sales: ['s'],
        },
        pushed: {'products/x'},
      );
      expect(plan.writes.every((w) => w.isTombstone), isTrue);
      expect(plan.writes.map((w) => w.key), ['products/y', 'sales/s']);
    });

    test('a locally deleted record is never uploaded live', () {
      final plan = _plan(
        records: [_product('x', _t2)],
        tombstones: {
          SyncCollections.products: ['x'],
        },
      );
      expect(plan.writes.single.isTombstone, isTrue);
      expect(plan.writes.single.key, 'products/x');
    });

    test(
        'tombstone payload sets deleted: true; live payloads never write deleted',
        () {
      final live = CloudEntityMapper.toDoc(_product('a', _t0), deviceId: 'd');
      expect(live.containsKey(CloudFieldKeys.deleted), isFalse);
      expect(live[CloudFieldKeys.lastWriterDeviceId], 'd');
      final dead = CloudEntityMapper.tombstoneDoc('a', deviceId: 'd');
      expect(dead[CloudFieldKeys.deleted], isTrue);
    });
  });

  group('LAN-only legacy collections', () {
    test('employees and stores are never uploaded, live or deleted', () {
      final employee = SyncRecord.of(
        SyncCollections.employees,
        Employee(
          id: 'e1',
          name: 'E',
          email: 'e@x',
          role: 'staff',
          updatedAt: _t1,
        ),
      );
      final plan = _plan(
        records: [employee, _product('p', _t1)],
        tombstones: {
          SyncCollections.employees: ['e2'],
          SyncCollections.stores: ['s1'],
          SyncCollections.products: ['gone'],
        },
      );
      expect(plan.writes.map((w) => w.key), ['products/p', 'products/gone']);
      expect(plan.deferredCount, 0);
    });

    test('cloud collections are every collection except the LAN-only ones', () {
      expect(SyncCollections.cloud.toSet(),
          SyncCollections.all.toSet().difference(SyncCollections.lanOnly));
    });
  });

  group('peer relay deferral and watermark', () {
    test('records just received from a LAN peer are deferred', () {
      final plan = _plan(
        records: [_product('lan', _t1), _product('mine', _t2), _sale('s', _t0)],
        tombstones: {
          SyncCollections.products: ['lan-dead'],
        },
        deferred: (key) =>
            key == 'products/lan' ||
            key == 'sales/s' ||
            key == 'products/lan-dead',
      );
      expect(plan.writes.map((w) => w.key), ['products/mine']);
      expect(plan.deferredCount, 3);
      // Sales are re-selected through the backed_up flag, so only the
      // non-sale record holds the watermark back.
      expect(plan.earliestDeferredVersion, _t1);
    });

    test('watermark: capture time, held back by deferrals, never backwards',
        () {
      expect(
        CloudPushPlanner.nextWatermark(capturedAt: _t2),
        _t2,
      );
      expect(
        CloudPushPlanner.nextWatermark(
            previous: _t0, capturedAt: _t2, earliestDeferred: _t1),
        _t1,
      );
      expect(
        CloudPushPlanner.nextWatermark(
            previous: _t2,
            capturedAt: _t2.add(const Duration(minutes: 1)),
            earliestDeferred: _t0),
        _t2,
      );
    });

    test('batches never exceed the limit', () {
      final chunks =
          CloudPushPlanner.chunk(List<int>.generate(1000, (i) => i), 450);
      expect(chunks.map((c) => c.length), [450, 450, 100]);
      expect(CloudPushPlanner.chunk(<int>[], 450), isEmpty);
    });
  });

  group('CloudEntityMapper', () {
    test('sales carry a queryable amountDue and decode without bookkeeping',
        () {
      final record = SyncRecord.of(
        SyncCollections.sales,
        Sale(
          id: 's1',
          items: [
            SaleItem(productId: 'p', productName: 'P', quantity: 1, price: 8)
          ],
          total: 8,
          amountPaid: 3,
          paymentMethod: 'Pay Later',
          employeeId: 'e',
        ),
      );
      final doc = CloudEntityMapper.toDoc(record, deviceId: 'd');
      expect(doc[CloudFieldKeys.amountDue], 5);

      final fromServer = Map<String, dynamic>.from(doc)
        ..[CloudFieldKeys.cloudUpdatedAt] =
            Timestamp.fromMillisecondsSinceEpoch(42)
        ..[CloudFieldKeys.deleted] = false;
      expect(CloudEntityMapper.cloudUpdatedAtMs(fromServer), 42);
      expect(CloudEntityMapper.isDeleted(fromServer), isFalse);
      final sale = CloudEntityMapper.saleFromDoc(fromServer)!;
      expect(sale.amountDue, 5);
      expect(sale.id, 's1');
    });

    test('append-only ledgers decode with createdAt as version', () {
      final entry = CustomerCreditEntry(
        id: 'c1',
        customerId: 'cu',
        type: CustomerCreditEntryType.bonus,
        amount: 2,
        createdAt: _t1,
      );
      final record = CloudEntityMapper.recordFromDoc(
        SyncCollections.customerCreditEntries,
        entry.toMap(),
      )!;
      expect(record.version, _t1);
      expect(SyncCollections.appendOnly, contains(record.collection));
    });
  });

  group('CloudSyncState', () {
    test('remembers only newer remote versions', () {
      final state = CloudSyncState.empty('shop')
        ..rememberRemote('products/a', 10)
        ..rememberRemote('products/a', 5);
      expect(state.knownRemote['products/a'], 10);
    });

    test('prune drops entries older than the delta window only', () {
      const grace = Duration(minutes: 2);
      final state = CloudSyncState.empty('shop');
      final watermark = _t0.add(const Duration(days: 1));
      state.knownRemote['products/old'] = _t0.millisecondsSinceEpoch;
      state.knownRemote['products/recent'] = watermark.millisecondsSinceEpoch;
      state.prune(grace); // No watermark yet: nothing is pruned.
      expect(state.knownRemote, hasLength(2));
      state.pushWatermarkMs = watermark.millisecondsSinceEpoch;
      state.prune(grace);
      expect(state.knownRemote.keys, ['products/recent']);
    });

    test('serialization round-trips', () {
      final state = CloudSyncState.empty('shop')
        ..pushWatermarkMs = 100
        ..settingsPushedMs = 7
        ..settingsRemoteMs = 8
        ..lastSyncAtMs = 9;
      state.cursors['sales'] = 55;
      state.knownRemote['products/a'] = 3;
      state.pushedTombstones.add('sales/x');

      final copy = CloudSyncState.empty('shop')
        ..applyJson(
          meta: state.metaToJson(),
          known: state.knownToJson(),
          tombstones: state.pushedTombstones.toList(),
        );
      expect(copy.pushWatermarkMs, 100);
      expect(copy.cursors, {'sales': 55});
      expect(copy.knownRemote, {'products/a': 3});
      expect(copy.pushedTombstones, {'sales/x'});
      expect(copy.settingsPushedMs, 7);
      expect(copy.settingsRemoteMs, 8);
      expect(copy.lastSyncAtMs, 9);
    });

    test('reset forgets cursors, versions and tombstones', () {
      final state = CloudSyncState.empty('shop')
        ..pushWatermarkMs = 1
        ..settingsPushedMs = 1;
      state.cursors['products'] = 1;
      state.knownRemote['products/a'] = 1;
      state.pushedTombstones.add('products/b');
      state.reset();
      expect(state.pushWatermarkMs, isNull);
      expect(state.cursors, isEmpty);
      expect(state.knownRemote, isEmpty);
      expect(state.pushedTombstones, isEmpty);
      expect(state.settingsPushedMs, isNull);
    });
  });
}
