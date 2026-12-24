import '../models/stock_invoice.dart';
import 'json_blob_store.dart';

/// Stock invoices, newest first (see [StockInvoice]). Never edited: a
/// change deletes the invoice and writes a new one.
class StockInvoiceRepository {
  /// Newest kept on the phone (about three months at three a day); older
  /// ones stay in the cloud.
  static const int maxEntries = 300;

  /// Newest sent in a full LAN or Bluetooth snapshot.
  static const int snapshotEntries = 90;

  static final BlobCollection<StockInvoice> _entries =
      BlobCollection<StockInvoice>(
    key: 'stock_invoices',
    deletedKey: 'deleted_stock_invoice_ids',
    fromMap: StockInvoice.fromMap,
    toMap: (e) => e.toMap(),
    idOf: (e) => e.id,
    versionOf: (e) => e.createdAt,
    compare: newestFirst,
    maxEntries: maxEntries,
    appendOnly: true,
  );

  /// Newest first; a sold invoice sits above the count that made it (they
  /// share their time).
  static int newestFirst(StockInvoice a, StockInvoice b) {
    final byTime = b.createdAt.compareTo(a.createdAt);
    return byTime != 0 ? byTime : b.kind.index.compareTo(a.kind.index);
  }

  Future<List<StockInvoice>> getAll() => _entries.getAll();

  /// False when it could not be saved.
  Future<bool> insert(StockInvoice invoice) =>
      guardBlobWrite('Stock invoice insert', () => _entries.save(invoice));

  Future<bool> delete(String id) =>
      guardBlobWrite('Stock invoice delete', () => _entries.delete(id));

  Future<List<String>> getDeletedIds() => _entries.getDeletedIds();

  /// Returns whether any local invoice was actually removed.
  Future<bool> applyDeletedIds(List<String> ids) =>
      _entries.applyDeletedIds(ids);

  /// Sync import (insert-only). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<StockInvoice> incoming) =>
      _entries.upsertFromSync(incoming);

  Future<bool> replaceAll(List<StockInvoice> invoices) =>
      _entries.replaceAll(invoices);

  /// Drops every invoice (tombstones are kept).
  Future<void> clearLocal() => _entries.clearRecords();
}
