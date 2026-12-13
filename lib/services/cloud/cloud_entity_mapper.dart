import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/sale.dart';
import '../../models/sync_data.dart';
import '../database_helper.dart';

/// Extra keys stamped on Firestore entity docs (in addition to the model's
/// normal toMap payload).
class CloudFieldKeys {
  const CloudFieldKeys._();

  /// Soft-delete flag. Only ever written as `true` (tombstone). Live pushes
  /// never write it, so a stale live copy can't resurrect a deleted doc.
  static const String deleted = 'deleted';

  /// Server timestamp set on every write; used as the listener cursor.
  static const String cloudUpdatedAt = 'cloudUpdatedAt';

  /// The install that last pushed this doc (informational, for debugging).
  static const String lastWriterDeviceId = 'lastWriterDeviceId';

  /// Sales only: outstanding balance, so a first sync can query unpaid
  /// sales older than the local retention window (`amountDue > 0`).
  static const String amountDue = 'amountDue';

  static const Set<String> all = {
    deleted,
    cloudUpdatedAt,
    lastWriterDeviceId,
    amountDue,
  };
}

/// Two-way mapping between [SyncRecord]s and Firestore document payloads.
///
/// Every entity round-trips through its existing `toMap` / `fromMap`; cloud
/// bookkeeping fields are stamped on push and stripped on pull.
class CloudEntityMapper {
  const CloudEntityMapper._();

  /// Payload for a live record (written with `SetOptions(merge: true)`).
  static Map<String, dynamic> toDoc(
    SyncRecord record, {
    required String deviceId,
  }) {
    final value = record.value;
    return {
      ...record.toMap(),
      if (value is Sale) CloudFieldKeys.amountDue: value.amountDue,
      CloudFieldKeys.lastWriterDeviceId: deviceId,
      CloudFieldKeys.cloudUpdatedAt: FieldValue.serverTimestamp(),
    };
  }

  /// Payload for a soft delete (merged into the existing doc).
  static Map<String, dynamic> tombstoneDoc(
    String id, {
    required String deviceId,
  }) {
    return {
      'id': id,
      CloudFieldKeys.deleted: true,
      CloudFieldKeys.lastWriterDeviceId: deviceId,
      CloudFieldKeys.cloudUpdatedAt: FieldValue.serverTimestamp(),
    };
  }

  /// Decodes a live doc of [collection]; null for malformed docs.
  static SyncRecord? recordFromDoc(
    String collection,
    Map<String, dynamic> doc,
  ) =>
      SyncRecord.fromMap(collection, _normalizeFromFirestore(doc));

  static Sale? saleFromDoc(Map<String, dynamic> doc) {
    final record = recordFromDoc(SyncCollections.sales, doc);
    final value = record?.value;
    return value is Sale ? value : null;
  }

  static bool isDeleted(Map<String, dynamic> doc) =>
      doc[CloudFieldKeys.deleted] == true;

  /// Server write time of [doc] in ms since epoch, or null when missing /
  /// still pending.
  static int? cloudUpdatedAtMs(Map<String, dynamic> doc) {
    final ts = doc[CloudFieldKeys.cloudUpdatedAt];
    return ts is Timestamp ? ts.millisecondsSinceEpoch : null;
  }

  /// Strip cloud bookkeeping fields and convert Firestore-typed values
  /// (Timestamps) back into the JSON-friendly forms `fromMap` expects.
  static Map<String, dynamic> _normalizeFromFirestore(
    Map<String, dynamic> doc,
  ) {
    final out = <String, dynamic>{};
    doc.forEach((key, value) {
      if (CloudFieldKeys.all.contains(key)) return;
      out[key] = _unwrapValue(value);
    });
    return out;
  }

  static dynamic _unwrapValue(dynamic value) {
    if (value is Timestamp) {
      return value.toDate().toIso8601String();
    }
    if (value is List) {
      return value.map(_unwrapValue).toList();
    }
    if (value is Map) {
      final out = <String, dynamic>{};
      value.forEach((k, v) {
        out[k.toString()] = _unwrapValue(v);
      });
      return out;
    }
    return value;
  }
}

// =========================== PUSH PLANNING ===========================
// Pure logic (no Firestore calls) so it can be unit tested.

/// One planned Firestore write: a live record (with [record]) or a
/// tombstone (record == null).
class CloudPushWrite {
  const CloudPushWrite.record(SyncRecord this.record)
      : collection = '',
        tombstoneId = null;

  const CloudPushWrite.tombstone(this.collection, String this.tombstoneId)
      : record = null;

  final SyncRecord? record;
  final String collection;
  final String? tombstoneId;

  bool get isTombstone => record == null;
  String get targetCollection => record?.collection ?? collection;
  String get docId => record?.id ?? tombstoneId!;
  String get key => SyncCollections.key(targetCollection, docId);
}

class CloudPushPlan {
  const CloudPushPlan({
    required this.writes,
    required this.deferredCount,
    this.earliestDeferredVersion,
  });

  final List<CloudPushWrite> writes;

  /// Records / tombstones held back because they just arrived from a LAN
  /// peer (the peer uploads them itself).
  final int deferredCount;

  /// Oldest version among deferred non-sale records. The push watermark
  /// must not move past it, or the record would drop out of later deltas.
  final DateTime? earliestDeferredVersion;

  bool get isEmpty => writes.isEmpty;
}

class CloudPushPlanner {
  const CloudPushPlanner._();

  /// Decides what to upload from a local delta.
  ///
  ///  - A record is skipped when the cloud already holds that version or a
  ///    newer one ([knownRemoteVersions], filled by the listeners and by our
  ///    own acknowledged pushes), so imports are never echoed back.
  ///  - A record whose id is tombstoned locally is not uploaded live.
  ///  - A tombstone is uploaded once ([pushedTombstones]).
  ///  - [isDeferred] holds back records that just arrived from a LAN peer.
  static CloudPushPlan plan({
    required Iterable<SyncRecord> records,
    required Map<String, List<String>> tombstones,
    required Map<String, int> knownRemoteVersions,
    required Set<String> pushedTombstones,
    bool Function(String key)? isDeferred,
  }) {
    final writes = <CloudPushWrite>[];
    final tombstoneKeys = <String>{
      for (final e in tombstones.entries)
        for (final id in e.value) SyncCollections.key(e.key, id),
    };
    var deferred = 0;
    DateTime? earliestDeferred;
    final seen = <String>{};
    final seenTombstones = <String>{};

    for (final record in records) {
      // Legacy collections stay on the phone and travel over LAN only.
      if (SyncCollections.lanOnly.contains(record.collection)) continue;
      final key = record.key;
      if (tombstoneKeys.contains(key) || !seen.add(key)) continue;
      final known = knownRemoteVersions[key];
      if (known != null && known >= record.version.millisecondsSinceEpoch) {
        continue;
      }
      if (isDeferred != null && isDeferred(key)) {
        deferred++;
        if (record.collection != SyncCollections.sales &&
            (earliestDeferred == null ||
                record.version.isBefore(earliestDeferred))) {
          earliestDeferred = record.version;
        }
        continue;
      }
      writes.add(CloudPushWrite.record(record));
    }

    for (final entry in tombstones.entries) {
      if (SyncCollections.lanOnly.contains(entry.key)) continue;
      for (final id in entry.value) {
        final key = SyncCollections.key(entry.key, id);
        if (pushedTombstones.contains(key) || !seenTombstones.add(key)) {
          continue;
        }
        if (isDeferred != null && isDeferred(key)) {
          deferred++;
          continue;
        }
        writes.add(CloudPushWrite.tombstone(entry.key, id));
      }
    }

    return CloudPushPlan(
      writes: writes,
      deferredCount: deferred,
      earliestDeferredVersion: earliestDeferred,
    );
  }

  /// Next push watermark: the export capture time, held back to the oldest
  /// deferred record, and never moved backwards.
  static DateTime nextWatermark({
    DateTime? previous,
    required DateTime capturedAt,
    DateTime? earliestDeferred,
  }) {
    var next = capturedAt;
    if (earliestDeferred != null && earliestDeferred.isBefore(next)) {
      next = earliestDeferred;
    }
    if (previous != null && previous.isAfter(next)) {
      next = previous;
    }
    return next;
  }

  /// Splits [items] into chunks of at most [size] (Firestore batches are
  /// capped at 500 writes; we use 450).
  static List<List<T>> chunk<T>(List<T> items, int size) {
    return [
      for (var i = 0; i < items.length; i += size)
        items.sublist(i, i + size > items.length ? items.length : i + size),
    ];
  }
}

// =========================== PER-SHOP STATE ===========================

/// Persisted cloud sync bookkeeping for one shop (SharedPreferences):
/// push watermark, per-collection pull cursors, the "known remote version"
/// map that suppresses echoes, the set of tombstones already uploaded, and
/// the settings versions. One instance per shop is cached for the session.
class CloudSyncState {
  CloudSyncState._(this.shopId);

  final String shopId;

  /// Local time the last fully acknowledged push exported from.
  int? pushWatermarkMs;

  /// Collection -> highest `cloudUpdatedAt` (server ms) imported.
  final Map<String, int> cursors = {};

  /// `collection/id` -> newest version (ms) known to exist in the cloud.
  final Map<String, int> knownRemote = {};

  /// `collection/id` tombstones already present in the cloud.
  final Set<String> pushedTombstones = {};

  int? settingsPushedMs;
  int? settingsRemoteMs;
  int? lastSyncAtMs;

  /// This phone upgraded from the old full-snapshot sync, whose uploads
  /// already hold its history: the first push skips inventory movements
  /// older than the first-sync window. Phones whose data never reached the
  /// cloud (fresh, pending staff) upload everything.
  bool legacyUpgrade = false;

  static final Map<String, CloudSyncState> _cache = {};

  static String _prefix(String shopId) => 'cloud_sync_v2.$shopId';

  /// Empty state (tests and first use).
  factory CloudSyncState.empty(String shopId) => CloudSyncState._(shopId);

  void rememberRemote(String key, int versionMs) {
    final current = knownRemote[key];
    if (current == null || versionMs > current) {
      knownRemote[key] = versionMs;
    }
  }

  /// Forget everything pulled / pushed (fresh first sync for this shop).
  void reset() {
    pushWatermarkMs = null;
    cursors.clear();
    knownRemote.clear();
    pushedTombstones.clear();
    settingsPushedMs = null;
    settingsRemoteMs = null;
    legacyUpgrade = false;
  }

  /// Drops known-remote entries older than the delta window: a record that
  /// old is never exported again, so the entry can't suppress anything.
  void prune(Duration deltaGrace) {
    final watermark = pushWatermarkMs;
    if (watermark == null) return;
    final floor = watermark -
        deltaGrace.inMilliseconds -
        const Duration(hours: 1).inMilliseconds;
    knownRemote.removeWhere((_, v) => v < floor);
  }

  Map<String, dynamic> metaToJson() => {
        if (pushWatermarkMs != null) 'pushWatermarkMs': pushWatermarkMs,
        'cursors': cursors,
        if (settingsPushedMs != null) 'settingsPushedMs': settingsPushedMs,
        if (settingsRemoteMs != null) 'settingsRemoteMs': settingsRemoteMs,
        if (lastSyncAtMs != null) 'lastSyncAtMs': lastSyncAtMs,
        if (legacyUpgrade) 'legacyUpgrade': true,
      };

  /// Flat `[key, ms, key, ms, ...]` list (a List so large maps are encoded
  /// off the UI isolate by [encodeJson]).
  List<Object> knownToJson() => [
        for (final e in knownRemote.entries) ...[e.key, e.value],
      ];

  void applyJson({
    Map<String, dynamic>? meta,
    List<dynamic>? known,
    List<dynamic>? tombstones,
  }) {
    if (meta != null) {
      pushWatermarkMs = (meta['pushWatermarkMs'] as num?)?.toInt();
      settingsPushedMs = (meta['settingsPushedMs'] as num?)?.toInt();
      settingsRemoteMs = (meta['settingsRemoteMs'] as num?)?.toInt();
      lastSyncAtMs = (meta['lastSyncAtMs'] as num?)?.toInt();
      legacyUpgrade = meta['legacyUpgrade'] == true;
      final rawCursors = meta['cursors'];
      if (rawCursors is Map) {
        rawCursors.forEach((k, v) {
          if (v is num) cursors[k.toString()] = v.toInt();
        });
      }
    }
    if (known != null) {
      for (var i = 0; i + 1 < known.length; i += 2) {
        final v = known[i + 1];
        if (v is num) knownRemote[known[i].toString()] = v.toInt();
      }
    }
    if (tombstones != null) {
      pushedTombstones.addAll(tombstones.map((e) => e.toString()));
    }
  }

  /// Loads (once per session) the persisted state for [shopId].
  static Future<CloudSyncState> load(String shopId) async {
    final cached = _cache[shopId];
    if (cached != null) return cached;
    final state = CloudSyncState._(shopId);
    try {
      final storage = StorageHelper();
      final prefix = _prefix(shopId);
      final meta = await storage.getData('$prefix.meta');
      final known = await storage.getData('$prefix.known');
      final tombstones = await storage.getData('$prefix.tombstones');
      state.applyJson(
        meta: meta == null
            ? null
            : Map<String, dynamic>.from(await decodeJson(meta) as Map),
        known: known == null ? null : await decodeJson(known) as List,
        tombstones:
            tombstones == null ? null : await decodeJson(tombstones) as List,
      );
    } catch (_) {
      // Corrupt state only costs a re-sync; start clean.
      state.reset();
    }
    return _cache[shopId] ??= state;
  }

  Future<void> save() async {
    final storage = StorageHelper();
    final prefix = _prefix(shopId);
    await storage.saveData('$prefix.meta', await encodeJson(metaToJson()));
    await storage.saveData('$prefix.known', await encodeJson(knownToJson()));
    await storage.saveData(
      '$prefix.tombstones',
      await encodeJson(pushedTombstones.toList()),
    );
  }
}
