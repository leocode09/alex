import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/services/sync_frame_codec.dart';
import 'package:alex/services/sync_message_utils.dart';

SyncData _catalog(int count, {List<String> deleted = const []}) => SyncData(
      products: List.generate(
        count,
        (i) => Product(
          id: 'p-$i',
          name: 'Product $i — ${'x' * 200}',
          price: i.toDouble(),
          stock: 1,
        ),
      ),
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deletedProductIds: deleted,
      deviceId: 'device-a',
    );

/// Reassembles every message in [frames] and parses it like a receiver.
List<SyncData> _receive(OutboundFrameResult result) {
  final messages = <SyncData>[];
  final assembler = SyncChunkAssembler();
  for (final frame in result.frames) {
    final line = utf8.decode(frame.sublist(0, frame.length - 1));
    var parsed = SyncFrameCodec.parseInbound(line);
    if (parsed.chunkEnvelope != null) {
      final assembly = assembler.addEnvelope(parsed.chunkEnvelope!);
      expect(assembly.hasError, isFalse, reason: assembly.error);
      if (!assembly.isComplete) continue;
      parsed = SyncFrameCodec.parseInbound(assembly.payload!);
    }
    expect(parsed.syncData, isNotNull);
    messages.add(parsed.syncData!);
  }
  return messages;
}

OutboundFrameRequest _request(SyncData data, {int maxPartBytes = 64 * 1024}) =>
    OutboundFrameRequest(
      data: data,
      messageId: 'msg-1',
      fromName: 'A',
      sentAtIso: DateTime(2026).toIso8601String(),
      maxFrameBytes: 16 * 1024,
      maxTotalBytes: SyncMessageUtils.maxAssembledPayloadBytes,
      chunkRawBytes: 8 * 1024,
      maxPartBytes: maxPartBytes,
    );

void main() {
  test('small payloads stay one message', () {
    final result = SyncFrameCodec.buildOutboundFrames(_request(_catalog(3)));
    expect(result.error, isNull);
    expect(result.partCount, 1);
    expect(result.messageIds, ['msg-1']);
    final received = _receive(result);
    expect(received.single.products.length, 3);
  });

  test('oversized snapshots split into self-contained parts', () {
    final data = _catalog(1500, deleted: ['gone-1', 'gone-2']);
    final result = SyncFrameCodec.buildOutboundFrames(_request(data));
    expect(result.error, isNull);
    expect(result.partCount, greaterThan(1));
    expect(result.messageIds.toSet().length, result.partCount);

    final received = _receive(result);
    expect(received.length, result.partCount);
    // Every record arrives exactly once, whole.
    final ids = received.expand((d) => d.products.map((p) => p.id)).toList();
    expect(ids.length, 1500);
    expect(ids.toSet().length, 1500);
    // Tombstones ride once; every part carries the origin device.
    expect(
      received.expand((d) => d.deletedProductIds).toList(),
      ['gone-1', 'gone-2'],
    );
    expect(received.every((d) => d.deviceId == 'device-a'), isTrue);
    // Each part fits the part budget.
    for (final d in received) {
      expect(utf8.encode(jsonEncode(d.toJson())).length,
          lessThanOrEqualTo(64 * 1024));
    }
  });

  test('a single record larger than a part is skipped, not fatal', () {
    final data = SyncData(
      products: [
        Product(id: 'huge', name: 'h' * 100000, price: 1, stock: 1),
        Product(id: 'small', name: 'small', price: 1, stock: 1),
      ],
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deviceId: 'device-a',
    );
    final result = SyncFrameCodec.buildOutboundFrames(_request(data));
    expect(result.error, isNull);
    expect(result.skippedItems, 1);
    final ids =
        _receive(result).expand((d) => d.products.map((p) => p.id)).toList();
    expect(ids, ['small']);
  });

  test('utf8Length matches the encoder', () {
    for (final s in ['abc', 'é', '€', '😀', 'mixé€😀z', '']) {
      expect(SyncFrameCodec.utf8Length(s), utf8.encode(s).length, reason: s);
    }
  });
}
