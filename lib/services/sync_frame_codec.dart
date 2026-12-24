import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart'
    show Mac, SecretBox, SecretKeyData;
import 'package:cryptography/dart.dart' show DartChacha20;

import '../models/sync_data.dart';
import 'sync_message_utils.dart';

/// Isolate-friendly sync frame building/parsing.
///
/// Sync payloads can be many megabytes; encoding or decoding them on the UI
/// isolate freezes the app whenever peers exchange data. Every entry point
/// here is a static single-argument function so callers can run it via
/// `compute(...)`, and all inputs/outputs are isolate-sendable.
class SyncFrameCodec {
  SyncFrameCodec._();

  static const int _newline = 10;

  /// Entity lists that may be split across several messages. Everything
  /// else in a [SyncData] JSON (tombstones, shop settings) rides in the
  /// first part only; `deviceId` / `syncTimestamp` / `syncVersion` ride in
  /// every part.
  static const List<String> _splittableKeys = <String>[
    'categories',
    'products',
    'customers',
    'employees',
    'stores',
    'expenses',
    'sales',
    'inventoryMovements',
    'customerCreditEntries',
    'customerPayments',
    'stockInvoices',
  ];
  static const Set<String> _perPartKeys = <String>{
    'deviceId',
    'syncTimestamp',
    'syncVersion',
  };

  // Room left in each part for the envelope (ids, names, timestamps).
  static const int _envelopeAllowance = 4 * 1024;

  /// Builds the wire frames for one outbound sync: one or more `sync_data`
  /// messages, each either a single line or a series of `sync_chunk` lines.
  ///
  /// A snapshot larger than [OutboundFrameRequest.maxPartBytes] is split
  /// into several self-contained `sync_data` messages (whole records, never
  /// a record cut in half). Receivers merge every message by id, so parts
  /// import independently and in any order — a big shop never hits the
  /// receiver's assembled-payload cap and is never stuck unsent. A single
  /// record too large for any part is skipped and counted in
  /// [OutboundFrameResult.skippedItems].
  ///
  /// Frames are returned as UTF-8 bytes with the trailing newline already
  /// appended so the socket write on the UI isolate is a plain buffer copy.
  static OutboundFrameResult buildOutboundFrames(OutboundFrameRequest req) {
    final partBudget = req.maxPartBytes < req.maxTotalBytes
        ? req.maxPartBytes
        : req.maxTotalBytes;
    final dataJson = req.data.toJson();
    final whole = _envelope(req, req.messageId, jsonEncode(dataJson));
    final wholeBytes = utf8.encode(whole);

    final payloads = <_Payload>[];
    var skipped = 0;
    if (wholeBytes.length <= partBudget) {
      payloads.add(_Payload(req.messageId, wholeBytes));
    } else {
      final split = _splitData(dataJson, partBudget - _envelopeAllowance);
      skipped = split.skipped;
      for (var i = 0; i < split.parts.length; i++) {
        final messageId = '${req.messageId}-p$i';
        final payload = _envelope(
          req,
          messageId,
          split.parts[i],
          part: i,
          partCount: split.parts.length,
        );
        payloads.add(_Payload(messageId, utf8.encode(payload)));
      }
    }

    final frames = <Uint8List>[];
    final messageIds = <String>[];
    var payloadBytes = 0;
    for (final payload in payloads) {
      if (payload.bytes.length > req.maxTotalBytes) {
        // Unreachable unless a caller passes inconsistent limits.
        return const OutboundFrameResult.error(
          'Sync payload exceeded transport size limits and was not sent.',
        );
      }
      final error = _appendFrames(req, payload, frames);
      if (error != null) {
        return OutboundFrameResult.error(error);
      }
      messageIds.add(payload.messageId);
      payloadBytes += payload.bytes.length;
    }

    return OutboundFrameResult(
      frames: frames,
      chunkCount: frames.length,
      partCount: payloads.length,
      payloadBytes: payloadBytes,
      messageIds: messageIds,
      skippedItems: skipped,
    );
  }

  static String? _appendFrames(
    OutboundFrameRequest req,
    _Payload payload,
    List<Uint8List> frames,
  ) {
    final bytes = payload.bytes;
    if (bytes.length <= req.maxFrameBytes) {
      frames.add(_frameLine(bytes));
      return null;
    }
    final chunkCount =
        (bytes.length + req.chunkRawBytes - 1) ~/ req.chunkRawBytes;
    for (var index = 0; index < chunkCount; index++) {
      final start = index * req.chunkRawBytes;
      final end = (start + req.chunkRawBytes < bytes.length)
          ? start + req.chunkRawBytes
          : bytes.length;
      // `type` must stay the first key: receivers detect chunk frames by
      // prefix to parse them inline without an isolate.
      final frame = utf8.encode(jsonEncode({
        'type': SyncMessageUtils.syncChunkType,
        'messageId': payload.messageId,
        'protocolVersion': 3,
        'fromId': req.data.deviceId,
        'fromName': req.fromName,
        'chunkIndex': index,
        'chunkCount': chunkCount,
        'encoding': SyncMessageUtils.syncChunkEncoding,
        'payload': base64Encode(bytes.sublist(start, end)),
        'sentAt': req.sentAtIso,
      }));
      if (frame.length > req.maxFrameBytes) {
        return 'Sync payload chunks exceeded transport size limits.';
      }
      frames.add(_frameLine(frame));
    }
    return null;
  }

  static String _envelope(
    OutboundFrameRequest req,
    String messageId,
    String dataJson, {
    int? part,
    int? partCount,
  }) {
    final head = jsonEncode({
      'type': 'sync_data',
      'messageId': messageId,
      'protocolVersion': 2,
      'fromId': req.data.deviceId,
      'fromName': req.fromName,
      'sentAt': req.sentAtIso,
      if (part != null) 'part': part,
      if (partCount != null) 'partCount': partCount,
    });
    // Splice the pre-encoded data in instead of re-encoding it.
    return '${head.substring(0, head.length - 1)},"data":$dataJson}';
  }

  /// Packs whole records into JSON objects of at most [budget] UTF-8 bytes.
  static _SplitResult _splitData(Map<String, dynamic> dataJson, int budget) {
    final perPart = <String>[];
    final firstOnly = <String>[];
    for (final entry in dataJson.entries) {
      if (_splittableKeys.contains(entry.key)) continue;
      final field = '${jsonEncode(entry.key)}:${jsonEncode(entry.value)}';
      (_perPartKeys.contains(entry.key) ? perPart : firstOnly).add(field);
    }
    final perPartSize = _fieldsSize(perPart);

    final parts = <String>[];
    var skipped = 0;
    var current = _PartBuilder(perPartSize + _fieldsSize(firstOnly) + 2);
    var currentHead = <String>[...perPart, ...firstOnly];

    void flush() {
      parts.add(current.build(currentHead));
      current = _PartBuilder(perPartSize + 2);
      currentHead = perPart;
    }

    for (final key in _splittableKeys) {
      final items = dataJson[key];
      if (items is! List) continue;
      // `"key":[` + `]` + separating comma.
      final keyOverhead = utf8Length(key) + 6;
      for (final item in items) {
        final encoded = jsonEncode(item);
        final size = utf8Length(encoded) + 1;
        if (perPartSize + keyOverhead + size + 2 > budget) {
          skipped++;
          continue;
        }
        final extra = size + (current.hasKey(key) ? 0 : keyOverhead);
        if (current.size + extra > budget && current.hasItems) {
          flush();
        }
        current.add(
            key, encoded, size + (current.hasKey(key) ? 0 : keyOverhead));
      }
    }
    if (current.hasItems || parts.isEmpty) {
      parts.add(current.build(currentHead));
    }
    return _SplitResult(parts, skipped);
  }

  static int _fieldsSize(List<String> fields) {
    var total = 0;
    for (final field in fields) {
      total += utf8Length(field) + 1;
    }
    return total;
  }

  /// UTF-8 byte length of [value] without allocating the encoded bytes.
  static int utf8Length(String value) {
    var length = 0;
    final units = value.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final unit = units[i];
      if (unit < 0x80) {
        length += 1;
      } else if (unit < 0x800) {
        length += 2;
      } else if (unit >= 0xD800 &&
          unit <= 0xDBFF &&
          i + 1 < units.length &&
          units[i + 1] >= 0xDC00 &&
          units[i + 1] <= 0xDFFF) {
        length += 4;
        i++;
      } else {
        length += 3;
      }
    }
    return length;
  }

  /// Parses one inbound line/payload into either a chunk envelope (still
  /// assembled on the caller's side) or a fully constructed [SyncData].
  /// Accepts a `sync_chunk` envelope, a `sync_data` envelope whose `data`
  /// is a map or a JSON string, and a bare legacy [SyncData] object.
  static InboundParseResult parseInbound(String payload) {
    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map<String, dynamic>) {
        json = decoded;
      } else if (decoded is Map) {
        json = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {
      json = null;
    }
    if (json == null) {
      return const InboundParseResult.unrecognized();
    }

    if (json['type'] == SyncMessageUtils.syncChunkType) {
      final messageId = json['messageId']?.toString().trim();
      return InboundParseResult(
        chunkEnvelope: json,
        messageId: messageId,
        fromId: json['fromId']?.toString(),
        fromName: json['fromName']?.toString(),
        messageKey: (messageId == null || messageId.isEmpty)
            ? null
            : SyncMessageUtils.buildMessageKey(
                messageId: messageId,
                payload: messageId,
              ),
      );
    }

    if (json['type'] == 'sync_data') {
      final data = json['data'];
      SyncData? syncData;
      try {
        if (data is Map) {
          syncData = SyncData.fromJson(Map<String, dynamic>.from(data));
        } else if (data is String) {
          final inner = jsonDecode(data);
          if (inner is Map) {
            syncData = SyncData.fromJson(Map<String, dynamic>.from(inner));
          }
        }
      } catch (_) {
        syncData = null;
      }
      if (syncData == null) {
        return const InboundParseResult.unrecognized();
      }
      return InboundParseResult(
        syncData: syncData,
        messageId: json['messageId']?.toString(),
        fromId: json['fromId']?.toString(),
        fromName: json['fromName']?.toString(),
        messageKey: SyncMessageUtils.buildMessageKey(
          messageId: json['messageId']?.toString(),
          payload: payload,
        ),
      );
    }

    // Legacy bare SyncData payload (no envelope).
    try {
      final syncData = SyncData.fromJson(json);
      return InboundParseResult(
        syncData: syncData,
        fromId: syncData.deviceId,
        messageKey: SyncMessageUtils.buildMessageKey(
          messageId: json['messageId']?.toString(),
          payload: payload,
        ),
      );
    } catch (_) {
      return const InboundParseResult.unrecognized();
    }
  }

  static Uint8List _frameLine(List<int> jsonBytes) {
    final line = Uint8List(jsonBytes.length + 1);
    line.setAll(0, jsonBytes);
    line[jsonBytes.length] = _newline;
    return line;
  }
}

class _Payload {
  _Payload(this.messageId, this.bytes);

  final String messageId;
  final List<int> bytes;
}

class _SplitResult {
  _SplitResult(this.parts, this.skipped);

  final List<String> parts;
  final int skipped;
}

class _PartBuilder {
  _PartBuilder(this.size);

  int size;
  final Map<String, List<String>> _items = <String, List<String>>{};

  bool get hasItems => _items.isNotEmpty;
  bool hasKey(String key) => _items.containsKey(key);

  void add(String key, String encoded, int bytes) {
    (_items[key] ??= <String>[]).add(encoded);
    size += bytes;
  }

  String build(List<String> headFields) {
    final fields = <String>[
      ...headFields,
      for (final entry in _items.entries)
        '${jsonEncode(entry.key)}:[${entry.value.join(',')}]',
    ];
    return '{${fields.join(',')}}';
  }
}

class OutboundFrameRequest {
  const OutboundFrameRequest({
    required this.data,
    required this.messageId,
    required this.fromName,
    required this.sentAtIso,
    required this.maxFrameBytes,
    required this.maxTotalBytes,
    required this.chunkRawBytes,
    this.maxPartBytes = defaultMaxPartBytes,
  });

  /// Snapshots above this size go out as several `sync_data` messages.
  static const int defaultMaxPartBytes = 8 * 1024 * 1024;

  final SyncData data;
  final String messageId;
  final String fromName;
  final String sentAtIso;
  final int maxFrameBytes;
  final int maxTotalBytes;
  final int chunkRawBytes;
  final int maxPartBytes;
}

class OutboundFrameResult {
  const OutboundFrameResult({
    required this.frames,
    required this.chunkCount,
    required this.payloadBytes,
    this.partCount = 1,
    this.messageIds = const <String>[],
    this.skippedItems = 0,
  }) : error = null;

  const OutboundFrameResult.error(this.error)
      : frames = const <Uint8List>[],
        chunkCount = 0,
        partCount = 0,
        payloadBytes = 0,
        messageIds = const <String>[],
        skippedItems = 0;

  final List<Uint8List> frames;

  /// Total number of wire frames across all parts.
  final int chunkCount;

  /// Number of independent `sync_data` messages the data was split into.
  final int partCount;
  final int payloadBytes;
  final List<String> messageIds;

  /// Records dropped because a single record exceeded the part budget.
  final int skippedItems;
  final String? error;
}

class InboundParseResult {
  const InboundParseResult({
    this.chunkEnvelope,
    this.syncData,
    this.messageId,
    this.fromId,
    this.fromName,
    this.messageKey,
  });

  const InboundParseResult.unrecognized()
      : chunkEnvelope = null,
        syncData = null,
        messageId = null,
        fromId = null,
        fromName = null,
        messageKey = null;

  final Map<String, dynamic>? chunkEnvelope;
  final SyncData? syncData;
  final String? messageId;
  final String? fromId;
  final String? fromName;
  final String? messageKey;

  bool get isRecognized => chunkEnvelope != null || syncData != null;
}

// =========================== LAN FRAME SECURITY ===========================

/// Per-direction keys of one verified LAN connection.
class LanSessionKeys {
  const LanSessionKeys({required this.send, required this.receive});

  /// Seals frames this device sends.
  final Uint8List send;

  /// Opens frames the peer sends.
  final Uint8List receive;
}

/// A frame that failed authentication, arrived out of sequence (replay) or
/// was malformed. The connection must be dropped.
class LanFrameException implements Exception {
  const LanFrameException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Authenticated encryption of every LAN frame after the handshake.
///
/// Both sides derive the same pair of directional keys from the shop key,
/// both handshake nonces and both device ids ([deriveKeys]). Each frame is
/// ChaCha20-Poly1305 sealed with its direction's key and a counter nonce
/// (0, 1, 2, … per direction) and sent as one line `<counter>:<base64>`.
/// A receiver accepts only the next counter, so a replayed, dropped,
/// reordered or modified frame fails and the connection is closed. A device
/// that relays the handshake between two real peers without holding the
/// key can only forward ciphertext it can neither read nor alter.
///
/// [sealBatch] / [openBatch] are single-argument statics for `compute`, so
/// multi-megabyte batches never run on the UI isolate.
class LanFrameCipher {
  LanFrameCipher._();

  static const DartChacha20 _aead = DartChacha20.poly1305Aead();
  static const int _macLength = 16;
  static const int _colon = 58;
  static const int _newline = 10;

  /// Directional session keys for one connection. Symmetric: the peer
  /// calling this with the roles swapped gets the same keys, swapped.
  static LanSessionKeys deriveKeys({
    required String shopKey,
    required String localId,
    required String localNonce,
    required String peerId,
    required String peerNonce,
  }) {
    final localFirst = localId.compareTo(peerId) < 0;
    final transcript = localFirst
        ? '$localId|$localNonce|$peerId|$peerNonce'
        : '$peerId|$peerNonce|$localId|$localNonce';
    final master = crypto.Hmac(crypto.sha256, utf8.encode(shopKey))
        .convert(utf8.encode('alex-lan-session-v5|$transcript'))
        .bytes;
    Uint8List direction(String from, String to) => Uint8List.fromList(
          crypto.Hmac(crypto.sha256, master)
              .convert(utf8.encode('alex-lan-direction|$from>$to'))
              .bytes,
        );
    return LanSessionKeys(
      send: direction(localId, peerId),
      receive: direction(peerId, localId),
    );
  }

  static Uint8List _nonce(int counter) {
    final nonce = Uint8List(12);
    var value = counter;
    for (var i = 11; i >= 4; i--) {
      nonce[i] = value & 0xff;
      value >>= 8;
    }
    return nonce;
  }

  /// Seals one plaintext frame (without its newline) as a wire line,
  /// newline included.
  static Uint8List sealFrame(Uint8List key, int counter, List<int> plaintext) {
    final box = _aead.encryptSync(
      plaintext,
      secretKey: SecretKeyData(key),
      nonce: _nonce(counter),
    );
    final sealed = Uint8List(box.cipherText.length + _macLength)
      ..setAll(0, box.cipherText)
      ..setAll(box.cipherText.length, box.mac.bytes);
    final head = ascii.encode('$counter:');
    final body = ascii.encode(base64.encode(sealed));
    return Uint8List(head.length + body.length + 1)
      ..setAll(0, head)
      ..setAll(head.length, body)
      ..[head.length + body.length] = _newline;
  }

  /// Opens one wire line (newline already stripped) that must carry
  /// [expectedCounter]. Throws [LanFrameException].
  static String open(Uint8List key, int expectedCounter, String line) {
    final colon = line.indexOf(String.fromCharCode(_colon));
    final counter = colon > 0 && colon <= 20
        ? int.tryParse(line.substring(0, colon))
        : null;
    if (counter == null) {
      throw const LanFrameException('Dropped a malformed encrypted frame.');
    }
    if (counter != expectedCounter) {
      throw LanFrameException(
        'Dropped a replayed or out-of-order frame '
        '(#$counter, expected #$expectedCounter).',
      );
    }
    final Uint8List sealed;
    try {
      sealed = base64.decode(line.substring(colon + 1));
    } on FormatException {
      throw const LanFrameException('Dropped a malformed encrypted frame.');
    }
    if (sealed.length < _macLength) {
      throw const LanFrameException('Dropped a malformed encrypted frame.');
    }
    final split = sealed.length - _macLength;
    final List<int> clear;
    try {
      clear = _aead.decryptSync(
        SecretBox(
          Uint8List.sublistView(sealed, 0, split),
          nonce: _nonce(counter),
          mac: Mac(Uint8List.sublistView(sealed, split)),
        ),
        secretKey: SecretKeyData(key),
      );
    } catch (_) {
      throw const LanFrameException(
        'Dropped a frame that failed authentication.',
      );
    }
    try {
      return utf8.decode(clear);
    } on FormatException {
      throw const LanFrameException('Dropped a malformed encrypted frame.');
    }
  }

  /// `compute` entry: seals [LanSealRequest.frames] (UTF-8 lines, each
  /// ending in a newline) with consecutive counters.
  static List<Uint8List> sealBatch(LanSealRequest req) {
    final out = <Uint8List>[];
    var counter = req.firstCounter;
    for (final frame in req.frames) {
      final end = frame.isNotEmpty && frame.last == _newline
          ? frame.length - 1
          : frame.length;
      out.add(
          sealFrame(req.key, counter++, Uint8List.sublistView(frame, 0, end)));
    }
    return out;
  }

  /// `compute` entry: opens [LanOpenRequest.lines] with consecutive
  /// counters. Stops at the first bad frame: the opened prefix is returned
  /// with the error.
  static LanOpenResult openBatch(LanOpenRequest req) {
    final out = <String>[];
    var counter = req.firstCounter;
    for (final line in req.lines) {
      try {
        out.add(open(req.key, counter++, line));
      } on LanFrameException catch (e) {
        return LanOpenResult(out, e.message);
      }
    }
    return LanOpenResult(out, null);
  }
}

class LanSealRequest {
  const LanSealRequest({
    required this.key,
    required this.firstCounter,
    required this.frames,
  });

  final Uint8List key;
  final int firstCounter;
  final List<Uint8List> frames;
}

class LanOpenRequest {
  const LanOpenRequest({
    required this.key,
    required this.firstCounter,
    required this.lines,
  });

  final Uint8List key;
  final int firstCounter;
  final List<String> lines;
}

class LanOpenResult {
  const LanOpenResult(this.lines, this.error);

  /// Plaintext of the frames that opened, in order.
  final List<String> lines;

  /// Why the next frame was rejected; null when every frame opened.
  final String? error;
}
