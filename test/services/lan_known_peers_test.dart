import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/services/lan_known_peers.dart';
import 'package:alex/services/lan_sync_service.dart';

import 'lan_fake_peer.dart';

const _shopKey = 'test-shop-lan-key';
const _shopId = 'test-shop';

LanKnownPeer _peer(String id, DateTime at, {String address = '10.0.0.2'}) =>
    LanKnownPeer(
      id: id,
      name: 'Phone $id',
      address: address,
      port: 42112,
      lastConnectedAt: at,
    );

LanSyncService _service(String id) => LanSyncService.forTesting(
      access: (_) async => const LanAccess.allow(shopId: _shopId, key: _shopKey),
      deviceId: () async => id,
      listenPort: 0,
      rememberPeers: true,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LanKnownPeersStore', () {
    final now = DateTime(2026, 12, 10, 12);

    test('upsert replaces by id, newest first, capped', () {
      var peers = <LanKnownPeer>[];
      for (var i = 0; i < LanKnownPeersStore.maxPeers + 3; i++) {
        peers = LanKnownPeersStore.upsert(
          peers,
          _peer('p$i', now.add(Duration(minutes: i))),
        );
      }
      expect(peers, hasLength(LanKnownPeersStore.maxPeers));
      expect(peers.first.id, 'p${LanKnownPeersStore.maxPeers + 2}');

      peers = LanKnownPeersStore.upsert(
        peers,
        _peer('p10', now.add(const Duration(hours: 1)), address: '10.0.0.9'),
      );
      expect(peers.first.id, 'p10');
      expect(peers.first.address, '10.0.0.9');
      expect(peers.where((p) => p.id == 'p10'), hasLength(1));
    });

    test('decode drops malformed, duplicate and stale rows', () {
      final raw = jsonEncode([
        _peer('a', now.subtract(const Duration(days: 1))).toJson(),
        _peer('a', now.subtract(const Duration(days: 2))).toJson(),
        _peer('old', now.subtract(const Duration(days: 30))).toJson(),
        {'id': 'bad', 'address': '10.0.0.3', 'port': 99999},
        'junk',
        _peer('b', now).toJson(),
      ]);
      final peers = LanKnownPeersStore.decode(raw, now);
      expect(peers.map((p) => p.id), ['b', 'a']);
      expect(LanKnownPeersStore.decode('not json', now), isEmpty);
      expect(LanKnownPeersStore.decode(null, now), isEmpty);
    });
  });

  test('a restarted device redials the peer it last connected to', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final host = _service('device-b');
    await host.initialize();
    await host.start();
    expect(host.isRunning, isTrue, reason: '${host.lastError}');

    final first = _service('device-a');
    await first.initialize();
    await first.start();
    await first.connectToHost('127.0.0.1', port: host.listenPort);
    await waitFor(
      () => first.connectedPeerIds.contains('device-b'),
      timeout: const Duration(seconds: 10),
      label: 'first connection',
    );
    await waitFor(
      () async {
        final known = await const LanKnownPeersStore().load(_shopId);
        return known.any((p) => p.id == 'device-b');
      },
      timeout: const Duration(seconds: 5),
      label: 'peer remembered',
    );
    final known = await const LanKnownPeersStore().load(_shopId);
    final remembered = known.firstWhere((p) => p.id == 'device-b');
    expect(remembered.port, host.listenPort);

    // "Restart" device A: no discovery and no manual connect, so the only
    // way back to B is the remembered address.
    await first.stop();
    await waitFor(
      () => !host.connectedPeerIds.contains('device-a'),
      timeout: const Duration(seconds: 10),
      label: 'host saw the disconnect',
    );
    final restarted = _service('device-a');
    await restarted.initialize();
    await restarted.start();
    await waitFor(
      () => restarted.connectedPeerIds.contains('device-b'),
      timeout: const Duration(seconds: 10),
      label: 'reconnect from remembered peer',
    );

    await restarted.stop();
    await host.stop();
  });
}
