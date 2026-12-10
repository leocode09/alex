import '../models/customer_credit_entry.dart';
import 'json_blob_store.dart';

/// Append-only customer credit ledger (bonus / redeem / adjustment lines),
/// newest first.
class CustomerCreditRepository {
  static final BlobCollection<CustomerCreditEntry> _entries =
      BlobCollection<CustomerCreditEntry>(
    key: 'customer_credit_entries',
    deletedKey: 'deleted_customer_credit_entry_ids',
    fromMap: CustomerCreditEntry.fromMap,
    toMap: (e) => e.toMap(),
    idOf: (e) => e.id,
    versionOf: (e) => e.createdAt,
    compare: (a, b) => b.createdAt.compareTo(a.createdAt),
    appendOnly: true,
  );

  Future<List<CustomerCreditEntry>> getAll() => _entries.getAll();

  Future<List<CustomerCreditEntry>> entriesForCustomer(
    String customerId,
  ) async {
    final all = await _entries.getAll();
    return all.where((e) => e.customerId == customerId).toList();
  }

  /// Records a ledger line (an entry with the same id is replaced, so a
  /// retried write never duplicates it).
  Future<bool> insertEntry(CustomerCreditEntry entry) =>
      guardBlobWrite('Credit entry insert', () => _entries.save(entry));

  Future<List<String>> getDeletedIds() => _entries.getDeletedIds();

  /// Returns whether any local credit entry was actually removed.
  Future<bool> applyDeletedIds(List<String> ids) =>
      _entries.applyDeletedIds(ids);

  /// Sync import (insert-only ledger). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<CustomerCreditEntry> incoming) =>
      _entries.upsertFromSync(incoming);

  Future<bool> replaceAll(List<CustomerCreditEntry> entries) =>
      _entries.replaceAll(entries);

  /// Drops every entry (tombstones are kept).
  Future<void> clearLocal() => _entries.clearRecords();
}
