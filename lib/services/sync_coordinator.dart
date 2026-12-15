import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/account_state.dart';
import '../models/license_policy.dart';
import 'admin/license_service.dart';
import 'bluetooth_sync_service.dart';
import 'cloud/account_service.dart';
import 'cloud/cloud_sync_service.dart';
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
  DateTime? _lastResumeRetryAt;
  Future<void> _queue = Future.value();

  SyncPlan? get currentPlan => _applied;

  void updateAccount(AccountState account) {
    if (account == _account) return;
    _account = account;
    unawaited(_schedule());
  }

  /// [force] re-evaluates an unchanged policy (a license expiry passing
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
    DataSyncTriggers.trigger(reason: 'resume');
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

  /// Stops cloud sync and LAN sharing, runs [body] (e.g. wiping local data,
  /// see `LocalDataWiper`), then re-applies the plan so whatever should run
  /// starts again from the new local state. Serialized with every other
  /// transition; errors from [body] reach the caller.
  Future<void> runWithTransportsStopped(Future<void> Function() body) {
    final run = _queue.then((_) async {
      _cloudShopId = null;
      _lanShopId = null;
      await CloudSyncService().stop();
      await LanSyncService().stop();
      try {
        await body();
      } finally {
        await _apply(resumed: false);
      }
    });
    _queue = run.catchError((Object e, StackTrace st) {
      debugPrint('SyncCoordinator: paused run failed: $e\n$st');
    });
    return run;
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
    await _schedule();
  }

  Future<void> _schedule({bool resumed = false}) {
    final next = _queue.then((_) => _apply(resumed: resumed));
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
  Future<void> _apply({required bool resumed}) async {
    await _loadPreference();
    final account = _account ?? AccountService().current;
    final plan = SyncPlan.decide(
      account: account,
      policy: _policy ?? LicenseService().current,
      lanEnabled: lanSharingEnabled.value,
    );
    _applied = plan;

    await _applyCloud(plan);
    await _applyLan(plan, account);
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

  Future<void> _applyLan(SyncPlan plan, AccountState account) async {
    final lan = LanSyncService();
    final target = plan.lanShopId;
    // Bluetooth sync follows the shop rule of LAN sharing, not its switch.
    unawaited(BluetoothSyncService()
        .setShop(ShopPeerGate.evaluate(account).shopId)
        .catchError((Object e) {
      debugPrint('SyncCoordinator: Bluetooth sync failed to start: $e');
    }));
    if (target == null) {
      _lanShopId = null;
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
    if (!lan.isRunning) {
      await lan.start(account: account);
    }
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
