import 'dart:convert';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_init.dart';
import 'firestore_paths.dart';

/// Per-shop LAN pairing key.
///
/// The key lives at `/shops/{shopId}/private/lan` (readable by approved and
/// pending members only) and is cached in SharedPreferences so LAN sharing
/// works offline / over quota once the device has fetched it once.
///
/// LAN peers never send the key or the shop id on the wire: announces carry
/// [tagFor] (a one-way tag so peers of the same shop find each other) and
/// the handshake carries [proofFor] (an HMAC over the peer's nonce), so a
/// device on the same Wi-Fi without the key cannot join or pull data.
class ShopLanKeyService {
  ShopLanKeyService._();

  static final ShopLanKeyService instance = ShopLanKeyService._();

  static const String _prefsPrefix = 'shop_lan_key_';
  static const String _keyField = 'key';

  final Map<String, String> _memory = {};

  /// The cached key for [shopId]. Never touches the network.
  Future<String?> cachedKey(String shopId) async {
    final mem = _memory[shopId];
    if (mem != null) return mem;
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('$_prefsPrefix$shopId');
    if (stored != null && stored.isNotEmpty) {
      _memory[shopId] = stored;
      return stored;
    }
    return null;
  }

  final Map<String, Future<String?>> _inFlight = {};

  /// Fetches the shop's key from Firestore and caches it. Owners create
  /// the key when it does not exist yet. Returns the cached key when the
  /// read fails (offline, over quota, permission), or null if none is known.
  /// Concurrent calls for the same shop share one request.
  Future<String?> refresh(String shopId, {required bool isOwner}) {
    final running = _inFlight[shopId];
    if (running != null) return running;
    final future = _refresh(shopId, isOwner: isOwner)
        .whenComplete(() => _inFlight.remove(shopId));
    _inFlight[shopId] = future;
    return future;
  }

  Future<String?> _refresh(String shopId, {required bool isOwner}) async {
    final cached = await cachedKey(shopId);
    if (!FirebaseInit.available) return cached;
    final ref = FirebaseFirestore.instance
        .collection(FirestorePaths.shopsCollection)
        .doc(shopId)
        .collection(FirestorePaths.privateSubcollection)
        .doc(FirestorePaths.lanKeyDoc);
    try {
      final snap = await ref
          .get(const GetOptions(source: Source.server))
          .timeout(_timeout);
      final remote = _keyOf(snap.data());
      if (remote != null) {
        await _store(shopId, remote);
        return remote;
      }
      if (!isOwner) return cached;
      // Create-if-absent in a transaction so two devices (or two callers)
      // can never end up with different keys; keep whatever the server has.
      final key =
          await FirebaseFirestore.instance.runTransaction<String>((tx) async {
        final current = _keyOf((await tx.get(ref)).data());
        if (current != null) return current;
        final created = _generateKey();
        tx.set(ref, {
          _keyField: created,
          'createdAt': FieldValue.serverTimestamp(),
        });
        return created;
      }).timeout(_timeout);
      await _store(shopId, key);
      return key;
    } catch (e) {
      if (kDebugMode) debugPrint('ShopLanKeyService.refresh($shopId): $e');
      return cached;
    }
  }

  static const Duration _timeout = Duration(seconds: 15);

  static String? _keyOf(Map<String, dynamic>? data) {
    final v = data?[_keyField];
    return v is String && v.isNotEmpty ? v : null;
  }

  /// Forgets cached keys (logout / leaving a shop).
  Future<void> clear() async {
    _memory.clear();
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().where((k) => k.startsWith(_prefsPrefix))) {
      await prefs.remove(k);
    }
  }

  Future<void> _store(String shopId, String key) async {
    _memory[shopId] = key;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_prefsPrefix$shopId', key);
  }

  static String _generateKey() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64Url.encode(bytes);
  }

  /// Public tag announced on the LAN so devices of the same shop find each
  /// other. One-way: it does not reveal the key or the shop id.
  static String tagFor(String key) => sha256
      .convert(utf8.encode('alex-lan-tag:$key'))
      .toString()
      .substring(0, 16);

  /// Handshake proof: HMAC-SHA256(key, nonce:deviceId). The verifier sends a
  /// fresh [nonce]; the prover answers with this value for its own device id.
  static String proofFor(String key, String nonce, String deviceId) =>
      Hmac(sha256, utf8.encode(key))
          .convert(utf8.encode('alex-lan-proof:$nonce:$deviceId'))
          .toString();

  /// Random nonce for a handshake challenge.
  static String newNonce() {
    final rng = Random.secure();
    return base64Url.encode(List<int>.generate(16, (_) => rng.nextInt(256)));
  }
}
