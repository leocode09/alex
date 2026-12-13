import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_init.dart';

/// Local cache of the shop this device's signed-in user belongs to.
///
/// `AccountService` is the only writer: it persists the shop of every
/// resolved account state and clears it on logout / start over / removal,
/// and reads it back ([loadCache]) to restore the last known shop at boot.
/// The cache records the owning uid and is ignored when a different user is
/// signed in.
class ShopService {
  ShopService._internal();

  static final ShopService _instance = ShopService._internal();

  factory ShopService() => _instance;

  static const String shopIdPrefsKey = 'cloud_shop_id';
  static const String shopNamePrefsKey = 'cloud_shop_name';
  static const String shopCodePrefsKey = 'cloud_shop_code';
  static const String shopUidPrefsKey = 'cloud_shop_uid';

  String? _cachedShopId;
  String? _cachedShopName;
  String? _cachedShopCode;

  String? get cachedShopId => _cachedShopId;
  String? get cachedShopName => _cachedShopName;
  String? get cachedShopCode => _cachedShopCode;

  String? get _signedInUid =>
      FirebaseInit.available ? FirebaseAuth.instance.currentUser?.uid : null;

  Future<void> loadCache() async {
    final prefs = await SharedPreferences.getInstance();
    final owner = prefs.getString(shopUidPrefsKey);
    // Legacy caches (no uid) are trusted; a cache written for another
    // account is ignored.
    final foreign = FirebaseInit.available &&
        owner != null &&
        owner.isNotEmpty &&
        owner != _signedInUid;
    if (foreign) {
      _setMemory(null, null, null);
      return;
    }
    _setMemory(
      prefs.getString(shopIdPrefsKey),
      prefs.getString(shopNamePrefsKey),
      prefs.getString(shopCodePrefsKey),
    );
  }

  /// Persists the shop identity locally for [uid] (defaults to the
  /// signed-in user).
  Future<void> persistShopCache({
    required String id,
    required String code,
    required String name,
    String? uid,
  }) async {
    _setMemory(id, name, code);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(shopIdPrefsKey, id);
    await prefs.setString(shopNamePrefsKey, name);
    await prefs.setString(shopCodePrefsKey, code);
    final owner = uid ?? _signedInUid;
    if (owner != null && owner.isNotEmpty) {
      await prefs.setString(shopUidPrefsKey, owner);
    } else {
      await prefs.remove(shopUidPrefsKey);
    }
  }

  Future<void> clearCache() async {
    _setMemory(null, null, null);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(shopIdPrefsKey);
    await prefs.remove(shopNamePrefsKey);
    await prefs.remove(shopCodePrefsKey);
    await prefs.remove(shopUidPrefsKey);
  }

  void _setMemory(String? id, String? name, String? code) {
    _cachedShopId = id;
    _cachedShopName = name;
    _cachedShopCode = code;
  }
}
