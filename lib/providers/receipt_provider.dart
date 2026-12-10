import 'dart:convert';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/data_sync_triggers.dart';
import '../services/shop_app_settings_service.dart';
import '../services/sync_event_bus.dart';
import 'sync_events_provider.dart';

class ReceiptSettings {
  final String shopName;
  final String addressLine1;
  final String addressLine2;
  final String phone;
  final String footerMessage;

  ReceiptSettings({
    this.shopName = 'Alex Shop',
    this.addressLine1 = 'Mbare musika',
    this.addressLine2 = 'Harare',
    this.phone = '0784712870',
    this.footerMessage = 'Thank You',
  });

  ReceiptSettings copyWith({
    String? shopName,
    String? addressLine1,
    String? addressLine2,
    String? phone,
    String? footerMessage,
  }) {
    return ReceiptSettings(
      shopName: shopName ?? this.shopName,
      addressLine1: addressLine1 ?? this.addressLine1,
      addressLine2: addressLine2 ?? this.addressLine2,
      phone: phone ?? this.phone,
      footerMessage: footerMessage ?? this.footerMessage,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'shopName': shopName,
      'addressLine1': addressLine1,
      'addressLine2': addressLine2,
      'phone': phone,
      'footerMessage': footerMessage,
    };
  }

  factory ReceiptSettings.fromMap(Map<String, dynamic> map) {
    return ReceiptSettings(
      shopName: map['shopName'] ?? 'Alex Shop',
      addressLine1: map['addressLine1'] ?? 'Mbare musika',
      addressLine2: map['addressLine2'] ?? 'Harare',
      phone: map['phone'] ?? '0784712870',
      footerMessage: map['footerMessage'] ?? 'Thank You',
    );
  }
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

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final settingsJson = prefs.getString('receipt_settings');
    if (settingsJson != null) {
      state = ReceiptSettings.fromMap(jsonDecode(settingsJson));
    }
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
    await prefs.setString('receipt_settings', jsonEncode(settings.toMap()));
    await ShopAppSettingsService().touchLocal();
    DataSyncTriggers.trigger(reason: 'receipt_settings_updated');
    return true;
  }
}

final receiptSettingsProvider =
    StateNotifierProvider<ReceiptSettingsNotifier, ReceiptSettings>((ref) {
  return ReceiptSettingsNotifier(ref);
});
