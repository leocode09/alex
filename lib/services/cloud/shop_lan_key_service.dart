import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Per-shop LAN pairing key.
///
/// Every phone of a shop derives the same key from the shop id
/// ([keyForShop]), so phones pair as soon as they belong to the shop —
/// offline, over quota, and without waiting for the owner's phone to create
/// a key in Firestore (the earlier design, which left staff phones stuck on
/// "Waiting for the shop's LAN key").
///
/// LAN peers never send the key or the shop id on the wire: announces carry
/// [tagFor] (a one-way tag so peers of the same shop find each other) and
/// the handshake carries [proofFor] (an HMAC over the peer's nonce), so a
/// phone of another shop on the same Wi-Fi cannot join or pull data. Anyone
/// who knows the shop id could; it is never shown in the app or sent on the
/// LAN.
class ShopLanKeyService {
  ShopLanKeyService._();

  static final ShopLanKeyService instance = ShopLanKeyService._();

  /// Prefs prefix of the Firestore-fetched keys older versions cached.
  static const String _legacyPrefsPrefix = 'shop_lan_key_';

  /// The LAN key for [shopId]. Pure and local: same shop → same key.
  static String keyForShop(String shopId) => base64Url.encode(sha256
      .convert(utf8.encode('alex-lan-shop-key:v1:$shopId'))
      .bytes);

  /// Forgets keys cached by older versions (logout / leaving a shop).
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    for (final k
        in prefs.getKeys().where((k) => k.startsWith(_legacyPrefsPrefix))) {
      await prefs.remove(k);
    }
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
