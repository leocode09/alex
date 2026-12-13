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

  /// Saves an edited expense with a fresh `updatedAt`, so the edit wins
  /// the newest-`updatedAt` merge on every other device.
  Future<bool> updateExpense(Expense expense, {DateTime? now}) =>
      guardBlobWrite(
        'Expense update',
        () => _expenses.save(expense.copyWith(updatedAt: now ?? DateTime.now())),
      );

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

  Future<bool> replaceAllExpenses(List<Expense> expenses) =>
      _expenses.replaceAll(expenses);

  /// Drops every expense (tombstones are kept).
  Future<void> clearLocal() => _expenses.clearRecords();
}
