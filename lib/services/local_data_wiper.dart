import 'cloud/account_service.dart';
import 'cloud/cloud_sync_service.dart';
import 'sync_coordinator.dart';
import 'sync_service.dart';

/// What [LocalDataWiper.prepare] found before a wipe.
class WipeReadiness {
  const WipeReadiness({
    required this.cloudActive,
    required this.unsyncedChanges,
  });

  /// Cloud sync is running for this phone's shop (so the cloud copy
  /// downloads again after the wipe).
  final bool cloudActive;

  /// Local changes not confirmed in the cloud (sales, products, customers,
  /// deletions, records relayed from LAN peers). Null when this phone is
  /// not linked to a shop, so nothing can be checked.
  final int? unsyncedChanges;

  /// Everything on this phone is confirmed in the cloud.
  bool get fullyBackedUp => unsyncedChanges == 0;
}

/// Thrown by [LocalDataWiper.wipe] when, once sync was stopped, more local
/// changes were found un-uploaded than the user accepted. Nothing was
/// deleted.
class WipeAbortedException implements Exception {
  const WipeAbortedException(this.unsyncedChanges);

  final int unsyncedChanges;

  @override
  String toString() =>
      '$unsyncedChanges change(s) on this phone are not backed up yet. '
      'Nothing was cleared.';
}

/// Settings → "Clear All Data": removes this shop's business data from this
/// phone.
///
/// What goes: products, categories (re-seeded with the defaults), stock
/// movements and baselines, sales (SQLite ledger), customers, credit
/// entries, expenses, employees and stores — on disk and in every
/// repository cache — plus the pending cloud relay list and this shop's
/// cloud pull cursors / push watermark, so cloud sync downloads the shop
/// again from scratch instead of believing it is up to date.
///
/// What stays: the install id, the signed-in account, the PIN, LAN pairing,
/// app preferences and shop settings, and the sync tombstones (ids are
/// unique, and keeping them stops peers resurrecting deleted records).
/// Tombstones that never reached the cloud are still uploaded afterwards.
/// Never call `SharedPreferences.clear()` for this: it would also destroy
/// the device identity and account state.
///
/// Only what is already in the cloud comes back (and for sales and stock
/// movements only the recent window, see [CloudSyncService.firstSyncWindow],
/// plus unpaid sales), so callers run [prepare] first: it uploads pending
/// changes and reports what would be lost.
class LocalDataWiper {
  const LocalDataWiper();

  /// Uploads pending changes (when cloud sync is running, waiting at most
  /// [uploadTimeout] for the acknowledgement) and reports what is still not
  /// backed up.
  Future<WipeReadiness> prepare({
    Duration uploadTimeout = const Duration(seconds: 20),
  }) async {
    final shopId = AccountService().current.linkedShopId;
    if (shopId == null) {
      return const WipeReadiness(cloudActive: false, unsyncedChanges: null);
    }
    final cloud = CloudSyncService();
    final active =
        cloud.isRunning && !cloud.hasShopMismatch && cloud.shopId == shopId;
    final remaining = active
        ? await cloud.uploadPendingAndWait(shopId, timeout: uploadTimeout)
        : await cloud.countUnsyncedChanges(shopId);
    return WipeReadiness(cloudActive: active, unsyncedChanges: remaining);
  }

  /// The full flow: stops cloud sync and LAN sharing, wipes, then lets
  /// [SyncCoordinator] start them again (the cloud re-pulls; LAN peers send
  /// their whole history, every sale included, when this phone reconnects).
  ///
  /// [acceptedUnsynced] is how many un-uploaded changes the user agreed to
  /// lose (from [prepare]). When more are found once sync has stopped (a
  /// sale or a peer import arrived meanwhile) nothing is deleted and
  /// [WipeAbortedException] is thrown. Null skips the check (the phone is
  /// not linked to a shop, so nothing can be counted).
  Future<void> wipe({required int? acceptedUnsynced}) =>
      SyncCoordinator.instance.runWithTransportsStopped(() async {
        final shopId = AccountService().current.linkedShopId;
        if (shopId != null && acceptedUnsynced != null) {
          final now = await CloudSyncService().countUnsyncedChanges(shopId);
          if (now > acceptedUnsynced) throw WipeAbortedException(now);
        }
        await wipeStoredData();
      });

  /// The storage part of [wipe], with sync already stopped.
  Future<void> wipeStoredData() async {
    await SyncService().clearLocalBusinessData();
    final shopId = AccountService().current.linkedShopId;
    if (shopId != null) {
      await CloudSyncService().resetForFreshPull(shopId);
    }
  }
}
