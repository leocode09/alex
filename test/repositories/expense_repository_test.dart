import 'package:alex/models/expense.dart';
import 'package:alex/repositories/expense_repository.dart';
import 'package:alex/ui/pages/reports/widgets/expense_editor_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late ExpenseRepository repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    repo = ExpenseRepository();
    await repo.replaceAllExpenses(const []);
  });

  test('an edit keeps the id, re-dates it and bumps updatedAt', () async {
    final created = DateTime(2026, 12, 1, 9);
    await repo.insertExpense(Expense(
      id: 'e1',
      title: 'Rent',
      amount: 100,
      note: 'December',
      createdAt: created,
      updatedAt: created,
    ));
    final original = (await repo.getAllExpenses()).single;
    final editedAt = DateTime(2026, 12, 5, 12);
    expect(
      await repo.updateExpense(
        original.copyWith(
          amount: 120,
          note: null,
          createdAt: DateTime(2026, 11, 30, 9),
        ),
        now: editedAt,
      ),
      isTrue,
    );
    final saved = (await repo.getAllExpenses()).single;
    expect(saved.id, 'e1');
    expect(saved.amount, 120);
    expect(saved.note, isNull);
    expect(saved.createdAt, DateTime(2026, 11, 30, 9));
    expect(saved.updatedAt, editedAt);
  });

  test('an older synced copy does not undo a local edit', () async {
    await repo.insertExpense(Expense(
      id: 'e1',
      title: 'Rent',
      amount: 100,
      updatedAt: DateTime(2026, 12, 1),
    ));
    final current = (await repo.getAllExpenses()).single;
    await repo.updateExpense(current.copyWith(amount: 150),
        now: DateTime(2026, 12, 3));
    await repo.upsertFromSync([
      Expense(
          id: 'e1',
          title: 'Rent',
          amount: 100,
          updatedAt: DateTime(2026, 12, 2)),
    ]);
    expect((await repo.getAllExpenses()).single.amount, 150);
  });

  test('copyWith keeps the note unless it is cleared', () {
    final e = Expense(id: 'x', title: 'T', amount: 1, note: 'n');
    expect(e.copyWith(amount: 2).note, 'n');
    expect(e.copyWith(note: null).note, isNull);
  });

  test('amount parsing accepts separators and rejects zero', () {
    expect(parseExpenseAmount(' 1,500.50 '), 1500.5);
    expect(parseExpenseAmount('0'), isNull);
    expect(parseExpenseAmount('-3'), isNull);
    expect(parseExpenseAmount('abc'), isNull);
  });

  test('re-dating keeps the time of day', () {
    expect(
      withExpenseDay(DateTime(2026, 12, 11, 14, 5, 6), DateTime(2026, 12, 2)),
      DateTime(2026, 12, 2, 14, 5, 6),
    );
  });
}
