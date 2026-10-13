import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/cloud/shop_lan_key_service.dart';
import 'package:alex/services/lan_sync_service.dart';
import 'package:alex/services/sync_frame_codec.dart';

import 'lan_fake_peer.dart';

const _shopKey = 'security-test-shop-key';

LanSyncService _device(String installId) => LanSyncService.forTesting(
      access: (_) async =>
          const LanAccess.allow(shopId: 'shop-sec', key: _shopKey),
      deviceId: () async => installId,
      listenPort: 0,
    );

Map<String, dynamic> _syncFrame(String fromId, String productId) => {
      'type': 'sync_data',
      'messageId': '$fromId-$productId',
      'protocolVersion': 2,
      'fromId': fromId,
      'sentAt': DateTime.now().toIso8601String(),
      'data': SyncData(
        products: [
          Product(id: productId, name: 'Product $productId', price: 1, stock: 1)
        ],
        categories: const [],
        customers: const [],
        employees: const [],
        expenses: const [],
        sales: const [],
        stores: const [],
        deviceId: fromId,
      ).toJson(),
    };

Future<bool> _hasProduct(String id) async =>
    (await ProductRepository().getAllProducts()).any((p) => p.id == id);

Future<(LanSyncService, LanFakePeer)> _connected(String peerId) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final service = _device('service-device');
  await service.initialize();
  await service.start();
  expect(service.isRunning, isTrue);
  final peer = await LanFakePeer.connect(
    id: peerId,
    key: _shopKey,
    port: service.listenPort,
  );
  await waitFor(
    () => service.connectedPeerIds.contains(peerId) && peer.session != null,
    timeout: const Duration(seconds: 10),
    label: 'session with $peerId',
  );
  return (service, peer);
}

/// Forwards complete lines between a dialing device and [targetPort],
/// recording them, and can inject lines — a device on the Wi-Fi without the
/// shop key sitting between two real peers.
class _Relay {
  _Relay._(this._server, this._targetPort);

  final ServerSocket _server;
  final int _targetPort;
  Socket? _toTarget;
  final List<String> towardTarget = <String>[];
  final List<String> towardDialer = <String>[];

  int get port => _server.port;

  static Future<_Relay> start(int targetPort) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final relay = _Relay._(server, targetPort);
    server.listen(relay._onDialer);
    return relay;
  }

  Future<void> _onDialer(Socket dialer) async {
    final target =
        await Socket.connect(InternetAddress.loopbackIPv4, _targetPort);
    _toTarget = target;
    unawaited(dialer.done.catchError((Object _) {}));
    unawaited(target.done.catchError((Object _) {}));
    void pipe(Socket from, Socket to, List<String> log) {
      from
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
        (line) {
          log.add(line);
          try {
            to.add(utf8.encode('$line\n'));
          } catch (_) {}
        },
        onDone: () => to.destroy(),
        onError: (Object _) => to.destroy(),
        cancelOnError: true,
      );
    }

    pipe(dialer, target, towardTarget);
    pipe(target, dialer, towardDialer);
  }

  void inject(String line) => _toTarget?.add(utf8.encode('$line\n'));

  Future<void> close() async {
    _toTarget?.destroy();
    await _server.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('session keys are symmetric and bound to both nonces', () {
    final a = LanFrameCipher.deriveKeys(
      shopKey: _shopKey,
      localId: 'a',
      localNonce: 'na',
      peerId: 'b',
      peerNonce: 'nb',
    );
    final b = LanFrameCipher.deriveKeys(
      shopKey: _shopKey,
      localId: 'b',
      localNonce: 'nb',
      peerId: 'a',
      peerNonce: 'na',
    );
    expect(a.send, b.receive);
    expect(a.receive, b.send);
    expect(a.send, isNot(a.receive));

    final otherNonce = LanFrameCipher.deriveKeys(
      shopKey: _shopKey,
      localId: 'a',
      localNonce: 'na',
      peerId: 'b',
      peerNonce: 'nX',
    );
    expect(otherNonce.send, isNot(a.send));

    final frame = LanFrameCipher.sealFrame(a.send, 0, utf8.encode('hello'));
    final line = utf8.decode(frame.sublist(0, frame.length - 1));
    expect(LanFrameCipher.open(b.receive, 0, line), 'hello');
    expect(
      () => LanFrameCipher.open(b.receive, 1, line),
      throwsA(isA<LanFrameException>()),
      reason: 'a frame is only valid at its own counter',
    );
    expect(
      () => LanFrameCipher.open(otherNonce.receive, 0, line),
      throwsA(isA<LanFrameException>()),
    );
  });

  test('the running key tag is exposed for key-change restarts', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final service = _device('tag-device');
    expect(service.activeKeyTag, isNull);
    await service.start();
    expect(service.activeKeyTag, ShopLanKeyService.tagFor(_shopKey));
    await service.stop();
    expect(service.activeKeyTag, isNull);
  });

  test('frames after the handshake are encrypted on the wire', () async {
    final (service, peer) = await _connected('wire_peer');
    try {
      await ProductRepository().insertProduct(
        Product(id: 'wire-secret-product', name: 'Secret', price: 1, stock: 1),
      );
      service.triggerSync(reason: 'test');
      await waitFor(
        () => peer.sawSyncContaining('wire-secret-product'),
        timeout: const Duration(seconds: 15),
        label: 'peer opens the sync frame',
      );
      expect(peer.frameError, isNull);
      expect(
        peer.wire.any((l) => l.contains('wire-secret-product')),
        isFalse,
        reason: 'plaintext must never reach the socket',
      );
    } finally {
      await peer.close();
      await service.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a tampered frame is rejected and drops the connection', () async {
    final (service, peer) = await _connected('tamper_peer');
    try {
      final sealed = peer.sealNext(
          utf8.encode(jsonEncode(_syncFrame('tamper_peer', 'tampered-1'))));
      // Flip one ciphertext byte (stays valid base64).
      final colon = sealed.indexOf(58);
      final i = colon + 10;
      sealed[i] = sealed[i] == 65 ? 66 : 65;
      peer.sendRaw(sealed);

      await waitFor(
        () => !service.connectedPeerIds.contains('tamper_peer'),
        timeout: const Duration(seconds: 5),
        label: 'tampered frame drops the peer',
      );
      expect(
          service.logs.any((l) => l.contains('failed authentication')), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await _hasProduct('tampered-1'), isFalse);
    } finally {
      await peer.close();
      await service.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a replayed frame is rejected and drops the connection', () async {
    final (service, peer) = await _connected('replay_peer');
    try {
      final frame = peer.sealNext(
          utf8.encode(jsonEncode(_syncFrame('replay_peer', 'replay-1'))));
      peer.sendRaw(frame);
      await waitFor(
        () => _hasProduct('replay-1'),
        timeout: const Duration(seconds: 5),
        label: 'genuine frame imported',
      );

      peer.sendRaw(frame); // Byte-for-byte replay.
      await waitFor(
        () => !service.connectedPeerIds.contains('replay_peer'),
        timeout: const Duration(seconds: 5),
        label: 'replay drops the peer',
      );
      expect(service.logs.any((l) => l.contains('replayed')), isTrue);
    } finally {
      await peer.close();
      await service.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a relay without the key can neither read nor inject', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await ProductRepository().insertProduct(
      Product(id: 'relay-secret-product', name: 'Secret', price: 1, stock: 1),
    );
    final a = _device('install-a');
    final b = _device('install-b');
    await a.start();
    await b.start();
    final relay = await _Relay.start(b.listenPort);
    try {
      // A dials the relay, which forwards the handshake to B unchanged.
      await a.connectToHost('127.0.0.1', port: relay.port);
      await waitFor(
        () =>
            a.connectedPeerIds.contains('install-b') &&
            b.connectedPeerIds.contains('install-a'),
        timeout: const Duration(seconds: 10),
        label: 'A and B connect through the relay',
      );
      await waitFor(
        () => b.actions.any((x) =>
            x.deviceId == 'install-a' &&
            x.message.startsWith('Received sync data')),
        timeout: const Duration(seconds: 15),
        label: 'B gets A snapshot through the relay',
      );

      // The relay only ever saw ciphertext.
      final seen = [...relay.towardTarget, ...relay.towardDialer];
      expect(seen.any((l) => l.contains('relay-secret-product')), isFalse);
      expect(seen.any((l) => l.contains('"sync_data"')), isFalse);
      expect(seen.any((l) => l.contains('"sync_chunk"')), isFalse);

      // Injecting a frame into the session drops it; nothing is imported.
      relay.inject(jsonEncode(_syncFrame('install-a', 'relay-injected-1')));
      await waitFor(
        () => !b.connectedPeerIds.contains('install-a'),
        timeout: const Duration(seconds: 5),
        label: 'B drops the tampered session',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await _hasProduct('relay-injected-1'), isFalse);
    } finally {
      await relay.close();
      await a.stop();
      await b.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));
}
