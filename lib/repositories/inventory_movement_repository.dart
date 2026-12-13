import '../models/inventory_movement.dart';
import '../models/sync_data.dart';
import 'json_blob_store.dart';

/// Append-only stock movement log, newest first.
///
/// The log is pruned by age, not just by count: every movement from the
/// last [retentionDays] days is kept (so the 30-day stock sheet stays
/// complete even for a busy shop whose sale lines alone fill thousands of
/// entries), and older ones only while the log holds fewer than
/// [minEntries]. [maxEntries] is a hard ceiling that bounds the blob.
///
/// The log is one JSON blob rewritten on every sale. [maxEntries] (4000) is
/// twice the old 2000-entry cap: about 1.37 MB at ~340 bytes a movement,
/// against about 0.7 MB before. It is kept that high so the 35-day stock
/// sheet stays complete for shops up to ~115 movements a day (busier shops
/// fall back to [historyStart] marking older days unknown); a shop below
/// ~57 a day never grows past [minEntries]. The per-sale cost stays off the
/// UI isolate: the store hands the movement objects to a background isolate
/// that runs `toMap` and the JSON encode (`encodeJsonList`), so the UI
/// isolate pays only the object copy (measured: ~0.7 ms for 4000 movements
/// on a desktop, against ~5 ms when the maps were built here) and the
/// SharedPreferences write. Moving the log to SQLite, like the sales
/// ledger, would make a sale append rows instead.
///
/// Pruning always drops the oldest entries, so the kept log is the newest
/// part of the history: anything older than the oldest kept movement may be
/// incomplete once the log has reached [minEntries] (see [historyStart]).
class InventoryMovementRepository {
  /// Movements younger than this are always kept (up to [maxEntries]).
  static const int retentionDays = 35;

  /// The newest this many are kept whatever their age, so a quiet shop
  /// keeps a long history.
  static const int minEntries = 2000;

  /// Hard ceiling on the log size, whatever the age of the entries. Bounds
  /// the per-sale write cost (see the class doc).
  static const int maxEntries = 4000;

  static final JsonBlobStore<InventoryMovement> _store =
      JsonBlobStore.records<InventoryMovement>(
    key: 'inventory_movements',
    fromMap: InventoryMovement.fromMap,
    toMap: (m) => m.toMap(),
    compare: _newestFirst,
    maxEntries: maxEntries,
  );

  static int _newestFirst(InventoryMovement a, InventoryMovement b) =>
      b.createdAt.compareTo(a.createdAt);

  /// Prunes [items] (sorted newest first) in place: keeps the newest
  /// [minEntries], plus every movement created at or after
  /// `now - retentionDays`, never more than [maxEntries]. Returns whether
  /// anything was dropped.
  static bool prune(List<InventoryMovement> items, DateTime now) {
    if (items.length <= minEntries) return false;
    final cutoff = now.subtract(const Duration(days: retentionDays));
    var keep = minEntries;
    while (keep < items.length &&
        keep < maxEntries &&
        !items[keep].createdAt.isBefore(cutoff)) {
      keep++;
    }
    if (keep >= items.length) return false;
    items.removeRange(keep, items.length);
    return true;
  }

  /// Where the kept log may start to be incomplete: the oldest kept
  /// movement once the log has reached [minEntries] (older ones may have
  /// been pruned), otherwise null (nothing was ever dropped). Shared by the
  /// stock sheet and sync's stock reconciliation.
  static DateTime? historyStart(List<InventoryMovement> movements) {
    if (movements.length < minEntries) return null;
    DateTime? oldest;
    for (final m in movements) {
      if (oldest == null || m.createdAt.isBefore(oldest)) oldest = m.createdAt;
    }
    return oldest;
  }

  Future<List<InventoryMovement>> getAllMovements() => _store.readAll();

  Future<bool> addMovement(InventoryMovement movement) =>
      addMovements([movement]);

  Future<bool> addMovements(List<InventoryMovement> newMovements) {
    if (newMovements.isEmpty) return Future<bool>.value(true);
    return guardBlobWrite(
      'Inventory movement insert',
      () => _store.mutate((items) {
        final fresh = List<InventoryMovement>.of(newMovements)
          ..sort(_newestFirst);
        items.insertAll(0, fresh);
        // New movements are nearly always the newest, so the log is already
        // in order; only re-sort when one is older than the previous head.
        // (The store's own normalize pass sorts once more before caching.)
        if (items.length > fresh.length &&
            _newestFirst(fresh.last, items[fresh.length]) > 0) {
          items.sort(_newestFirst);
        }
        prune(items, DateTime.now());
        return true;
      }),
    );
  }

  /// Sync import: inserts unknown movements (the log is append-only).
  /// Returns the applied ids; throws [SyncSaveException] (carrying them)
  /// when the log could not be saved.
  Future<List<String>> upsertFromSync(List<InventoryMovement> incoming) async {
    if (incoming.isEmpty) return const <String>[];
    var applied = const <String>[];
    final saved = await _store.mutate((items) {
      final outcome = SyncMerge.newerWins<InventoryMovement>(
        existing: items,
        incoming: incoming,
        idOf: (m) => m.id,
        versionOf: (m) => m.createdAt,
        appendOnly: true,
      );
      if (!outcome.changed) return false;
      items
        ..clear()
        ..addAll(outcome.merged)
        ..sort(_newestFirst);
      prune(items, DateTime.now());
      applied = [for (final m in outcome.applied) m.id];
      return true;
    });
    if (!saved) throw SyncSaveException('inventory_movements', applied);
    return applied;
  }

  Future<bool> replaceAllMovements(List<InventoryMovement> movements) =>
      _store.replaceAll(movements);

  /// Drops the whole log.
  Future<void> clearLocal() => _store.clear();
}
