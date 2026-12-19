import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/services/bluetooth_sync_service.dart';
import 'package:alex/services/cloud/shop_lan_key_service.dart';
import 'package:alex/services/sync_service.dart';

/// Fake phones joined by in-memory "Bluetooth" links.
class _Air {
  final Map<String, _FakeTransport> phones = {};

  /// Paired couples ("AA|BB"); null: every phone is paired with every other.
  Set<String>? pairs;

  /// Other paired devices (printers, keyboards...), paired with every phone.
  final List<BtDevice> extras = [];

  /// Every dial, as 'from>to'.
  final List<String> dialled = [];
  int _nextId = 1;
  final Map<int, (int, _FakeTransport)> peerOf = {};

  bool paired(String a, String b) =>
      pairs == null || pairs!.contains('$a|$b') || pairs!.contains('$b|$a');

  void link(_FakeTransport from, _FakeTransport to, int fromId, int toId) {
    peerOf[fromId] = (toId, to);
    peerOf[toId] = (fromId, from);
  }

  /// The phones at [a] and [b] lose each other (out of range).
  void drop(String a, String b) {
    for (final entry in peerOf.entries.toList()) {
      final (otherId, other) = entry.value;
      if (other.address != b) continue;
      final mine = peerOf[otherId];
      if (mine == null || mine.$2.address != a) continue;
      unawaited(mine.$2.close(entry.key));
    }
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
          if (p != this && air.paired(address, p.address))
            BtDevice(
              name: p.name,
              address: p.address,
              majorClass: 0x0200,
              type: 3,
            ),
        ...air.extras,
      ];

  @override
  Future<bool> startServer() async => listening = true;

  @override
  Future<void> stopServer() async => listening = false;

  @override
  Future<int> connect(String address) async {
    air.dialled.add('${this.address}>$address');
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

/// A phone on ALEX 1.0.29 or older (protocol version 1): it syncs once per
/// link and then closes it. Sends no data of its own.
class _OldPhone extends _FakeTransport {
  _OldPhone(super.air, super.address, super.name, String shopId)
      : shopKey = ShopLanKeyService.keyForShop(shopId) {
    listening = true;
  }

  final String shopKey;
  final List<int> _buffer = [];
  int? _id;
  bool _sentAck = false;
  bool _gotAck = false;
  int hellos = 0;
  bool closedLink = false;

  @override
  void emit(Map<String, Object?> e) {
    switch (e['type']) {
      case 'connected':
        _id = e['id'] as int;
        _sentAck = false;
        _gotAck = false;
        _send({
          'type': 'bt_hello',
          'id': 'old-phone',
          'name': 'Old phone',
          'tag': ShopLanKeyService.tagFor(shopKey),
          'nonce': 'old-nonce',
        });
      case 'data':
        _buffer.addAll(e['data'] as List<int>);
        var nl = _buffer.indexOf(10);
        while (nl >= 0) {
          final line = utf8.decode(_buffer.sublist(0, nl), allowMalformed: true);
          _buffer.removeRange(0, nl + 1);
          _onLine(line);
          nl = _buffer.indexOf(10);
        }
    }
  }

  void _onLine(String line) {
    if (!line.startsWith('{"type":"bt_')) return; // sync frames: dropped
    final msg = jsonDecode(line) as Map<String, dynamic>;
    switch (msg['type']) {
      case 'bt_hello':
        hellos++;
        _send({
          'type': 'bt_proof',
          'proof': ShopLanKeyService.proofFor(
              shopKey, msg['nonce'] as String, 'old-phone'),
        });
      case 'bt_proof':
        _send({'type': 'bt_done'});
      case 'bt_done':
        _send({'type': 'bt_ack', 'ok': true});
        _sentAck = true;
        _maybeClose();
      case 'bt_ack':
        _gotAck = true;
        _maybeClose();
    }
  }

  void _send(Map<String, Object?> msg) {
    final id = _id!;
    scheduleMicrotask(() => unawaited(write(
        id, Uint8List.fromList(utf8.encode('${jsonEncode(msg)}\n')))));
  }

  void _maybeClose() {
    if (!_sentAck || !_gotAck) return;
    final id = _id!;
    closedLink = true;
    Future<void>.delayed(const Duration(milliseconds: 5), () => close(id));
  }
}

/// A phone running the sync service over a fake transport, with a little
/// product catalog of its own.
class _Phone {
  _Phone(
    _Air air,
    String address,
    String name,
    this.deviceId, {
    Set<String> excluded = const {},
  }) : transport = _FakeTransport(air, address, name) {
    service = BluetoothSyncService.forTest(
      transport,
      exporter: (since) async {
        asked.add(since);
        return _data([
          for (final p in products.values)
            if (since == null || !p.updatedAt.isBefore(since)) p,
        ]);
      },
      importer: (d) async {
        var changed = 0;
        for (final p in d.products) {
          final mine = products[p.id];
          if (mine == null || mine.updatedAt.isBefore(p.updatedAt)) {
            products[p.id] = p;
            changed++;
          }
        }
        return SyncResult(success: true, productsImported: changed)
          ..changed = changed > 0;
      },
      deviceId: deviceId,
      deviceName: name,
      excludedAddresses: excluded,
    );
  }

  final String deviceId;
  final _FakeTransport transport;
  late final BluetoothSyncService service;
  final Map<String, Product> products = {};
  final List<DateTime?> asked = [];

  /// [n] products made before today (outside the live delta window).
  void seed(String prefix, int n) {
    final then = DateTime(2026, 12, 15);
    for (var i = 0; i < n; i++) {
      products['$prefix$i'] = _product('$prefix$i', then);
    }
  }

  /// A product made now, as at the till.
  void add(String id) => products[id] = _product(id, DateTime.now());

  Future<void> start([String shop = 'shop-1']) => service.setShop(shop);
  Future<void> stop() => service.setShop(null);
}

Product _product(String id, DateTime at) => Product(
      id: id,
      name: 'Item $id',
      price: 100,
      stock: 3,
      createdAt: at,
      updatedAt: at,
    );

SyncData _data(List<Product> products) => SyncData(
      products: products,
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deviceId: 'test',
    );

Future<void> _until(bool Function() ok, {String? what}) async {
  final end = DateTime.now().add(const Duration(seconds: 20));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for ${what ?? 'it'}');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    BluetoothSyncService.pushDebounce = const Duration(milliseconds: 20);
    BluetoothSyncService.reconnectDelay = const Duration(milliseconds: 50);
  });

  test('two phones swap their data, stay connected and send each change',
      () async {
    final air = _Air();
    final a = _Phone(air, 'AA', 'Till', 'phone-a')..seed('a', 30);
    final b = _Phone(air, 'BB', 'Store', 'phone-b')..seed('b', 2000);
    await a.start();
    await b.start();

    // Opening the shop connects paired phones without a tap.
    await _until(
        () => a.service.isConnected('BB') && b.service.isConnected('AA'),
        what: 'the link');
    expect(a.products.length, 2030);
    expect(b.products.length, 2030);
    expect(a.asked.first, isNull, reason: 'first sync sends everything');
    expect(b.asked.first, isNull);
    expect(a.service.lastSyncedWith('BB'), isNotNull);
    expect(b.service.lastSyncedWith('AA'), isNotNull);
    expect(a.service.connectedCount, 1);

    // A sale on one phone reaches the other at once, over the same link.
    final links = air.peerOf.length;
    a.add('sold-1');
    a.service.triggerSync(reason: 'sale');
    await _until(() => b.products.containsKey('sold-1'), what: 'the change');
    expect(a.asked.last, isNotNull, reason: 'only what changed is sent');
    expect(air.peerOf.length, links, reason: 'no new connection');

    b.add('sold-2');
    b.service.triggerSync(reason: 'sale');
    await _until(() => a.products.containsKey('sold-2'), what: 'the reply');

    // Sync now goes over the open link too.
    a.add('sold-3');
    expect(await a.service.syncWith(const BtDevice(name: 'Store', address: 'BB')),
        isTrue);
    await _until(() => b.products.containsKey('sold-3'));

    await a.stop();
    await b.stop();
  });

  test('a phone of another shop gets nothing', () async {
    final air = _Air();
    final a = _Phone(air, 'AA', 'Till', 'phone-a')..seed('a', 5);
    final b = _Phone(air, 'BB', 'Other', 'phone-b')..seed('b', 5);
    await a.start('shop-1');
    await b.start('shop-2');

    final phones = await a.service.pairedPhones();
    expect(await a.service.syncWith(phones.single), isFalse);
    await pumpEventQueue();
    expect(a.products.length, 5);
    expect(b.products.length, 5);
    expect(a.service.lastSyncedWith('BB'), isNull);
    expect(a.service.isConnected('BB'), isFalse);

    await a.stop();
    await b.stop();
  });

  test('printers, keyboards, mice and headsets are left out', () async {
    final air = _Air();
    air.extras.addAll(const [
      BtDevice(name: 'XP-58', address: 'P1', majorClass: 0x0600, type: 1),
      BtDevice(name: 'K380', address: 'K1', majorClass: 0x0500, type: 1),
      BtDevice(name: 'Mouse', address: 'M1', majorClass: 0x0500, type: 3),
      BtDevice(name: 'Buds', address: 'H1', majorClass: 0x0400, type: 3),
      BtDevice(name: 'Band', address: 'W1', majorClass: 0x0700, type: 2),
      // Low energy only: cannot hold the sync link, whatever its class.
      BtDevice(name: 'MPT-II', address: 'P2', majorClass: 0x0200, type: 2),
      // The receipt printer ALEX prints to, whatever it says it is.
      BtDevice(name: 'Shop printer', address: 'P3:00', majorClass: 0x0200),
      BtDevice(name: 'Laptop', address: 'PC', majorClass: 0x0100, type: 1),
    ]);
    final a = _Phone(air, 'AA', 'Till', 'phone-a', excluded: {'p3:00'})
      ..seed('a', 3);
    final b = _Phone(air, 'BB', 'Store', 'phone-b')..seed('b', 3);

    final devices = await a.service.pairedDevices();
    expect(devices.phones.map((d) => d.address), unorderedEquals(['BB', 'PC']));
    expect(devices.leftOut.map((d) => d.address),
        unorderedEquals(['P1', 'K1', 'M1', 'H1', 'W1', 'P2', 'P3:00']));
    expect(devices.phones.firstWhere((d) => d.address == 'PC').kind,
        BtDeviceKind.computer);

    await a.start();
    await b.start();
    await _until(() => a.service.isConnected('BB'));
    for (final left in devices.leftOut) {
      expect(air.dialled, isNot(contains('AA>${left.address}')));
    }

    await a.stop();
    await b.stop();
  });

  test('several phones at once, and changes pass along a chain', () async {
    final air = _Air()..pairs = {'AA|BB', 'BB|CC', 'BB|DD'};
    final a = _Phone(air, 'AA', 'Till', 'phone-a')..seed('a', 4);
    final b = _Phone(air, 'BB', 'Store', 'phone-b')..seed('b', 4);
    final c = _Phone(air, 'CC', 'Back', 'phone-c')..seed('c', 4);
    final d = _Phone(air, 'DD', 'Van', 'phone-d')..seed('d', 4);
    for (final p in [a, b, c, d]) {
      await p.start();
    }
    await _until(() => b.service.connectedCount == 3, what: 'three links');
    await _until(
        () => [a, c, d].every((p) => p.service.connectedCount == 1),
        what: 'every phone linked');

    // A and C are not paired: B passes A's sale on to C and D.
    a.add('sold-a');
    a.service.triggerSync(reason: 'sale');
    await _until(
        () => [b, c, d].every((p) => p.products.containsKey('sold-a')),
        what: 'the sale everywhere');

    c.add('sold-c');
    c.service.triggerSync(reason: 'sale');
    await _until(
        () => [a, b, d].every((p) => p.products.containsKey('sold-c')),
        what: 'the second sale everywhere');

    for (final p in [a, b, c, d]) {
      await p.stop();
    }
  });

  test('a phone that drops out is connected again', () async {
    final air = _Air();
    final a = _Phone(air, 'AA', 'Till', 'phone-a')..seed('a', 3);
    final b = _Phone(air, 'BB', 'Store', 'phone-b')..seed('b', 3);
    await a.start();
    await b.start();
    await _until(() => a.service.isConnected('BB'));

    air.drop('AA', 'BB');
    await _until(() => !a.service.isConnected('BB'), what: 'the drop');
    await _until(
        () => a.service.isConnected('BB') && b.service.isConnected('AA'),
        what: 'the new link');

    a.add('after');
    a.service.triggerSync(reason: 'sale');
    await _until(() => b.products.containsKey('after'));

    await a.stop();
    await b.stop();
  });

  test('two phones that dial each other at once keep one link', () async {
    final air = _Air();
    final a = _Phone(air, 'AA', 'Till', 'phone-a')..seed('a', 3);
    final b = _Phone(air, 'BB', 'Store', 'phone-b')..seed('b', 3);
    a.transport.listening = true;
    b.transport.listening = true;
    await Future.wait([a.start(), b.start()]);
    await _until(
        () => a.service.isConnected('BB') && b.service.isConnected('AA'));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(air.peerOf.length, 2, reason: 'one link has two ends');
    expect(a.service.connectedCount, 1);
    expect(b.service.connectedCount, 1);
    expect(a.products.length, 6);
    expect(b.products.length, 6);

    await a.stop();
    await b.stop();
  });

  test('an older phone is synced once per link, as before', () async {
    final air = _Air();
    final old = _OldPhone(air, 'OO', 'Old phone', 'shop-1');
    final a = _Phone(air, 'AA', 'Till', 'phone-a')..seed('a', 3);
    await a.start();

    await _until(() => old.closedLink, what: 'the old phone to finish');
    await _until(() => !a.service.isSyncing('OO'));
    expect(a.service.lastSyncedWith('OO'), isNotNull);
    expect(a.service.isConnected('OO'), isFalse);
    expect(a.service.logs.join('\n'), contains('Synced with Old phone'));
    expect(old.hellos, 1);

    await a.stop();
  });

  test('a phone that does not answer is tried less and less often', () {
    Duration known(int n) => BluetoothSyncService.retryDelay(n, knownPeer: true);
    Duration unknown(int n) =>
        BluetoothSyncService.retryDelay(n, knownPeer: false);
    expect(known(1), const Duration(seconds: 30));
    expect(known(2), const Duration(minutes: 1));
    expect(known(4), const Duration(minutes: 4));
    expect(known(9), const Duration(minutes: 5));
    expect(unknown(1), const Duration(minutes: 3));
    expect(unknown(3), const Duration(minutes: 12));
    expect(unknown(20), const Duration(hours: 1));
  });
}
