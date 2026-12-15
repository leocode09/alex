import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/services/bluetooth_sync_service.dart';
import 'package:alex/services/sync_service.dart';

/// Two fake phones joined by an in-memory "Bluetooth" link.
class _Air {
  final Map<String, _FakeTransport> phones = {};
  int _nextId = 1;
  final Map<int, (int, _FakeTransport)> peerOf = {};

  void link(_FakeTransport from, _FakeTransport to, int fromId, int toId) {
    peerOf[fromId] = (toId, to);
    peerOf[toId] = (fromId, from);
  }
}

class _FakeTransport implements BtTransport {
  _FakeTransport(this.air, this.address, this.name) {
    air.phones[address] = this;
  }
  final _Air air;
  final String address;
  final String name;
  final _events = StreamController<Map<String, Object?>>.broadcast();
  bool listening = false;

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  void emit(Map<String, Object?> e) => scheduleMicrotask(() => _events.add(e));

  @override
  Future<({bool available, bool enabled, bool listening})> state() async =>
      (available: true, enabled: true, listening: listening);

  @override
  Future<List<BtDevice>> bondedDevices() async => [
        for (final p in air.phones.values)
          if (p != this) BtDevice(name: p.name, address: p.address),
      ];

  @override
  Future<bool> startServer() async => listening = true;

  @override
  Future<void> stopServer() async => listening = false;

  @override
  Future<int> connect(String address) async {
    final other = air.phones[address];
    if (other == null || !other.listening) throw StateError('unreachable');
    final mine = air._nextId++;
    final theirs = air._nextId++;
    air.link(this, other, mine, theirs);
    emit({
      'type': 'connected',
      'id': mine,
      'address': address,
      'name': other.name,
      'incoming': false,
    });
    other.emit({
      'type': 'connected',
      'id': theirs,
      'address': this.address,
      'name': name,
      'incoming': true,
    });
    return mine;
  }

  @override
  Future<void> write(int id, Uint8List data) async {
    final peer = air.peerOf[id];
    if (peer == null) throw StateError('closed');
    // Deliver in two pieces to exercise line reassembly.
    final cut = data.length ~/ 2;
    peer.$2.emit({'type': 'data', 'id': peer.$1, 'data': data.sublist(0, cut)});
    peer.$2.emit({'type': 'data', 'id': peer.$1, 'data': data.sublist(cut)});
  }

  @override
  Future<void> close(int id) async {
    final peer = air.peerOf.remove(id);
    if (peer == null) return;
    air.peerOf.remove(peer.$1);
    emit({'type': 'closed', 'id': id});
    peer.$2.emit({'type': 'closed', 'id': peer.$1});
  }

  @override
  Future<void> openSettings() async {}
}

SyncData _withProducts(String prefix, int n) {
  final now = DateTime(2026, 12, 15);
  return SyncData(
    products: [
      for (var i = 0; i < n; i++)
        Product(
          id: '$prefix$i',
          name: 'Item $prefix$i',
          price: 100,
          stock: 3,
          createdAt: now,
          updatedAt: now,
        ),
    ],
    categories: const [],
    customers: const [],
    employees: const [],
    expenses: const [],
    sales: const [],
    stores: const [],
    deviceId: prefix,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  test('two phones of a shop swap their data both ways', () async {
    final air = _Air();
    final gotA = <SyncData>[];
    final gotB = <SyncData>[];
    DateTime? askedSince;
    final a = BluetoothSyncService.forTest(
      _FakeTransport(air, 'AA', 'Till'),
      exporter: (since) async {
        askedSince = since;
        return _withProducts('a', 30);
      },
      importer: (d) async {
        gotA.add(d);
        return SyncResult(success: true, productsImported: d.products.length);
      },
      deviceId: 'phone-a',
    );
    final b = BluetoothSyncService.forTest(
      _FakeTransport(air, 'BB', 'Store'),
      exporter: (_) async => _withProducts('b', 2000),
      importer: (d) async {
        gotB.add(d);
        return SyncResult(success: true, productsImported: d.products.length);
      },
      deviceId: 'phone-b',
    );
    await a.setShop('shop-1');
    await b.setShop('shop-1');

    final phones = await a.pairedPhones();
    expect(phones.single.address, 'BB');
    expect(await a.syncWith(phones.single), isTrue);
    await pumpEventQueue();

    expect(gotB.expand((d) => d.products).length, 30);
    expect(gotA.expand((d) => d.products).length, 2000);
    expect(askedSince, isNull, reason: 'first sync sends everything');
    expect(a.lastSyncedWith('BB'), isNotNull);
    expect(b.lastSyncedWith('AA'), isNotNull);

    // The next sync sends only what changed since.
    expect(await a.syncWith(phones.single), isTrue);
    expect(askedSince, isNotNull);

    await a.setShop(null);
    await b.setShop(null);
  });

  test('a phone of another shop gets nothing', () async {
    final air = _Air();
    final gotA = <SyncData>[];
    final gotB = <SyncData>[];
    final a = BluetoothSyncService.forTest(
      _FakeTransport(air, 'AA', 'Till'),
      exporter: (_) async => _withProducts('a', 5),
      importer: (d) async {
        gotA.add(d);
        return SyncResult(success: true);
      },
      deviceId: 'phone-a',
    );
    final b = BluetoothSyncService.forTest(
      _FakeTransport(air, 'BB', 'Other'),
      exporter: (_) async => _withProducts('b', 5),
      importer: (d) async {
        gotB.add(d);
        return SyncResult(success: true);
      },
      deviceId: 'phone-b',
    );
    await a.setShop('shop-1');
    await b.setShop('shop-2');

    final phones = await a.pairedPhones();
    expect(await a.syncWith(phones.single), isFalse);
    await pumpEventQueue();
    expect(gotA, isEmpty);
    expect(gotB, isEmpty);
    expect(a.lastSyncedWith('BB'), isNull);

    await a.setShop(null);
    await b.setShop(null);
  });
}
