import 'cloud/account_service.dart';
import 'cloud/cloud_sync_service.dart';
import 'sync_coordinator.dart';
import 'sync_service.dart';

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
/// Never call `SharedPreferences.clear()` for this: it would also destroy
/// the device identity and account state.
class LocalDataWiper {
  const LocalDataWiper();

  /// The full flow: stops cloud sync and LAN sharing, wipes, then lets
  /// [SyncCoordinator] start them again (the cloud re-pulls, LAN peers send
  /// a full snapshot on reconnect).
  Future<void> wipe() =>
      SyncCoordinator.instance.runWithTransportsStopped(wipeStoredData);

  /// The storage part of [wipe], with sync already stopped.
  Future<void> wipeStoredData() async {
    await SyncService().clearLocalBusinessData();
    final shopId = AccountService().current.linkedShopId;
    if (shopId != null) {
      await CloudSyncService().resetForFreshPull(shopId);
    }
  }
}
