import '../models/customer_payment_entry.dart';
import 'json_blob_store.dart';

/// Append-only log of customer repayments, newest first (see
/// [CustomerPaymentEntry]).
class CustomerPaymentRepository {
  static final BlobCollection<CustomerPaymentEntry> _entries =
      BlobCollection<CustomerPaymentEntry>(
    key: 'customer_payments',
    deletedKey: 'deleted_customer_payment_ids',
    fromMap: CustomerPaymentEntry.fromMap,
    toMap: (e) => e.toMap(),
    idOf: (e) => e.id,
    versionOf: (e) => e.createdAt,
    compare: (a, b) => b.createdAt.compareTo(a.createdAt),
    appendOnly: true,
  );

  Future<List<CustomerPaymentEntry>> getAll() => _entries.getAll();

  Future<List<CustomerPaymentEntry>> entriesForCustomer(
    String customerId,
  ) async {
    final all = await _entries.getAll();
    return all.where((e) => e.customerId == customerId).toList();
  }

  /// Records a payment (an entry with the same id is replaced, so a retried
  /// write never duplicates it). False when it could not be saved.
  Future<bool> insertEntry(CustomerPaymentEntry entry) =>
      guardBlobWrite('Payment entry insert', () => _entries.save(entry));

  Future<List<String>> getDeletedIds() => _entries.getDeletedIds();

  /// Returns whether any local payment entry was actually removed.
  Future<bool> applyDeletedIds(List<String> ids) =>
      _entries.applyDeletedIds(ids);

  /// Sync import (insert-only log). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<CustomerPaymentEntry> incoming) =>
      _entries.upsertFromSync(incoming);

  Future<bool> replaceAll(List<CustomerPaymentEntry> entries) =>
      _entries.replaceAll(entries);

  /// Drops every entry (tombstones are kept).
  Future<void> clearLocal() => _entries.clearRecords();
}
