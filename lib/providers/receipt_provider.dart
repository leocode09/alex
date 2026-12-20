import 'dart:convert';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/cloud/account_service.dart';
import '../services/cloud/shop_service.dart';
import '../services/data_sync_triggers.dart';
import '../services/shop_app_settings_service.dart';
import '../services/sync_event_bus.dart';
import '../utils/money_format.dart';
import 'sync_events_provider.dart';
import '../services/data_slot.dart';

class ReceiptSettings {
  /// Receipt header name. Blank (the default) prints the business name
  /// from the account instead: see [headerName].
  final String shopName;
  final String addressLine1;
  final String addressLine2;
  final String phone;
  final String footerMessage;

  /// Shop currency (symbol + decimals), stored in this map so it syncs
  /// with the rest of the shop settings. See [MoneyFormat].
  final MoneyFormat money;

  ReceiptSettings({
    this.shopName = '',
    this.addressLine1 = '',
    this.addressLine2 = '',
    this.phone = '',
    this.footerMessage = 'Thank You',
    this.money = MoneyFormat.defaults,
  });

  ReceiptSettings copyWith({
    String? shopName,
    String? addressLine1,
    String? addressLine2,
    String? phone,
    String? footerMessage,
    MoneyFormat? money,
  }) {
    return ReceiptSettings(
      shopName: shopName ?? this.shopName,
      addressLine1: addressLine1 ?? this.addressLine1,
      addressLine2: addressLine2 ?? this.addressLine2,
      phone: phone ?? this.phone,
      footerMessage: footerMessage ?? this.footerMessage,
      money: money ?? this.money,
    );
  }

  /// The name printed at the top of the receipt: the saved header, or
  /// [fallback] (the business name on the account) when it was left blank.
  String headerName([String? fallback]) {
    final own = shopName.trim();
    if (own.isNotEmpty) return own;
    return (fallback ?? '').trim();
  }

  Map<String, dynamic> toMap() {
    return {
      'shopName': shopName,
      'addressLine1': addressLine1,
      'addressLine2': addressLine2,
      'phone': phone,
      'footerMessage': footerMessage,
      ...money.toMap(),
    };
  }

  factory ReceiptSettings.fromMap(Map<String, dynamic> map) {
    return ReceiptSettings(
      shopName: (map['shopName'] as String?) ?? '',
      addressLine1: map['addressLine1'] ?? '',
      addressLine2: map['addressLine2'] ?? '',
      phone: map['phone'] ?? '',
      footerMessage: map['footerMessage'] ?? 'Thank You',
      money: MoneyFormat.fromMap(map),
    );
  }

  /// Loads the stored shop currency into [MoneyFormat.current] at boot,
  /// for code that formats money before any page read the settings.
  static Future<void> restoreMoneyFormat() async {
    final prefs = await SharedPreferences.getInstance();
    final json = prefs.getString(DataSlot.key(_prefsKey));
    if (json == null) {
      MoneyFormat.current = MoneyFormat.defaults;
      return;
    }
    try {
      MoneyFormat.current = MoneyFormat.fromMap(
        Map<String, dynamic>.from(jsonDecode(json) as Map),
      );
    } catch (_) {
      // Unreadable settings keep the default format.
    }
  }

  static const String _prefsKey = 'receipt_settings';
}

class ReceiptSettingsNotifier extends StateNotifier<ReceiptSettings> {
  ReceiptSettingsNotifier(this._ref) : super(ReceiptSettings()) {
    _ref.listen(syncChangesProvider(SyncEvent.settings), (previous, next) {
      if (next.hasValue) {
        reloadFromDisk();
      }
    });
    _loadSettings();
  }

  final Ref _ref;

  @override
  set state(ReceiptSettings value) {
    super.state = value;
    // Keep the synchronous accessor in step for non-widget code.
    MoneyFormat.current = value.money;
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final settingsJson = prefs.getString(DataSlot.key('receipt_settings'));
    // A shop with no saved settings (just switched to) starts blank, never
    // with the previous shop's header.
    state = settingsJson == null
        ? ReceiptSettings()
        : ReceiptSettings.fromMap(jsonDecode(settingsJson));
  }

  Future<void> reloadFromDisk() => _loadSettings();

  /// Saves the receipt header. Returns false (and changes nothing) when
  /// this account may not edit shop settings: only the owner publishes
  /// them, staff phones receive the owner's copy through sync.
  Future<bool> updateSettings(ReceiptSettings settings) async {
    if (!await ShopAppSettingsService().canEditShopSettings()) {
      return false;
    }
    state = settings;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        DataSlot.key('receipt_settings'), jsonEncode(settings.toMap()));
    await ShopAppSettingsService().touchLocal();
    DataSyncTriggers.trigger(reason: 'receipt_settings_updated');
    return true;
  }
}

/// The business name on this device's account (live, else the cached
/// copy from the last sign-in), for receipts whose header name is blank.
String? accountShopName() {
  final live = AccountService().current.shopName;
  if ((live ?? '').trim().isNotEmpty) return live;
  return ShopService().cachedShopName;
}

final receiptSettingsProvider =
    StateNotifierProvider<ReceiptSettingsNotifier, ReceiptSettings>((ref) {
  return ReceiptSettingsNotifier(ref);
});

/// The shop's money format; rebuilds when the owner (or a sync) changes
/// the currency.
final moneyFormatProvider = Provider<MoneyFormat>((ref) {
  return ref.watch(receiptSettingsProvider.select((s) => s.money));
});
