import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The shop an owner of several shops picked on this phone.
///
/// [homeShopId] is the shop whose data lives in the original locations
/// (the home slot); [activeShopId] is the shop this phone works in now;
/// [uid] is the account that picked it (another account signing in on the
/// phone follows its own `/users` pointer instead).
@immutable
class ShopSelection {
  const ShopSelection({
    required this.homeShopId,
    required this.activeShopId,
    required this.uid,
  });

  final String homeShopId;
  final String activeShopId;
  final String uid;

  Map<String, dynamic> toJson() =>
      {'home': homeShopId, 'active': activeShopId, 'uid': uid};

  static ShopSelection? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final home = raw['home'];
    final active = raw['active'];
    final uid = raw['uid'];
    if (home is! String || active is! String || uid is! String) return null;
    if (home.isEmpty || active.isEmpty || uid.isEmpty) return null;
    return ShopSelection(homeShopId: home, activeShopId: active, uid: uid);
  }

  @override
  bool operator ==(Object other) =>
      other is ShopSelection &&
      other.homeShopId == homeShopId &&
      other.activeShopId == activeShopId &&
      other.uid == uid;

  @override
  int get hashCode => Object.hash(homeShopId, activeShopId, uid);
}

/// Which copy of the shop data this phone uses.
///
/// A phone keeps one shop's business data: the blob store folder `store/`
/// (StorageHelper), the sales database `alex_pos.db` (AppDatabase) and a
/// few shop-scoped preferences (shop settings, local data marker, stock
/// baselines, the open cart). An owner of several shops switches between
/// them (ShopSwitchService); every shop but the home one keeps its data in
/// its own slot: `shops/<slot>/store/`, `alex_pos_<slot>.db` and
/// preferences named `slot.<slot>.<key>`. The home slot ('') is the
/// original location, so a phone that never switches is unchanged.
///
/// The slot is derived from one saved [ShopSelection], so the shop the
/// account opens and the data on screen can never disagree after a crash.
class DataSlot {
  DataSlot._();

  static const String selectionKey = 'shop_selection_v1';

  static ShopSelection? _selection;
  static String _current = '';

  /// The active slot ('' = home).
  static String get current => _current;

  static bool get isHome => _current.isEmpty;

  static ShopSelection? get selection => _selection;

  /// Bumped on every switch: holders of shop data (the cart, page state)
  /// listen and start over.
  static final ValueNotifier<int> changes = ValueNotifier<int>(0);

  /// Reads the saved selection. Called once in `main()` before anything
  /// reads shop data.
  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(selectionKey);
      final selection =
          raw == null ? null : ShopSelection.fromJson(jsonDecode(raw));
      _apply(selection);
    } catch (e) {
      if (kDebugMode) debugPrint('DataSlot: load failed: $e');
    }
  }

  /// The shop [uid] picked on this phone, or null (follow the account's
  /// own pointer).
  static String? selectedShopFor(String? uid) {
    final s = _selection;
    if (s == null || uid == null || s.uid != uid) return null;
    return s.activeShopId;
  }

  /// Makes [next] the selection at once (the slot changes synchronously)
  /// and saves it. Callers flush and drop every cache of the previous slot
  /// first (ShopDataSlots.switchTo).
  static Future<void> select(ShopSelection next) async {
    _apply(next);
    changes.value++;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(selectionKey, jsonEncode(next.toJson()));
  }

  static void _apply(ShopSelection? selection) {
    _selection = selection;
    _current = selection == null
        ? ''
        : slotFor(selection.activeShopId, homeShopId: selection.homeShopId);
  }

  /// The slot holding [shopId]'s data.
  static String slotFor(String shopId, {required String homeShopId}) =>
      shopId == homeShopId ? '' : sanitize(shopId);

  static String sanitize(String raw) =>
      raw.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');

  /// A shop-scoped preference key in the active slot.
  static String key(String base) =>
      _current.isEmpty ? base : 'slot.$_current.$base';

  /// The blob store folder, relative to the app support folder.
  static List<String> get storeFolder =>
      _current.isEmpty ? const ['store'] : ['shops', _current, 'store'];

  /// The sales database file name.
  static String databaseFileName(String home) {
    if (_current.isEmpty) return home;
    final dot = home.lastIndexOf('.');
    return dot < 0
        ? '${home}_$_current'
        : '${home.substring(0, dot)}_$_current${home.substring(dot)}';
  }

  @visibleForTesting
  static void debugReset() {
    _selection = null;
    _current = '';
  }
}
