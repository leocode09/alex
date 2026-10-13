import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/account_state.dart';
import '../models/license_policy.dart';
import 'admin/license_service.dart';
import 'cloud/account_service.dart';
import 'cloud/cloud_sync_service.dart';
import 'cloud/shop_lan_key_service.dart';
import 'data_sync_triggers.dart';
import 'lan_sync_service.dart';
import 'pin_service.dart';
import 'shop_peer_gate.dart';

/// What should be running for a given account / policy / preference.
/// Pure value type so the decision is unit-testable.
@immutable
class SyncPlan {
  const SyncPlan({
    required this.cloudShopId,
    required this.lanShopId,
    required this.lanStatus,
    required this.lanMessage,
    required this.pinShopId,
  });

  /// Shop to run cloud sync for, or null to keep it stopped.
  final String? cloudShopId;

  /// Shop to share with over LAN, or null to keep LAN stopped.
  final String? lanShopId;

  /// Status code / text to show while LAN is stopped.
  final String lanStatus;
  final String? lanMessage;

  /// Shop whose PIN should be kept fresh (approved members only).
  final String? pinShopId;

  static SyncPlan decide({
    required AccountState account,
    required LicensePolicy policy,
    required bool lanEnabled,
  }) {
    final shopId = account.linkedShopId;
    final licenseBlock = policy.blockReason();

    final cloudAllowed = shopId != null &&
        account.hasShopApproval &&
        licenseBlock == null &&
        policy.isFeatureEnabled(FeatureKey.cloudSync);

    String? lanShopId;
    var lanStatus = LanSyncStatus.running;
    String? lanMessage;
    final gate = ShopPeerGate.evaluate(account);
    if (!gate.isAllowed) {
      lanStatus = gate.statusCode!;
      lanMessage = gate.message;
    } else if (licenseBlock != null ||
        !policy.isFeatureEnabled(FeatureKey.lanSync)) {
      lanStatus = LanSyncStatus.disabledByAdmin;
      lanMessage = 'LAN sharing is turned off by the administrator.';
    } else if (!lanEnabled) {
      lanStatus = LanSyncStatus.paused;
      lanMessage = 'LAN sharing is off on this phone.';
    } else {
      lanShopId = gate.shopId;
    }

    return SyncPlan(
      cloudShopId: cloudAllowed ? shopId : null,
      lanShopId: lanShopId,
      lanStatus: lanStatus,
      lanMessage: lanMessage,
      pinShopId: account.hasShopApproval ? shopId : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SyncPlan &&
      other.cloudShopId == cloudShopId &&
      other.lanShopId == lanShopId &&
      other.lanStatus == lanStatus &&
      other.lanMessage == lanMessage &&
      other.pinShopId == pinShopId;

  @override
  int get hashCode =>
      Object.hash(cloudShopId, lanShopId, lanStatus, lanMessage, pinShopId);

  @override
  String toString() => 'SyncPlan(cloud: $cloudShopId, lan: $lanShopId '
      '($lanStatus), pin: $pinShopId)';
}

/// The only place that starts and stops cloud sync and LAN sharing.
///
/// Inputs: the cached [AccountState] (never a network read), the license
/// policy, the persisted "LAN sharing enabled" preference and app
/// lifecycle. Every input change re-evaluates a [SyncPlan]; transitions are
/// applied one at a time (stop before start, shop change = stop + start).
/// Logout, shop change, rejection or an admin toggle therefore stop the
/// matching transport immediately, and approval starts it without the user
/// touching anything.
class SyncCoordinator {
  SyncCoordinator._();

  static final SyncCoordinator instance = SyncCoordinator._();

  static const String lanPreferenceKey = 'lan_sharing_enabled';
  static const Duration _lanKeyRefreshInterval = Duration(minutes: 3);
  static const Duration _maxLanKeyRetryDelay = Duration(hours: 1);
  // System dialogs (permissions, pickers) also fire "resumed"; only the
  // first resume in this window retries transports / refreshes the PIN.
  static const Duration _resumeRetryInterval = Duration(minutes: 1);

  /// Persisted user preference (default on). Toggled by the LAN page.
  final ValueNotifier<bool> lanSharingEnabled = ValueNotifier<bool>(true);

  bool _preferenceLoaded = false;
  AccountState? _account;
  LicensePolicy? _policy;
  SyncPlan? _applied;
  String? _cloudShopId;
  String? _lanShopId;
  String? _pinShopId;
  String? _lanKeyRefreshShopId;
  DateTime? _lanKeyRefreshAt;
  bool _lanKeyRefreshInFlight = false;
  Timer? _lanKeyRetryTimer;
  Duration _lanKeyRetryDelay = _lanKeyRefreshInterval;
  DateTime? _lastResumeRetryAt;
  Future<void> _queue = Future.value();

  SyncPlan? get currentPlan => _applied;

  void updateAccount(AccountState account) {
    if (account == _account) return;
    _account = account;
    unawaited(_schedule());
  }

  /// [force] re-evaluates an unchanged policy (a licence expiry passing
  /// changes the decision without changing the policy value).
  void updatePolicy(LicensePolicy policy, {bool force = false}) {
    if (!force && policy == _policy) return;
    _policy = policy;
    unawaited(_schedule());
  }

  /// App came back to the foreground: retry anything that should run,
  /// refresh the shop PIN and push a cheap delta. No full uploads.
  void onAppResumed() {
    final now = DateTime.now();
    final last = _lastResumeRetryAt;
    if (last == null || now.difference(last) >= _resumeRetryInterval) {
      _lastResumeRetryAt = now;
      unawaited(_schedule(resumed: true));
    }
    unawaited(LanSyncService().onNetworkResume());
    unawaited(DataSyncTriggers.trigger(reason: 'resume'));
  }

  /// Cloud Sync page "Clear local data and sync": wipes another shop's data
  /// (found by cloud sync or LAN sharing), restarts cloud sync if it was
  /// paused by it, and re-evaluates LAN sharing, which the same mismatch
  /// kept off. Returns false when there was nothing to clear.
  Future<bool> clearLocalDataFromOtherShop() async {
    final cleared = await CloudSyncService().clearLocalDataAndSync();
    await _schedule();
    return cleared;
  }

  /// LAN page Start / Stop.
  Future<void> setLanSharingEnabled(bool enabled) async {
    lanSharingEnabled.value = enabled;
    _preferenceLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(lanPreferenceKey, enabled);
    } catch (e) {
      debugPrint('SyncCoordinator: could not save LAN preference: $e');
    }
    await _schedule(retryLanKey: true);
  }

  Future<void> _schedule({bool resumed = false, bool retryLanKey = false}) {
    final next = _queue.then((_) => _apply(
          resumed: resumed,
          retryLanKey: retryLanKey || resumed,
        ));
    _queue = next.catchError((Object e, StackTrace st) {
      debugPrint('SyncCoordinator: apply failed: $e\n$st');
    });
    return _queue;
  }

  Future<void> _loadPreference() async {
    if (_preferenceLoaded) return;
    _preferenceLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      lanSharingEnabled.value = prefs.getBool(lanPreferenceKey) ?? true;
    } catch (_) {
      // Keep the default.
    }
  }

  /// Idempotent: safe to run on every input change. Starting a transport
  /// that already runs is a no-op, and retrying one that could not start
  /// (e.g. auth was still restoring) is cheap and local.
  Future<void> _apply({
    required bool resumed,
    required bool retryLanKey,
  }) async {
    await _loadPreference();
    final account = _account ?? AccountService().current;
    final plan = SyncPlan.decide(
      account: account,
      policy: _policy ?? LicenseService().current,
      lanEnabled: lanSharingEnabled.value,
    );
    _applied = plan;

    await _applyCloud(plan);
    await _applyLan(plan, account, retryLanKey: retryLanKey);
    _applyPin(plan, account, resumed: resumed);
  }

  Future<void> _applyCloud(SyncPlan plan) async {
    final cloud = CloudSyncService();
    final target = plan.cloudShopId;
    if (target == null) {
      if (_cloudShopId != null || cloud.isRunning) {
        _cloudShopId = null;
        await cloud.stop();
      }
      return;
    }
    if (_cloudShopId != null && _cloudShopId != target) {
      await cloud.stop();
    }
    _cloudShopId = target;
    if (!cloud.isRunning) {
      // Not awaited: the first start may wait on the network and must never
      // hold up LAN decisions. start() is idempotent and re-entrancy safe.
      unawaited(cloud.start().catchError((Object e) {
        debugPrint('SyncCoordinator: cloud start failed: $e');
      }));
    }
  }

  Future<void> _applyLan(
    SyncPlan plan,
    AccountState account, {
    required bool retryLanKey,
  }) async {
    final lan = LanSyncService();
    final target = plan.lanShopId;
    if (target == null) {
      _lanShopId = null;
      _cancelLanKeyRetry();
      if (lan.isRunning ||
          lan.isStarting ||
          lan.status != plan.lanStatus ||
          lan.statusMessage != plan.lanMessage) {
        await lan.stop(status: plan.lanStatus, message: plan.lanMessage);
      }
      return;
    }
    if (_lanShopId != null && _lanShopId != target) {
      await lan.stop();
    }
    _lanShopId = target;
    if (lan.isRunning && !await _runsWithCachedKey(lan, target)) {
      // The shop key changed since sharing started (e.g. another phone of
      // the owner created it first): peers with the current key could
      // never connect, so restart with it.
      await lan.stop();
    }
    if (!lan.isRunning) {
      await lan.start(account: account);
    }
    if (lan.status == LanSyncStatus.lanKeyMissing) {
      _refreshLanKey(account, target, force: retryLanKey);
    } else {
      _cancelLanKeyRetry();
      // Keep the cached key current (throttled to one read per interval).
      if (lan.isRunning) _refreshLanKey(account, target, force: false);
    }
  }

  static Future<bool> _runsWithCachedKey(
      LanSyncService lan, String shopId) async {
    final cached = await ShopLanKeyService.instance.cachedKey(shopId);
    if (cached == null || cached.isEmpty) return true;
    return lan.activeKeyTag == ShopLanKeyService.tagFor(cached);
  }

  void _cancelLanKeyRetry() {
    _lanKeyRetryTimer?.cancel();
    _lanKeyRetryTimer = null;
    _lanKeyRetryDelay = _lanKeyRefreshInterval;
  }

  /// No key yet (offline, or the owner's phone has not created it): look
  /// again later with exponential backoff (3 min → 1 h) instead of waiting
  /// for the next account change or app resume.
  void _scheduleLanKeyRetry(String shopId) {
    _lanKeyRetryTimer?.cancel();
    final delay = _lanKeyRetryDelay;
    final doubled = delay * 2;
    _lanKeyRetryDelay =
        doubled > _maxLanKeyRetryDelay ? _maxLanKeyRetryDelay : doubled;
    _lanKeyRetryTimer = Timer(delay, () {
      _lanKeyRetryTimer = null;
      if (_lanShopId == shopId) unawaited(_schedule());
    });
  }

  /// Fetches the shop LAN key — when LAN is allowed but none is cached, and
  /// to check that a running LAN uses the current one — at most once per
  /// [_lanKeyRefreshInterval] per shop unless [force]d. Re-applies when a
  /// key arrives or differs from the running one, so LAN (re)starts without
  /// user action.
  void _refreshLanKey(AccountState account, String shopId,
      {required bool force}) {
    if (_lanKeyRefreshInFlight) return;
    final now = DateTime.now();
    final last = _lanKeyRefreshAt;
    if (!force &&
        _lanKeyRefreshShopId == shopId &&
        last != null &&
        now.difference(last) < _lanKeyRefreshInterval) {
      return;
    }
    _lanKeyRefreshShopId = shopId;
    _lanKeyRefreshAt = now;
    _lanKeyRefreshInFlight = true;
    unawaited(() async {
      try {
        final key = await ShopLanKeyService.instance
            .refresh(shopId, isOwner: account.isOwner);
        _lanKeyRefreshInFlight = false;
        if (_lanShopId != shopId) return;
        if (key != null && key.isNotEmpty) {
          final lan = LanSyncService();
          if (!lan.isRunning ||
              lan.activeKeyTag != ShopLanKeyService.tagFor(key)) {
            await _schedule();
          }
        } else {
          _scheduleLanKeyRetry(shopId);
        }
      } catch (e) {
        debugPrint('SyncCoordinator: LAN key refresh failed: $e');
        if (_lanShopId == shopId) _scheduleLanKeyRetry(shopId);
      } finally {
        _lanKeyRefreshInFlight = false;
      }
    }());
  }

  void _applyPin(SyncPlan plan, AccountState account, {required bool resumed}) {
    final target = plan.pinShopId;
    if (target == null) {
      _pinShopId = null;
      return;
    }
    if (target == _pinShopId && !resumed) return;
    _pinShopId = target;
    // Network part of the shop PIN (staff import / owner publish). Never
    // throws and never blocks on write acks.
    unawaited(PinService().refreshShopPin(account));
  }
}
