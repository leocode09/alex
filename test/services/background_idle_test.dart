import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/services/app_activity.dart';
import 'package:alex/services/peer_import_batcher.dart';
import 'package:alex/services/sync_event_bus.dart';
import 'package:alex/services/sync_service.dart';

Product _product(String id, DateTime at, {int stock = 3}) => Product(
      id: id,
      name: 'Item $id',
      price: 100,
      stock: stock,
      createdAt: at,
      updatedAt: at,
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

  final early = DateTime(2026, 12, 19, 8);
  final late = DateTime(2026, 12, 19, 9);

  setUp(() {
    AppActivity.instance.debugReset();
    AppActivity.idleAfter = const Duration(milliseconds: 30);
    PeerImportBatcher.instance.debugReset();
    PeerImportBatcher.idleInterval = const Duration(milliseconds: 80);
  });

  tearDown(() {
    AppActivity.instance.debugReset();
    PeerImportBatcher.instance.debugReset();
  });

  test('idle only after a while in the background, awake at once', () async {
    final activity = AppActivity.instance;
    activity.setBackground(true);
    expect(activity.isIdle, isFalse, reason: 'short trips change nothing');
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(activity.isIdle, isTrue);
    activity.setBackground(false);
    expect(activity.isIdle, isFalse);

    // Back before the delay: never idle.
    activity.setBackground(true);
    activity.setBackground(false);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(activity.isIdle, isFalse);
  });

  test('screens are not reloaded while idle, then once on return', () async {
    final events = <SyncEvent>[];
    final sub = SyncEventBus.instance.stream.listen(events.add);
    AppActivity.instance.setBackground(true);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    SyncEventBus.instance.emit(reason: 'a', collections: {'products'});
    await Future<void>.delayed(const Duration(milliseconds: 250));
    SyncEventBus.instance.emit(reason: 'b', collections: {'sales'});
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(events, isEmpty);

    AppActivity.instance.setBackground(false);
    await pumpEventQueue();
    expect(events, hasLength(1));
    expect(events.single.collections, {'products', 'sales'});
    await sub.cancel();
  });

  test('peer batches are gathered into one import while idle', () async {
    final imported = <SyncData>[];
    PeerImportBatcher.instance.importOverride = (data) async {
      imported.add(data);
      return SyncResult(success: true, productsImported: data.products.length)
        ..changed = true;
    };
    final batcher = PeerImportBatcher.instance;

    // In use: straight through.
    await batcher.import(_data([_product('p1', early)]));
    expect(imported, hasLength(1));

    AppActivity.instance.setBackground(true);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(batcher.holding, isTrue);
    final results = [
      batcher.import(_data([_product('p2', early)])),
      batcher.import(_data([_product('p2', late, stock: 9)])),
      batcher.import(_data([_product('p3', early)], deleted: ['old'])),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(imported, hasLength(1), reason: 'nothing imported yet');

    final done = await Future.wait(results);
    expect(imported, hasLength(2), reason: 'one import for all three');
    final merged = imported.last;
    expect(merged.products.map((p) => p.id), unorderedEquals(['p2', 'p3']));
    expect(merged.products.firstWhere((p) => p.id == 'p2').stock, 9,
        reason: 'the newest version wins');
    expect(merged.deletedProductIds, ['old']);
    expect(done.every((r) => r.success), isTrue);
  });

  test('gathered batches are imported as soon as the app is back', () async {
    final imported = <SyncData>[];
    PeerImportBatcher.instance.importOverride = (data) async {
      imported.add(data);
      return SyncResult(success: true);
    };
    PeerImportBatcher.idleInterval = const Duration(minutes: 3);
    AppActivity.instance.setBackground(true);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final result = PeerImportBatcher.instance.import(_data([_product('x', early)]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(imported, isEmpty);

    AppActivity.instance.setBackground(false);
    expect((await result).success, isTrue);
    expect(imported.single.products.single.id, 'x');
  });

  test('merging keeps every record, tombstone and the newest settings', () {
    final merged = SyncData.merge([
      _data([_product('a', late), _product('b', early)], deleted: ['d1']),
      _data([_product('a', early, stock: 1)], deleted: ['d1', 'd2']),
    ]);
    expect(merged.products, hasLength(2));
    expect(merged.products.firstWhere((p) => p.id == 'a').updatedAt, late,
        reason: 'an older copy arriving later does not win');
    expect(merged.deletedProductIds, unorderedEquals(['d1', 'd2']));
  });
}
