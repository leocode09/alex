import '../models/inventory_movement.dart';
import '../models/sync_data.dart';
import 'json_blob_store.dart';

/// Append-only stock movement log, newest first, capped at [maxEntries].
class InventoryMovementRepository {
  /// Oldest movements beyond this many are dropped, so history older than
  /// the oldest kept movement is incomplete once the log is full.
  static const int maxEntries = 2000;

  static final JsonBlobStore<InventoryMovement> _store =
      JsonBlobStore.records<InventoryMovement>(
    key: 'inventory_movements',
    fromMap: InventoryMovement.fromMap,
    toMap: (m) => m.toMap(),
    compare: (a, b) => b.createdAt.compareTo(a.createdAt),
    maxEntries: maxEntries,
  );

  Future<List<InventoryMovement>> getAllMovements() => _store.readAll();

  Future<bool> addMovement(InventoryMovement movement) =>
      addMovements([movement]);

  Future<bool> addMovements(List<InventoryMovement> newMovements) {
    if (newMovements.isEmpty) return Future<bool>.value(true);
    return guardBlobWrite(
      'Inventory movement insert',
      () => _store.mutate((items) {
        items.insertAll(0, newMovements);
        return true;
      }),
    );
  }

  /// Sync import: inserts unknown movements (the log is append-only).
  /// Returns the applied ids; throws when the log could not be saved.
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
        ..addAll(outcome.merged);
      applied = [for (final m in outcome.applied) m.id];
      return true;
    });
    if (!saved) {
      throw StateError('Failed to save synced inventory movements.');
    }
    return applied;
  }

  Future<bool> replaceAllMovements(List<InventoryMovement> movements) =>
      _store.replaceAll(movements);

  /// Drops the whole log.
  Future<void> clearLocal() => _store.clear();
}
