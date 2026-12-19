import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'cloud/firebase_init.dart';
import 'cloud/firestore_paths.dart';
import 'pin_layout.dart';

/// The owner-published shop PIN: the 4-digit PIN, the settings for staff
/// phones ([preferences]) and each phone's own settings ([devices]).
@immutable
class ShopPinConfig {
  const ShopPinConfig({
    required this.pin,
    this.preferences = const {},
    this.devices = const {},
  });

  final String pin;

  /// Staff phones without their own settings (every phone before 1.0.32).
  final Map<String, bool> preferences;

  /// Each phone's own settings, keyed by install id.
  final Map<String, DevicePinSettings> devices;

  PinLayout get layout =>
      PinLayout(staffDefault: preferences, devices: devices);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'pin': pin,
        'preferences': preferences,
        'devices': layout.devicesJson(),
      };

  @override
  bool operator ==(Object other) =>
      other is ShopPinConfig && other.pin == pin && other.layout == layout;

  @override
  int get hashCode => Object.hash(pin, layout);
}

/// Outcome of reading the shop PIN doc.
enum ShopPinLookup {
  /// The owner published a valid PIN.
  found,

  /// The server confirmed there is no (valid) PIN yet.
  missing,

  /// The answer is unknown (offline, quota, permission, timeout…).
  /// Callers keep their last-known state.
  error,
}

class ShopPinFetchResult {
  const ShopPinFetchResult._(
    this.status, {
    this.config,
    this.errorCode,
    this.fromCache = false,
  });

  const ShopPinFetchResult.found(ShopPinConfig config, {bool fromCache = false})
      : this._(ShopPinLookup.found, config: config, fromCache: fromCache);

  const ShopPinFetchResult.missing({bool fromCache = false})
      : this._(ShopPinLookup.missing, fromCache: fromCache);

  const ShopPinFetchResult.error(String code)
      : this._(ShopPinLookup.error, errorCode: code);

  final ShopPinLookup status;

  /// Set when [status] is [ShopPinLookup.found].
  final ShopPinConfig? config;

  /// `FirebaseException.code`, or `timeout` / `unavailable` /
  /// `firebase-unavailable` / `unknown`. Set when [status] is error.
  final String? errorCode;

  /// The answer came from the local Firestore cache, not the server.
  final bool fromCache;

  @override
  String toString() => 'ShopPinFetchResult(${status.name}'
      '${errorCode != null ? ', $errorCode' : ''}'
      '${fromCache ? ', cache' : ''})';
}

/// Firestore-backed shop PIN config shared from owner to staff devices.
///
/// Doc: `/shops/{shopId}/settings/pin` =
/// `{pin, preferences, devices: {installId: {name, preferences}}, updatedAt}`
/// (see [PinLayout]).
/// Reads are one-shot [fetch]es or a [watch] that only the shop-PIN
/// waiting page holds; the write ([publish]) is fire-and-forget.
class ShopPinService {
  ShopPinService._internal();
  static final ShopPinService _instance = ShopPinService._internal();
  factory ShopPinService() => _instance;

  static const String settingsDocId = 'pin';
  static const String _cachePrefsPrefix = 'shop_pin_config_';
  static const Duration _fetchTimeout = Duration(seconds: 12);

  /// Last known config per shop (memory, backed by SharedPreferences so
  /// it survives restarts). Lets the PIN gate work offline.
  final Map<String, Map<String, dynamic>> _memCache = {};

  DocumentReference<Map<String, dynamic>> _doc(String shopId) {
    return FirebaseFirestore.instance
        .collection(FirestorePaths.shopsCollection)
        .doc(shopId)
        .collection(FirestorePaths.settingsSubcollection)
        .doc(settingsDocId);
  }

  /// One-shot read of the shop PIN doc. Never throws; never hangs longer
  /// than the fetch timeout. A cache-only "doc missing" answer is reported
  /// as an error (unknown), not as [ShopPinLookup.missing].
  Future<ShopPinFetchResult> fetch(String shopId) async {
    if (!FirebaseInit.available) {
      return const ShopPinFetchResult.error('firebase-unavailable');
    }
    try {
      final snap = await _doc(shopId).get().timeout(_fetchTimeout);
      return _resultFor(shopId, snap);
    } on TimeoutException {
      return const ShopPinFetchResult.error('timeout');
    } on FirebaseException catch (e) {
      _log('fetch', e);
      return ShopPinFetchResult.error(e.code);
    } catch (e) {
      _log('fetch', e);
      return const ShopPinFetchResult.error('unknown');
    }
  }

  /// Live view of the shop PIN doc, for the staff waiting page only.
  ///
  /// Listener errors are delivered as [ShopPinLookup.error] events and the
  /// stream then ends (Firestore closes errored listeners) — re-listen with
  /// backoff. Cache-only "missing" events are emitted with `fromCache`
  /// set so callers can keep showing "checking".
  Stream<ShopPinFetchResult> watch(String shopId) {
    if (!FirebaseInit.available) {
      return Stream.value(
        const ShopPinFetchResult.error('firebase-unavailable'),
      );
    }
    return _doc(shopId).snapshots(includeMetadataChanges: true).transform(
          StreamTransformer<DocumentSnapshot<Map<String, dynamic>>,
              ShopPinFetchResult>.fromHandlers(
            handleData: (snap, sink) {
              final result = _resultFor(shopId, snap, cacheMissIsError: false);
              sink.add(result);
            },
            handleError: (Object e, StackTrace st, sink) {
              _log('watch', e);
              sink.add(ShopPinFetchResult.error(
                e is FirebaseException ? e.code : 'unknown',
              ));
              sink.close();
            },
          ),
        );
  }

  ShopPinFetchResult _resultFor(
    String shopId,
    DocumentSnapshot<Map<String, dynamic>> snap, {
    bool cacheMissIsError = true,
  }) {
    final fromCache = snap.metadata.isFromCache;
    final config = snap.exists ? parseConfig(snap.data()) : null;
    if (config != null) {
      unawaited(_storeCachedConfig(shopId, config));
      return ShopPinFetchResult.found(config, fromCache: fromCache);
    }
    if (fromCache && cacheMissIsError) {
      // The cache does not know: treat as "can't tell" (offline).
      return const ShopPinFetchResult.error('unavailable');
    }
    return ShopPinFetchResult.missing(fromCache: fromCache);
  }

  /// The last known config for [shopId] from the local cache only —
  /// never touches the network. Null when nothing was ever cached.
  Future<ShopPinConfig?> loadCachedForStaff(String shopId) async {
    return parseConfig(await _cachedConfig(shopId));
  }

  /// Publishes the owner's PIN. Updates the local cache immediately and
  /// starts the Firestore write; the returned future completes with the
  /// server ack (true) or failure (false). It may take arbitrarily long
  /// offline, so callers on user-facing paths must not await it.
  ///
  /// `devices` is written whole (a phone sent back to the default loses
  /// its entry); other fields of the doc are kept.
  Future<bool> publish({
    required String shopId,
    required String pin,
    required PinLayout layout,
  }) {
    if (!FirebaseInit.available || pin.length != 4) {
      return Future.value(false);
    }
    final config = ShopPinConfig(
      pin: pin,
      preferences: Map<String, bool>.from(layout.staffDefault),
      devices: Map<String, DevicePinSettings>.from(layout.devices),
    );
    unawaited(_storeCachedConfig(shopId, config));
    try {
      return _doc(shopId)
          .set(
              <String, dynamic>{
                ...config.toJson(),
                'updatedAt': FieldValue.serverTimestamp(),
              },
              SetOptions(mergeFields: const [
                'pin',
                'preferences',
                'devices',
                'updatedAt',
              ]))
          .then((_) => true)
          .catchError((Object e) {
            _log('publish', e);
            return false;
          });
    } catch (e) {
      _log('publish', e);
      return Future.value(false);
    }
  }

  /// Parses a raw PIN doc (or cached copy). Null when there is no valid
  /// 4-digit PIN.
  static ShopPinConfig? parseConfig(Map<String, dynamic>? config) {
    if (config == null) {
      return null;
    }
    final pin = config['pin'];
    if (pin is! String || pin.length != 4) {
      return null;
    }
    return ShopPinConfig(
      pin: pin,
      preferences: _decodePreferences(config['preferences']),
      devices: PinLayout.parseDevices(config['devices']),
    );
  }

  Future<Map<String, dynamic>?> _cachedConfig(String shopId) async {
    final mem = _memCache[shopId];
    if (mem != null) {
      return mem;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_cachePrefsPrefix$shopId');
      if (raw == null) {
        return null;
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        _memCache[shopId] = decoded;
        return decoded;
      }
    } catch (e) {
      _log('cache read', e);
    }
    return null;
  }

  Future<void> _storeCachedConfig(String shopId, ShopPinConfig config) async {
    final encoded = config.toJson();
    final previous = _memCache[shopId];
    if (previous != null && parseConfig(previous) == config) {
      return;
    }
    _memCache[shopId] = encoded;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_cachePrefsPrefix$shopId', jsonEncode(encoded));
    } catch (e) {
      // Best-effort: only costs restart-survival of the cache.
      _log('cache persist', e);
    }
  }

  static Map<String, bool> _decodePreferences(Object? raw) {
    if (raw is Map) {
      final out = <String, bool>{};
      for (final entry in raw.entries) {
        if (entry.value is bool) {
          out['${entry.key}'] = entry.value as bool;
        }
      }
      return out;
    }
    if (raw is String) {
      try {
        return _decodePreferences(jsonDecode(raw));
      } catch (_) {
        return const {};
      }
    }
    return const {};
  }

  /// Test hook: drop the in-memory cache.
  @visibleForTesting
  void resetForTest() => _memCache.clear();

  static void _log(String op, Object e) {
    if (kDebugMode) {
      debugPrint('ShopPinService.$op error: $e');
    }
  }
}
