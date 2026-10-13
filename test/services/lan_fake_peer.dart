import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:alex/services/cloud/shop_lan_key_service.dart';
import 'package:alex/services/lan_sync_service.dart';
import 'package:alex/services/sync_frame_codec.dart';

/// A raw-socket LAN peer speaking the real wire protocol (plain handshake,
/// then sealed frames), for driving [LanSyncService] in tests.
class LanFakePeer {
  LanFakePeer._(
    this.socket,
    this.id,
    this.name,
    this.key,
    this.proofKey,
    this.answerChallenges,
  );

  final Socket socket;
  final String id;
  final String name;

  /// Key used for the announced tag.
  final String key;

  /// Key used to answer the service's challenge (differs from [key] to
  /// simulate a device that copied the public tag but lacks the key).
  final String proofKey;

  /// Whether to answer the service's `lan_hello` with a proof.
  final bool answerChallenges;

  /// Plaintext lines: handshake lines, then every frame that opened.
  final List<String> received = <String>[];

  /// Raw wire lines as received (ciphertext after the handshake).
  final List<String> wire = <String>[];
  final String nonce = ShopLanKeyService.newNonce();
  late final StreamSubscription<String> _subscription;
  String? serviceId;
  String? _serviceNonce;

  /// True once the service answered our challenge with a valid proof.
  bool serviceProved = false;
  bool closed = false;

  /// Session keys once the service proved itself; [send] seals from then on.
  LanSessionKeys? session;
  int sendCounter = 0;
  int _receiveCounter = 0;

  /// Why a frame from the service failed to open, if one did.
  String? frameError;

  static Future<LanFakePeer> connect({
    required String id,
    required String key,
    String? proofKey,
    String name = 'FakePeer',
    int port = LanSyncService.tcpPort,
    bool sendHello = true,
    bool answerChallenges = true,
  }) async {
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    socket.setOption(SocketOption.tcpNoDelay, true);
    // Writes after the service hung up must not surface as test failures.
    unawaited(socket.done.catchError((Object _) {}));
    final peer = LanFakePeer._(
      socket,
      id,
      name,
      key,
      proofKey ?? key,
      answerChallenges,
    );
    peer._subscription = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          peer._onLine,
          onDone: () => peer.closed = true,
          onError: (_) => peer.closed = true,
        );
    if (sendHello) peer.sendHello();
    return peer;
  }

  void sendHello() {
    send({
      'type': 'lan_hello',
      'id': id,
      'protocolVersion': LanSyncService.protocolVersion,
      'tag': ShopLanKeyService.tagFor(key),
      'nonce': nonce,
    });
  }

  void _onLine(String line) {
    wire.add(line);
    final keys = session;
    if (keys != null) {
      try {
        received.add(LanFrameCipher.open(keys.receive, _receiveCounter, line));
        _receiveCounter++;
      } on LanFrameException catch (e) {
        frameError = e.message;
      }
      return;
    }
    received.add(line);
    if (line.length > 4096) return;
    Object? message;
    try {
      message = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (message is! Map) return;
    if (message['type'] == 'lan_hello') {
      serviceId = message['id'] as String?;
      _serviceNonce = message['nonce'] as String?;
      if (!answerChallenges) return;
      send({
        'type': 'lan_proof',
        'id': id,
        'name': name,
        'proof': ShopLanKeyService.proofFor(
          proofKey,
          message['nonce'] as String,
          id,
        ),
      });
    } else if (message['type'] == 'lan_proof') {
      final from = serviceId ?? message['id'] as String;
      serviceProved =
          message['proof'] == ShopLanKeyService.proofFor(key, nonce, from);
      if (serviceProved && answerChallenges && _serviceNonce != null) {
        session = LanFrameCipher.deriveKeys(
          shopKey: proofKey,
          localId: id,
          localNonce: nonce,
          peerId: from,
          peerNonce: _serviceNonce!,
        );
      }
    }
  }

  /// Sends [message]: plain before the session exists, sealed after.
  void send(Map<String, dynamic> message) {
    final line = utf8.encode(jsonEncode(message));
    final keys = session;
    if (keys == null) {
      sendRaw([...line, 10]);
      return;
    }
    sendRaw(sealNext(line));
  }

  /// The next sealed wire frame for [plaintext] (consumes a counter).
  Uint8List sealNext(List<int> plaintext) {
    final keys = session;
    if (keys == null) throw StateError('No session yet.');
    return LanFrameCipher.sealFrame(keys.send, sendCounter++, plaintext);
  }

  /// Writes bytes exactly as given (tampering / replay tests).
  void sendRaw(List<int> bytes) {
    if (closed) return;
    socket.add(bytes);
  }

  /// True when any received `sync_data` message (single frame or
  /// reassembled from `sync_chunk` frames) contains [needle].
  bool sawSyncContaining(String needle, {int skip = 0}) =>
      syncMessagesContaining(needle, skip: skip) > 0;

  int syncMessagesContaining(String needle, {int skip = 0}) {
    var count = 0;
    final chunks = <String, Map<int, String>>{};
    final counts = <String, int>{};
    for (final line in received.skip(skip)) {
      Map<String, dynamic>? frame;
      try {
        frame = jsonDecode(line) as Map<String, dynamic>?;
      } catch (_) {
        continue;
      }
      if (frame == null) continue;
      if (frame['type'] == 'sync_data') {
        if (jsonEncode(frame['data']).contains(needle)) count++;
      } else if (frame['type'] == 'sync_chunk') {
        final id = frame['messageId']?.toString() ?? '';
        chunks.putIfAbsent(id, () => <int, String>{})[
            (frame['chunkIndex'] as num).toInt()] = frame['payload'] as String;
        counts[id] = (frame['chunkCount'] as num).toInt();
      }
    }
    for (final entry in chunks.entries) {
      final expected = counts[entry.key] ?? -1;
      if (entry.value.length != expected) continue;
      final bytes = <int>[];
      for (var i = 0; i < expected; i++) {
        bytes.addAll(base64Decode(entry.value[i]!));
      }
      if (utf8.decode(bytes).contains(needle)) count++;
    }
    return count;
  }

  Future<void> close() async {
    await _subscription.cancel();
    socket.destroy();
  }
}

Future<void> waitFor(
  FutureOr<bool> Function() predicate, {
  required Duration timeout,
  required String label,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (await predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  fail('Timed out after ${timeout.inSeconds}s waiting for: $label');
}
