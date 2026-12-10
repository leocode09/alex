import '../models/store.dart';
import 'json_blob_store.dart';

/// Stores (branches). No screen edits them any more, but the records (and
/// their sync keys) are kept and relayed so phones on older versions that
/// still have the screens keep converging.
class StoreRepository {
  static final BlobCollection<Store> _stores = BlobCollection<Store>(
    key: 'stores',
    deletedKey: 'deleted_store_ids',
    fromMap: Store.fromMap,
    toMap: (s) => s.toMap(),
    idOf: (s) => s.id,
    versionOf: (s) => s.updatedAt,
    compare: (a, b) => compareNames(a.name, b.name),
  );

  Future<List<Store>> getAllStores() => _stores.getAll();

  Future<List<String>> getDeletedStoreIds() => _stores.getDeletedIds();

  /// Returns whether any local store was actually removed.
  Future<bool> applyDeletedStoreIds(List<String> ids) =>
      _stores.applyDeletedIds(ids);

  /// Sync import (newest `updatedAt` wins). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<Store> incoming) =>
      _stores.upsertFromSync(incoming);

  Future<bool> replaceAllStores(List<Store> stores) =>
      _stores.replaceAll(stores);

  /// Drops every store (tombstones are kept).
  Future<void> clearLocal() => _stores.clearRecords();
}
