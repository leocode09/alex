import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'data_sync_triggers.dart';
import 'shop_app_settings_service.dart';
import '../providers/sync_events_provider.dart';
import 'sync_event_bus.dart';
import 'data_slot.dart';

class BonusRule {
  final bool enabled;
  final int windowDays;
  final double thresholdAmount;
  final double bonusAmount;

  const BonusRule({
    required this.enabled,
    required this.windowDays,
    required this.thresholdAmount,
    required this.bonusAmount,
  });

  static const BonusRule defaults = BonusRule(
    enabled: true,
    windowDays: 7,
    thresholdAmount: 2000.0,
    bonusAmount: 5.0,
  );

  BonusRule copyWith({
    bool? enabled,
    int? windowDays,
    double? thresholdAmount,
    double? bonusAmount,
  }) {
    return BonusRule(
      enabled: enabled ?? this.enabled,
      windowDays: windowDays ?? this.windowDays,
      thresholdAmount: thresholdAmount ?? this.thresholdAmount,
      bonusAmount: bonusAmount ?? this.bonusAmount,
    );
  }
}

class BonusRuleService {
  static const String _kEnabled = 'bonus_rule_enabled';
  static const String _kWindowDays = 'bonus_rule_window_days';
  static const String _kThreshold = 'bonus_rule_threshold';
  static const String _kBonus = 'bonus_rule_bonus';

  Future<BonusRule> load() async {
    final prefs = await SharedPreferences.getInstance();
    return BonusRule(
      enabled:
          prefs.getBool(DataSlot.key(_kEnabled)) ?? BonusRule.defaults.enabled,
      windowDays: prefs.getInt(DataSlot.key(_kWindowDays)) ??
          BonusRule.defaults.windowDays,
      thresholdAmount: prefs.getDouble(DataSlot.key(_kThreshold)) ??
          BonusRule.defaults.thresholdAmount,
      bonusAmount: prefs.getDouble(DataSlot.key(_kBonus)) ??
          BonusRule.defaults.bonusAmount,
    );
  }

  Future<void> save(BonusRule rule) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(DataSlot.key(_kEnabled), rule.enabled);
    await prefs.setInt(DataSlot.key(_kWindowDays), rule.windowDays);
    await prefs.setDouble(DataSlot.key(_kThreshold), rule.thresholdAmount);
    await prefs.setDouble(DataSlot.key(_kBonus), rule.bonusAmount);
  }
}

class BonusRuleNotifier extends StateNotifier<BonusRule> {
  BonusRuleNotifier(this._ref, this._service) : super(BonusRule.defaults) {
    _ref.listen(syncChangesProvider(SyncEvent.settings), (previous, next) {
      if (next.hasValue) {
        refresh();
      }
    });
    _load();
  }

  final Ref _ref;
  final BonusRuleService _service;

  Future<void> _load() async {
    state = await _service.load();
  }

  /// Saves the rule. Returns false (and changes nothing) when this account
  /// may not edit shop settings: only the owner publishes them, staff
  /// phones receive the owner's copy through sync.
  Future<bool> update(BonusRule rule) async {
    if (!await ShopAppSettingsService().canEditShopSettings()) {
      return false;
    }
    await _service.save(rule);
    state = rule;
    await ShopAppSettingsService().touchLocal();
    DataSyncTriggers.trigger(reason: 'bonus_rule_updated');
    return true;
  }

  Future<void> refresh() => _load();
}

final bonusRuleServiceProvider =
    Provider<BonusRuleService>((ref) => BonusRuleService());

final bonusRuleProvider =
    StateNotifierProvider<BonusRuleNotifier, BonusRule>((ref) {
  return BonusRuleNotifier(ref, ref.watch(bonusRuleServiceProvider));
});
