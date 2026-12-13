import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../helpers/license_gate.dart';
import '../../models/account_state.dart';
import '../../models/license_policy.dart';
import '../../models/sync_data.dart';
import '../../repositories/sale_repository.dart';
import '../bonus_rule_service.dart';
import '../cloud/firebase_init.dart';
import '../cloud/account_service.dart';
import '../sync_event_bus.dart';
import '../sync_service.dart';

/// Keeps the local sales ledger light by evicting old, fully-paid, and
/// confirmed-backed-up sales while the full history stays in the cloud.
///
/// Safety rules (all must hold before anything is evicted):
///   - Firebase is available AND cloud sync is licensed AND this account is
///     approved for the shop the local data belongs to (so there is a real
///     cloud backup). Local-only devices keep everything.
///   - The sale is fully paid (unpaid / "Pay Later" sales are kept forever).
///   - The sale is confirmed backed up (`backed_up = 1`, set only after the
///     cloud acknowledged that exact version, or when it came from the cloud).
///   - The sale is older than `max(retentionDays, bonusWindowDays)` so the
///     dashboard's week-over-week trend and the bonus spend window keep
///     working off local data.
class LocalRetentionService {
  LocalRetentionService._internal();

  static final LocalRetentionService instance =
      LocalRetentionService._internal();

  /// Default local window for paid sales (~2 weeks). Wider than 7 days so the
  /// dashboard's "vs last week" comparison (which looks back ~13 days) still
  /// has local data.
  static const int retentionDays = 14;

  final SaleRepository _saleRepo = SaleRepository();
  final BonusRuleService _bonusRuleService = BonusRuleService();

  bool _running = false;

  /// True when this device has a real cloud backup to evict against: an
  /// approved member of a licensed shop whose local data belongs to that
  /// shop (rows are only evicted once the cloud acknowledged them).
  Future<bool> canEvict() async {
    if (!FirebaseInit.available) return false;
    if (!LicenseGate.isAllowed(FeatureKey.cloudSync)) return false;
    final account = AccountService().current;
    if (account.linkedShopId == null || !account.hasShopApproval) return false;
    return evictionAllowed(
      firebaseAvailable: true,
      cloudSyncLicensed: true,
      account: account,
      localDataShopId: await SyncService().localDataShopId(),
    );
  }

  /// The rule behind [canEvict], over plain inputs: Firebase is up, cloud
  /// sync is licensed, the account is approved for a linked shop, and the
  /// local data belongs to that shop.
  static bool evictionAllowed({
    required bool firebaseAvailable,
    required bool cloudSyncLicensed,
    required AccountState account,
    required String? localDataShopId,
  }) {
    if (!firebaseAvailable || !cloudSyncLicensed) return false;
    final shopId = account.linkedShopId;
    if (shopId == null || !account.hasShopApproval) return false;
    return localDataShopId == shopId;
  }

  /// Days of paid sales kept locally: `max(retentionDays, bonus window)`.
  /// Cloud sync bounds a device's first download of sales to the same
  /// window.
  Future<int> localWindowDays() async {
    final rule = await _bonusRuleService.load();
    final bonusDays = rule.enabled ? rule.windowDays : 0;
    return math.max(retentionDays, bonusDays);
  }

  /// Start of the local window: midnight [localWindowDays] days before
  /// [now]. Paid sales created before it may be evicted (when [canEvict])
  /// and are left out of LAN full snapshots
  /// (`SyncService.exportPeerSnapshot`).
  Future<DateTime> localCutoff({DateTime? now}) async {
    final keepDays = await localWindowDays();
    final current = now ?? DateTime.now();
    final startOfToday = DateTime(current.year, current.month, current.day);
    return startOfToday.subtract(Duration(days: keepDays));
  }

  /// Evict eligible sales. Best-effort and never throws.
  Future<void> run() async {
    if (_running) return;
    _running = true;
    try {
      if (!await canEvict()) {
        return;
      }
      await evictBefore(await localCutoff());
    } catch (e) {
      if (kDebugMode) {
        debugPrint('LocalRetention: run failed -> $e');
      }
    } finally {
      _running = false;
    }
  }

  /// Drops paid, confirmed-backed-up sales created before [cutoff] (no
  /// tombstones) and advances the retention watermark to [cutoff]. Only
  /// [run] calls this, after [canEvict]; returns how many rows went.
  @visibleForTesting
  Future<int> evictBefore(DateTime cutoff) async {
    final evictable = await _saleRepo.getEvictableSaleIds(cutoff);
    var removed = 0;
    if (evictable.isNotEmpty) {
      removed = await _saleRepo.evictSalesLocally(evictable);
    }

    // Advance the watermark so sync won't re-import these evicted rows.
    await _saleRepo.setRetentionWatermark(cutoff);

    if (removed > 0) {
      SyncEventBus.instance.emit(
        reason: 'retention_evict',
        collections: const {SyncCollections.sales},
      );
      if (kDebugMode) {
        debugPrint('LocalRetention: evicted $removed old sale(s).');
      }
    }
    return removed;
  }
}
