import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../../../../helpers/pin_protection.dart';
import '../../../../models/expense.dart';
import '../../../../providers/expense_provider.dart';
import '../../../../providers/receipt_provider.dart';
import '../../../../services/data_sync_triggers.dart';
import '../../../../services/pin_service.dart';
import '../../../design_system/app_tokens.dart';

/// Parses a typed amount ("1,500.50" -> 1500.5); null when it is not a
/// positive number.
double? parseExpenseAmount(String raw) {
  final value = double.tryParse(raw.trim().replaceAll(',', ''));
  if (value == null || value.isNaN || value.isInfinite || value <= 0) {
    return null;
  }
  return value;
}

/// The expense date with a picked calendar day: the time of day of
/// [current] is kept, so re-dating does not reorder same-day entries.
DateTime withExpenseDay(DateTime current, DateTime pickedDay) => DateTime(
      pickedDay.year,
      pickedDay.month,
      pickedDay.day,
      current.hour,
      current.minute,
      current.second,
      current.millisecond,
    );

/// Asks the financial-reports PIN (when set) before an expense is changed.
Future<bool> _allowExpenseChange(BuildContext context, String action) {
  return PinProtection.requirePinIfNeeded(
    context,
    isRequired: () => PinService().isPinRequired(PinKeys.viewFinancialReports),
    title: 'Expenses',
    subtitle: 'Enter PIN to $action this expense',
  );
}

/// Opens the add / edit expense sheet. Editing asks for the financial
/// reports PIN first. Shows a confirmation when something was saved.
Future<void> showExpenseEditorSheet(
  BuildContext context, {
  Expense? existing,
}) async {
  if (existing != null && !await _allowExpenseChange(context, 'edit')) {
    return;
  }
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  final saved = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => ExpenseEditorSheet(existing: existing),
  );
  if (saved == null) return;
  messenger.showSnackBar(SnackBar(
    content: Text(saved
        ? (existing == null ? 'Expense added' : 'Expense updated')
        : 'Could not save the expense'),
  ));
}

/// Asks for the PIN (when set), confirms, then deletes [expense] (a
/// tombstone tells the other devices).
Future<void> confirmDeleteExpense(
  BuildContext context,
  WidgetRef ref,
  Expense expense,
) async {
  if (!await _allowExpenseChange(context, 'delete')) return;
  if (!context.mounted) return;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Delete expense'),
      content: Text('Delete "${expense.title}"? This cannot be undone.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  final ok =
      await ref.read(expenseRepositoryProvider).deleteExpense(expense.id);
  if (ok) {
    ref.invalidate(expensesProvider);
    DataSyncTriggers.trigger(reason: 'expense_deleted');
  }
  messenger.showSnackBar(SnackBar(
    content: Text(ok ? 'Expense deleted' : 'Could not delete the expense'),
  ));
}

/// Add or edit one expense: title, amount in the shop currency, date and
/// note. Pops `true` when saved, `false` when the save failed.
class ExpenseEditorSheet extends ConsumerStatefulWidget {
  const ExpenseEditorSheet({super.key, this.existing});

  final Expense? existing;

  @override
  ConsumerState<ExpenseEditorSheet> createState() => _ExpenseEditorSheetState();
}

class _ExpenseEditorSheetState extends ConsumerState<ExpenseEditorSheet> {
  static const Uuid _uuid = Uuid();

  late final TextEditingController _title;
  late final TextEditingController _amount;
  late final TextEditingController _note;
  late DateTime _date;
  bool _saving = false;
  String? _titleError;
  String? _amountError;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _title = TextEditingController(text: e?.title ?? '');
    _amount = TextEditingController(
      text: e == null ? '' : _plainAmount(e.amount),
    );
    _note = TextEditingController(text: e?.note ?? '');
    _date = e?.createdAt ?? DateTime.now();
  }

  static String _plainAmount(double amount) => amount == amount.roundToDouble()
      ? amount.toStringAsFixed(0)
      : amount.toString();

  @override
  void dispose() {
    _title.dispose();
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _date.isAfter(now) ? now : _date,
      firstDate: DateTime(2000, 1, 1),
      lastDate: now,
      helpText: 'Expense date',
    );
    if (picked == null || !mounted) return;
    setState(() => _date = withExpenseDay(_date, picked));
  }

  Future<void> _save() async {
    if (_saving) return;
    final title = _title.text.trim();
    final amount = parseExpenseAmount(_amount.text);
    setState(() {
      _titleError = title.isEmpty ? 'Enter a title' : null;
      _amountError = amount == null ? 'Enter an amount above zero' : null;
    });
    if (title.isEmpty || amount == null) return;

    setState(() => _saving = true);
    final note = _note.text.trim();
    // Captured before the await: the container outlives this sheet.
    final container = ProviderScope.containerOf(context, listen: false);
    final repository = container.read(expenseRepositoryProvider);
    final existing = widget.existing;
    final bool ok;
    if (existing == null) {
      ok = await repository.insertExpense(Expense(
        id: 'exp_${_uuid.v4()}',
        title: title,
        amount: amount,
        note: note.isEmpty ? null : note,
        createdAt: _date,
      ));
    } else {
      ok = await repository.updateExpense(existing.copyWith(
        title: title,
        amount: amount,
        note: note.isEmpty ? null : note,
        createdAt: _date,
      ));
    }
    if (ok) {
      container.invalidate(expensesProvider);
      DataSyncTriggers.trigger(
          reason: existing == null ? 'expense_added' : 'expense_updated');
    }
    if (!mounted) return;
    Navigator.of(context).pop(ok);
  }

  @override
  Widget build(BuildContext context) {
    final money = ref.watch(moneyFormatProvider);
    final isEdit = widget.existing != null;
    // No closing (drag, scrim, back) while a save is running.
    return PopScope(
      canPop: !_saving,
      child: Padding(
        padding: EdgeInsets.only(
          left: AppTokens.space3,
          right: AppTokens.space3,
          top: AppTokens.space2,
          bottom: MediaQuery.of(context).viewInsets.bottom + AppTokens.space3,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                isEdit ? 'Edit expense' : 'Add expense',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: AppTokens.space3),
              TextField(
                controller: _title,
                enabled: !_saving,
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(
                  labelText: 'Title',
                  errorText: _titleError,
                ),
              ),
              const SizedBox(height: AppTokens.space2),
              TextField(
                controller: _amount,
                enabled: !_saving,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: 'Amount',
                  prefixText: money.symbol.isEmpty ? null : '${money.symbol} ',
                  errorText: _amountError,
                ),
              ),
              const SizedBox(height: AppTokens.space2),
              InputDecorator(
                decoration: const InputDecoration(labelText: 'Date'),
                child: InkWell(
                  onTap: _saving ? null : _pickDate,
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(DateFormat('EEE d MMM y').format(_date)),
                      ),
                      const Icon(Icons.calendar_today_outlined, size: 18),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppTokens.space2),
              TextField(
                controller: _note,
                enabled: !_saving,
                maxLines: 2,
                decoration: const InputDecoration(labelText: 'Note (optional)'),
              ),
              const SizedBox(height: AppTokens.space3),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _saving ? null : () => Navigator.pop(context),
                      child: const Text('Cancel'),
                    ),
                  ),
                  const SizedBox(width: AppTokens.space2),
                  Expanded(
                    child: FilledButton(
                      onPressed: _saving ? null : _save,
                      child: _saving
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(isEdit ? 'Save' : 'Add'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
