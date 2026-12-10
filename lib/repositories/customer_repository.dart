import '../models/customer.dart';
import 'json_blob_store.dart';

/// Customer book, stored as one JSON list (see [BlobCollection]).
class CustomerRepository {
  static final BlobCollection<Customer> _customers = BlobCollection<Customer>(
    key: 'customers',
    deletedKey: 'deleted_customer_ids',
    fromMap: Customer.fromMap,
    toMap: (c) => c.toMap(),
    idOf: (c) => c.id,
    versionOf: (c) => c.updatedAt,
    compare: (a, b) => compareNames(a.name, b.name),
  );

  /// Every customer, sorted by name (case-insensitive).
  Future<List<Customer>> getAllCustomers() => _customers.getAll();

  Future<Customer?> getCustomerById(String id) => _customers.getById(id);

  Future<bool> insertCustomer(Customer customer) =>
      guardBlobWrite('Customer insert', () => _customers.save(customer));

  Future<bool> updateCustomer(Customer customer) =>
      guardBlobWrite('Customer update', () => _customers.update(customer));

  /// Deletes the customer and records a tombstone for other devices.
  Future<bool> deleteCustomer(String id) =>
      guardBlobWrite('Customer delete', () => _customers.delete(id));

  Future<List<String>> getDeletedCustomerIds() => _customers.getDeletedIds();

  /// Returns whether any local customer was actually removed.
  Future<bool> applyDeletedCustomerIds(List<String> ids) =>
      _customers.applyDeletedIds(ids);

  /// Sync import (newest `updatedAt` wins). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<Customer> incoming) =>
      _customers.upsertFromSync(incoming);

  Future<bool> replaceAllCustomers(List<Customer> customers) =>
      _customers.replaceAll(customers);

  /// Drops every customer (tombstones are kept).
  Future<void> clearLocal() => _customers.clearRecords();
}
