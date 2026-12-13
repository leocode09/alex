import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show inMemoryDatabasePath;

import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/db/app_database.dart';
import 'package:alex/services/lan_sync_service.dart';

import 'lan_fake_peer.dart';

const _shopKey = 'test-shop-lan-key';

// Port 0: any free port, so parallel test processes never collide.
LanSyncService _newService() => LanSyncService.forTesting(
      access: (_) async =>
          const LanAccess.allow(shopId: 'test-shop', key: _shopKey),
      deviceId: () async => 'service-device',
      listenPort: 0,
    );

Future<LanSyncService> _startService() async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final service = _newService();
  await service.initialize();
  await service.start();
  expect(
    service.isRunning,
    isTrue,
    reason: 'LAN service failed to start: '
        'status=${service.status} error=${service.lastError}',
  );
  return service;
}

Future<LanFakePeer> _connectVerifiedPeer(
  LanSyncService service, {
  String id = 'fake_peer',
}) async {
  final peer = await LanFakePeer.connect(
    id: id,
    key: _shopKey,
    port: service.listenPort,
  );
  await waitFor(
    () => service.connectedPeerIds.contains(id) && peer.serviceProved,
    timeout: const Duration(seconds: 10),
    label: 'mutual handshake with $id',
  );
  return peer;
}

/// End-to-end LAN sync latency probe: talks to the real [LanSyncService]
/// over a real loopback TCP socket and measures how long each direction of
/// the pipeline takes. Exists to catch regressions where sync still "works"
/// but stops being realtime.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('LAN sync round-trip stays realtime', () async {
    final service = await _startService();
    final peer = await _connectVerifiedPeer(service);

    // ---- inbound: peer pushes one product; measure until it is queryable ----
    final incoming = SyncData(
      products: [
        Product(
            id: 'inbound-1', name: 'Inbound Product', price: 1000, stock: 5),
      ],
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deviceId: 'fake_peer',
    );
    final inboundWatch = Stopwatch()..start();
    peer.send({
      'type': 'sync_data',
      'messageId': 'fake_peer-inbound-1',
      'protocolVersion': 2,
      'fromId': 'fake_peer',
      'fromName': 'FakePeer',
      'sentAt': DateTime.now().toIso8601String(),
      'data': incoming.toJson(),
    });
    await waitFor(
      () async {
        final products = await ProductRepository().getAllProducts();
        return products.any((p) => p.id == 'inbound-1');
      },
      timeout: const Duration(seconds: 15),
      label: 'inbound product imported',
    );
    inboundWatch.stop();

    // ---- outbound: local mutation; measure until the peer sees the frame ----
    await ProductRepository().insertProduct(
      Product(id: 'outbound-1', name: 'Outbound Product', price: 500, stock: 3),
    );
    final outboundWatch = Stopwatch()..start();
    service.triggerSync(reason: 'test_mutation');
    await waitFor(
      () => peer.sawSyncContaining('outbound-1'),
      timeout: const Duration(seconds: 15),
      label: 'outbound frame reaches peer',
    );
    outboundWatch.stop();

    // ---- outbound again immediately: exposes the min-interval floor ----
    await ProductRepository().insertProduct(
      Product(id: 'outbound-2', name: 'Second Product', price: 700, stock: 2),
    );
    final secondWatch = Stopwatch()..start();
    service.triggerSync(reason: 'test_mutation_2');
    await waitFor(
      () => peer.sawSyncContaining('outbound-2'),
      timeout: const Duration(seconds: 15),
      label: 'second outbound frame reaches peer',
    );
    secondWatch.stop();

    // ignore: avoid_print
    print(
        'LAN latency — inbound import: ${inboundWatch.elapsedMilliseconds}ms, '
        'outbound first: ${outboundWatch.elapsedMilliseconds}ms, '
        'outbound back-to-back: ${secondWatch.elapsedMilliseconds}ms');

    // Realtime expectations: inbound should be near-instant; first outbound is
    // debounce (800ms) + encode; back-to-back outbound may wait the 3s
    // min-sync-interval but must not exceed it by much.
    expect(inboundWatch.elapsedMilliseconds, lessThan(5000),
        reason: 'inbound import too slow');
    expect(outboundWatch.elapsedMilliseconds, lessThan(5000),
        reason: 'first outbound too slow');
    expect(secondWatch.elapsedMilliseconds, lessThan(8000),
        reason: 'back-to-back outbound too slow');

    await peer.close();
    await service.stop();
  }, timeout: const Timeout(Duration(minutes: 2)));

  // Same probe with a realistic multi-megabyte dataset: exercises the chunked
  // transport (split → N frames → reassembly → isolate parse → merge import)
  // and proves follow-up mutations ship as small deltas instead of another
  // full snapshot, while a newly connected peer still gets the full catalog.
  test('LAN sync stays realtime with a large chunked payload', () async {
    final service = await _startService();
    final peer = await _connectVerifiedPeer(service);

    // ~6000 products with descriptions — a few MB of JSON, forcing chunking.
    // Backdated so a later delta export can prove it excludes them.
    final bulkTimestamp = DateTime.now().subtract(const Duration(hours: 1));
    final bigCatalog = List<Product>.generate(6000, (i) {
      return Product(
        id: 'bulk-$i',
        name: 'Bulk product $i with a reasonably long display name',
        price: 1000 + i.toDouble(),
        costPrice: 800 + i.toDouble(),
        stock: 10 + (i % 50),
        barcode: 'BC-00000$i',
        description:
            'Synthetic catalog entry $i used to inflate the sync payload to a '
            'realistic multi-megabyte size so the chunk pipeline is exercised.',
        category: 'Category ${i % 25}',
        createdAt: bulkTimestamp,
        updatedAt: bulkTimestamp,
      );
    });

    final incoming = SyncData(
      products: bigCatalog,
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deviceId: 'fake_peer',
    );

    final payload = jsonEncode({
      'type': 'sync_data',
      'messageId': 'fake_peer-big-1',
      'protocolVersion': 2,
      'fromId': 'fake_peer',
      'fromName': 'FakePeer',
      'sentAt': DateTime.now().toIso8601String(),
      'data': incoming.toJson(),
    });
    final payloadBytes = utf8.encode(payload);
    // ignore: avoid_print
    print('scale test payload: '
        '${(payloadBytes.length / (1024 * 1024)).toStringAsFixed(2)} MB');

    // Send it the way a real peer does: as base64 sync_chunk frames.
    const chunkRawBytes = 192 * 1024;
    final chunkCount =
        (payloadBytes.length + chunkRawBytes - 1) ~/ chunkRawBytes;
    final inboundWatch = Stopwatch()..start();
    for (var i = 0; i < chunkCount; i++) {
      final start = i * chunkRawBytes;
      final end = (start + chunkRawBytes < payloadBytes.length)
          ? start + chunkRawBytes
          : payloadBytes.length;
      peer.send({
        'type': 'sync_chunk',
        'messageId': 'fake_peer-big-1',
        'protocolVersion': 3,
        'fromId': 'fake_peer',
        'fromName': 'FakePeer',
        'chunkIndex': i,
        'chunkCount': chunkCount,
        'encoding': 'base64_utf8',
        'payload': base64Encode(payloadBytes.sublist(start, end)),
        'sentAt': DateTime.now().toIso8601String(),
      });
    }

    await waitFor(
      () async {
        final products = await ProductRepository().getAllProducts();
        return products.length >= 6000;
      },
      timeout: const Duration(seconds: 60),
      label: 'large inbound payload imported',
    );
    inboundWatch.stop();

    await ProductRepository().insertProduct(
      Product(
          id: 'outbound-big', name: 'Post-import product', price: 1, stock: 1),
    );
    final outboundWatch = Stopwatch()..start();
    service.triggerSync(reason: 'test_mutation');
    await waitFor(
      () => peer.sawSyncContaining('outbound-big'),
      timeout: const Duration(seconds: 60),
      label: 'outbound change reaches peer',
    );
    outboundWatch.stop();

    // ignore: avoid_print
    print('LAN scale latency — inbound (chunked, $chunkCount chunks): '
        '${inboundWatch.elapsedMilliseconds}ms, outbound: '
        '${outboundWatch.elapsedMilliseconds}ms');

    expect(inboundWatch.elapsedMilliseconds, lessThan(20000),
        reason: 'chunked inbound too slow');
    expect(outboundWatch.elapsedMilliseconds, lessThan(20000),
        reason: 'outbound at scale too slow');

    // ---- delta path: the next mutation must go out as a small single
    // sync_data frame (not another multi-chunk snapshot), and quickly. ----
    final framesBeforeDelta = peer.received.length;
    await ProductRepository().insertProduct(
      Product(id: 'delta-product', name: 'Delta product', price: 2, stock: 2),
    );
    final deltaWatch = Stopwatch()..start();
    service.triggerSync(reason: 'test_delta');
    String? deltaFrame;
    await waitFor(
      () {
        for (final line in peer.received.skip(framesBeforeDelta)) {
          if (line.contains('"sync_data"') && line.contains('delta-product')) {
            deltaFrame = line;
            return true;
          }
        }
        return false;
      },
      timeout: const Duration(seconds: 30),
      label: 'delta frame reaches peer',
    );
    deltaWatch.stop();

    final newChunkFrames = peer.received
        .skip(framesBeforeDelta)
        .where((line) => line.contains('"sync_chunk"'))
        .length;
    // ignore: avoid_print
    print('delta latency: ${deltaWatch.elapsedMilliseconds}ms, '
        'frame size: ${deltaFrame!.length} chars, '
        'chunk frames after delta trigger: $newChunkFrames');

    expect(newChunkFrames, 0,
        reason: 'delta should be a single small frame, not a chunked snapshot');
    expect(deltaFrame!.contains('bulk-1000'), isFalse,
        reason: 'delta must not carry the unchanged bulk catalog');
    expect(deltaFrame!.length, lessThan(64 * 1024),
        reason: 'delta frame unexpectedly large');
    // 3s min-sync-interval + debounce dominate this figure by design.
    expect(deltaWatch.elapsedMilliseconds, lessThan(8000),
        reason: 'delta too slow');

    // ---- a newly connected peer gets the whole catalog (chunked full
    // snapshot), not just recent deltas. ----
    final second = await _connectVerifiedPeer(service, id: 'second_peer');
    final fullWatch = Stopwatch()..start();
    await waitFor(
      () => second.sawSyncContaining('"bulk-5999"'),
      timeout: const Duration(seconds: 60),
      label: 'full snapshot reaches newly connected peer',
    );
    fullWatch.stop();
    expect(
      second.received.any((line) => line.contains('"sync_chunk"')),
      isTrue,
      reason: 'a multi-megabyte snapshot must travel as chunks',
    );
    // ignore: avoid_print
    print('full snapshot to new peer: ${fullWatch.elapsedMilliseconds}ms');
    expect(fullWatch.elapsedMilliseconds, lessThan(20000),
        reason: 'full snapshot to a new peer too slow');

    await second.close();
    await peer.close();
    await service.stop();
  }, timeout: const Timeout(Duration(minutes: 3)));

  // The connect snapshot is the whole history, not the bounded periodic
  // one: a new, replaced or wiped phone in a shop without cloud backup has
  // no other way to get older paid sales back.
  test('a newly connected peer receives old paid sales', () async {
    await AppDatabase.instance.debugReset(path: inMemoryDatabasePath);
    SaleRepository.debugReset();
    try {
      final old = DateTime.now().subtract(const Duration(days: 90));
      await SaleRepository().insertSale(Sale(
        id: 'old-paid-sale',
        items: [
          SaleItem(productId: 'p', productName: 'P', quantity: 1, price: 10),
        ],
        total: 10,
        amountPaid: 10,
        paymentMethod: 'cash',
        employeeId: 'tester',
        createdAt: old,
        updatedAt: old,
      ));
      final service = await _startService();
      final peer = await _connectVerifiedPeer(service, id: 'new_phone');
      await waitFor(
        () => peer.sawSyncContaining('"old-paid-sale"'),
        timeout: const Duration(seconds: 20),
        label: 'old paid sale reaches the newly connected peer',
      );
      await peer.close();
      await service.stop();
    } finally {
      await AppDatabase.instance.debugReset();
      SaleRepository.debugReset();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('LAN handshake rejects devices without the shop key', () async {
    final service = await _startService();

    // 1. Different key: its tag does not match, so the hello is refused.
    final foreign = await LanFakePeer.connect(
      id: 'foreign_peer',
      key: 'another-shop-key',
      port: service.listenPort,
    );
    await waitFor(
      () => service.logs.any((l) => l.contains('not part of this shop')),
      timeout: const Duration(seconds: 5),
      label: 'foreign tag rejected',
    );
    expect(service.connectedPeerIds, isNot(contains('foreign_peer')));
    await foreign.close();

    // 2. Copied the public tag but cannot answer the challenge.
    final impostor = await LanFakePeer.connect(
      id: 'impostor_peer',
      key: _shopKey,
      proofKey: 'guessed-key',
      port: service.listenPort,
    );
    await waitFor(
      () => service.logs.any((l) => l.contains('could not prove')),
      timeout: const Duration(seconds: 5),
      label: 'bad proof rejected',
    );
    expect(service.connectedPeerIds, isNot(contains('impostor_peer')));
    await impostor.close();

    // 3. Pushes data before proving anything: dropped, never imported.
    final pusher = await LanFakePeer.connect(
      id: 'pusher_peer',
      key: _shopKey,
      sendHello: false,
      answerChallenges: false,
      port: service.listenPort,
    );
    pusher.send({
      'type': 'sync_data',
      'messageId': 'pusher-1',
      'protocolVersion': 2,
      'fromId': 'pusher_peer',
      'sentAt': DateTime.now().toIso8601String(),
      'data': SyncData(
        products: [
          Product(id: 'injected-1', name: 'Injected', price: 1, stock: 1),
        ],
        categories: const [],
        customers: const [],
        employees: const [],
        expenses: const [],
        sales: const [],
        stores: const [],
        deviceId: 'pusher_peer',
      ).toJson(),
    });
    await waitFor(
      () => pusher.closed,
      timeout: const Duration(seconds: 5),
      label: 'unverified sender disconnected',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final products = await ProductRepository().getAllProducts();
    expect(products.any((p) => p.id == 'injected-1'), isFalse);
    expect(pusher.received.any((l) => l.contains('"sync_')), isFalse,
        reason: 'no data may be sent to an unverified socket');
    await pusher.close();

    // 4. A real member of the shop is accepted.
    final member = await _connectVerifiedPeer(service, id: 'same_shop_peer');
    expect(member.serviceProved, isTrue);

    await member.close();
    await service.stop();
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('LAN handshake stores listen port for reconnect, not remotePort',
      () async {
    final service = await _startService();
    final peer = await _connectVerifiedPeer(service);
    try {
      expect(
        service.reconnectTargetPortForTesting('fake_peer'),
        LanSyncService.tcpPort,
      );
      expect(
        service.peers.singleWhere((p) => p.id == 'fake_peer').port,
        LanSyncService.tcpPort,
      );
    } finally {
      await peer.close();
      await service.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('LAN prune keeps connected and reconnecting peers', () async {
    final service = await _startService();
    final peer = await _connectVerifiedPeer(service);
    try {
      final stale = DateTime.now().subtract(const Duration(minutes: 5));
      service.setPeerLastSeenForTesting('fake_peer', stale);
      service.pruneLanPeersForTesting();
      expect(service.connectedPeerIds.contains('fake_peer'), isTrue);
      expect(service.peers.any((p) => p.id == 'fake_peer'), isTrue);

      await peer.close();
      await waitFor(
        () => !service.connectedPeerIds.contains('fake_peer'),
        timeout: const Duration(seconds: 10),
        label: 'socket drop unregisters peer',
      );

      service.setPeerLastSeenForTesting('fake_peer', stale);
      service.pruneLanPeersForTesting();
      expect(
        service.peers.any((p) => p.id == 'fake_peer'),
        isTrue,
        reason: 'reconnecting peers must survive announce timeout prune',
      );
      expect(
        service.reconnectTargetPortForTesting('fake_peer'),
        LanSyncService.tcpPort,
      );
    } finally {
      await peer.close();
      await service.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('stop during start wins and leaves nothing running', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final gate = Completer<LanAccess>();
    final service = LanSyncService.forTesting(
      access: (_) => gate.future,
      deviceId: () async => 'service-device',
    );
    final first = service.start();
    final second = service.start();
    expect(identical(first, second), isTrue,
        reason: 'overlapping start() calls share one in-flight start');

    await service.stop(status: LanSyncStatus.paused);
    gate.complete(const LanAccess.allow(shopId: 'test-shop', key: _shopKey));
    await first;
    expect(service.isRunning, isFalse);
    expect(service.status, LanSyncStatus.paused);

    // A fresh start after the aborted one works and binds the port.
    final restarted = _newService();
    await restarted.start();
    expect(restarted.isRunning, isTrue);
    await restarted.stop();
  });

  test('triggerSync never starts a stopped service', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    var resolved = 0;
    final service = LanSyncService.forTesting(
      access: (_) async {
        resolved++;
        return const LanAccess.allow(shopId: 'test-shop', key: _shopKey);
      },
      deviceId: () async => 'service-device',
    );
    service.triggerSync(reason: 'sale_created');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(service.isRunning, isFalse);
    expect(resolved, 0);
  });

  test('missing key keeps LAN off with lan_key_missing', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final service = LanSyncService.forTesting(
      access: (_) async => const LanAccess.deny(
        statusCode: LanSyncStatus.lanKeyMissing,
        message: LanSyncStatus.lanKeyMissingMessage,
      ),
      deviceId: () async => 'service-device',
    );
    await service.start();
    expect(service.isRunning, isFalse);
    expect(service.status, LanSyncStatus.lanKeyMissing);
    expect(service.statusMessage, LanSyncStatus.lanKeyMissingMessage);
  });
}
