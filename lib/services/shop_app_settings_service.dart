import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/shop_app_settings.dart';
import '../utils/money_format.dart';
import 'bonus_rule_service.dart';
import 'cloud/account_service.dart';
import 'data_slot.dart';

/// Loads/saves shop settings locally first. Cloud upload happens in
/// `CloudSyncService` (owner only, only when the stamped version changed);
/// LAN peers receive the stamped copy inside sync payloads.
class ShopAppSettingsService {
  ShopAppSettingsService._internal();
  static final ShopAppSettingsService _instance =
      ShopAppSettingsService._internal();
  factory ShopAppSettingsService() => _instance;

  static const String settingsDocId = 'app';
  static const String _updatedAtKey = 'shop_app_settings_updated_at';

  /// Only the shop owner may publish shop-wide settings. Staff inherit
  /// the owner's values from cloud/LAN sync.
  Future<bool> canEditShopSettings() async {
    final account = AccountService().current;
    if (account.firebaseUnavailable) {
      return true;
    }
    return account.isOwner;
  }

  Future<ShopAppSettings> loadLocal() async {
    final prefs = await SharedPreferences.getInstance();
    Map<String, dynamic>? receipt;
    Map<String, dynamic>? tax;
    Map<String, dynamic>? bonus;

    final receiptJson = prefs.getString(DataSlot.key('receipt_settings'));
    if (receiptJson != null) {
      receipt = Map<String, dynamic>.from(jsonDecode(receiptJson) as Map);
    }
    final taxJson = prefs.getString(DataSlot.key('tax_settings'));
    if (taxJson != null) {
      tax = Map<String, dynamic>.from(jsonDecode(taxJson) as Map);
    }
    bonus = {
      'enabled': prefs.getBool(DataSlot.key('bonus_rule_enabled')) ??
          BonusRule.defaults.enabled,
      'windowDays': prefs.getInt(DataSlot.key('bonus_rule_window_days')) ??
          BonusRule.defaults.windowDays,
      'thresholdAmount':
          prefs.getDouble(DataSlot.key('bonus_rule_threshold')) ??
              BonusRule.defaults.thresholdAmount,
      'bonusAmount': prefs.getDouble(DataSlot.key('bonus_rule_bonus')) ??
          BonusRule.defaults.bonusAmount,
    };

    final updatedAt = DateTime.tryParse(
          prefs.getString(DataSlot.key(_updatedAtKey)) ?? '',
        ) ??
        DateTime.fromMillisecondsSinceEpoch(0);

    return ShopAppSettings(
      receipt: receipt,
      tax: tax,
      bonus: bonus,
      updatedAt: updatedAt,
    );
  }

  /// Settings to ship to peers / the cloud, or null when this device never
  /// had a real (owner-stamped) version. Never invents a timestamp: an
  /// unstamped copy stamped "now" would overwrite the owner's real settings
  /// on every other device (new phones and staff devices did exactly that).
  Future<ShopAppSettings?> snapshotForSync() async {
    final local = await loadLocal();
    if (local.isEmpty || local.updatedAt.millisecondsSinceEpoch <= 0) {
      return null;
    }
    return local;
  }

  /// Forget the local settings version so the next incoming copy (from the
  /// shop's owner) wins. Used when this phone switches shops.
  Future<void> resetLocalVersion() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(DataSlot.key(_updatedAtKey));
  }

  Future<void> _writeLocal(ShopAppSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    if (settings.receipt != null) {
      await prefs.setString(
        DataSlot.key('receipt_settings'),
        jsonEncode(settings.receipt),
      );
      // Keep the provider-free formatter (printing, exports) in step even
      // when no widget has built the receipt settings notifier yet.
      MoneyFormat.current = MoneyFormat.fromMap(settings.receipt);
    }
    if (settings.tax != null) {
      await prefs.setString(
        DataSlot.key('tax_settings'),
        jsonEncode(settings.tax),
      );
    }
    if (settings.bonus != null) {
      final bonus = settings.bonus!;
      await prefs.setBool(
        DataSlot.key('bonus_rule_enabled'),
        bonus['enabled'] as bool? ?? BonusRule.defaults.enabled,
      );
      await prefs.setInt(
        DataSlot.key('bonus_rule_window_days'),
        (bonus['windowDays'] as num?)?.toInt() ?? BonusRule.defaults.windowDays,
      );
      await prefs.setDouble(
        DataSlot.key('bonus_rule_threshold'),
        (bonus['thresholdAmount'] as num?)?.toDouble() ??
            BonusRule.defaults.thresholdAmount,
      );
      await prefs.setDouble(
        DataSlot.key('bonus_rule_bonus'),
        (bonus['bonusAmount'] as num?)?.toDouble() ??
            BonusRule.defaults.bonusAmount,
      );
    }
    await prefs.setString(
      DataSlot.key(_updatedAtKey),
      settings.updatedAt.toIso8601String(),
    );
  }

  /// Applies incoming settings when they are newer than local (offline-first).
  Future<bool> mergeIncoming(ShopAppSettings incoming) async {
    if (incoming.isEmpty) {
      return false;
    }
    final local = await loadLocal();
    if (!incoming.updatedAt.isAfter(local.updatedAt)) {
      return false;
    }
    await _writeLocal(incoming);
    return true;
  }

  Future<void> touchLocal({DateTime? updatedAt}) async {
    if (!await canEditShopSettings()) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      DataSlot.key(_updatedAtKey),
      (updatedAt ?? DateTime.now()).toIso8601String(),
    );
  }
}
