import '../models/employee.dart';
import 'json_blob_store.dart';

/// Employees. No screen edits them any more, but the records (and their
/// sync keys) are kept and relayed so phones on older versions that still
/// have the screens keep converging.
class EmployeeRepository {
  static final BlobCollection<Employee> _employees = BlobCollection<Employee>(
    key: 'employees',
    deletedKey: 'deleted_employee_ids',
    fromMap: Employee.fromMap,
    toMap: (e) => e.toMap(),
    idOf: (e) => e.id,
    versionOf: (e) => e.updatedAt,
    compare: (a, b) => compareNames(a.name, b.name),
  );

  Future<List<Employee>> getAllEmployees() => _employees.getAll();

  Future<List<String>> getDeletedEmployeeIds() => _employees.getDeletedIds();

  /// Returns whether any local employee was actually removed.
  Future<bool> applyDeletedEmployeeIds(List<String> ids) =>
      _employees.applyDeletedIds(ids);

  /// Sync import (newest `updatedAt` wins). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<Employee> incoming) =>
      _employees.upsertFromSync(incoming);

  Future<bool> replaceAllEmployees(List<Employee> employees) =>
      _employees.replaceAll(employees);

  /// Drops every employee (tombstones are kept).
  Future<void> clearLocal() => _employees.clearRecords();
}
