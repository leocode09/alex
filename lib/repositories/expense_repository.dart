import '../models/expense.dart';
import 'json_blob_store.dart';

/// Shop expenses, newest first.
class ExpenseRepository {
  static final BlobCollection<Expense> _expenses = BlobCollection<Expense>(
    key: 'expenses',
    deletedKey: 'deleted_expense_ids',
    fromMap: Expense.fromMap,
    toMap: (e) => e.toMap(),
    idOf: (e) => e.id,
    versionOf: (e) => e.updatedAt,
    compare: (a, b) => b.createdAt.compareTo(a.createdAt),
  );

  Future<List<Expense>> getAllExpenses() => _expenses.getAll();

  Future<bool> insertExpense(Expense expense) =>
      guardBlobWrite('Expense insert', () => _expenses.save(expense));

  /// Deletes the expense and records a tombstone for other devices.
  Future<bool> deleteExpense(String id) =>
      guardBlobWrite('Expense delete', () => _expenses.delete(id));

  Future<List<String>> getDeletedExpenseIds() => _expenses.getDeletedIds();

  /// Returns whether any local expense was actually removed.
  Future<bool> applyDeletedExpenseIds(List<String> ids) =>
      _expenses.applyDeletedIds(ids);

  /// Sync import (newest `updatedAt` wins). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<Expense> incoming) =>
      _expenses.upsertFromSync(incoming);

  /// Sum of every expense amount.
  Future<double> getTotalExpenses() async {
    final expenses = await _expenses.getAll();
    return expenses.fold<double>(0.0, (sum, e) => sum + e.amount);
  }

  Future<bool> replaceAllExpenses(List<Expense> expenses) =>
      _expenses.replaceAll(expenses);

  /// Drops every expense (tombstones are kept).
  Future<void> clearLocal() => _expenses.clearRecords();
}
