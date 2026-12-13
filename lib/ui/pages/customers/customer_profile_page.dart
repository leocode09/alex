import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../helpers/pin_protection.dart';
import '../../../models/customer.dart';
import '../../../models/customer_credit_entry.dart';
import '../../../models/customer_payment_entry.dart';
import '../../../models/sale.dart';
import '../../../providers/customer_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../services/bonus_engine.dart';
import '../../../services/data_sync_triggers.dart';
import '../../../services/pin_service.dart';
import '../../../services/sync_event_bus.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';
import '../../design_system/widgets/app_section_header.dart';
import '../../design_system/widgets/app_stat_tile.dart';
import '../../../providers/receipt_provider.dart';
import '../../../utils/money_format.dart';
import 'widgets/customer_editor_sheet.dart';
import 'widgets/customer_repayment_dialog.dart';

class CustomerProfilePage extends ConsumerWidget {
  final String customerId;

  const CustomerProfilePage({
    super.key,
    required this.customerId,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final customerAsync = ref.watch(customerByIdProvider(customerId));
    final salesAsync = ref.watch(customerSalesProvider(customerId));
    ref.watch(moneyFormatProvider);
    final entriesAsync = ref.watch(creditEntriesForCustomerProvider(customerId));
    final unpaidAsync = ref.watch(customerUnpaidSalesProvider(customerId));
    final amountDueAsync = ref.watch(customerAmountDueProvider(customerId));
    final paymentsAsync = ref.watch(paymentsForCustomerProvider(customerId));
    final extras = context.appExtras;

    return AppPageScaffold(
      title: 'Customer Profile',
      actions: [
        IconButton(
          icon: const Icon(Icons.edit_outlined),
          onPressed: () async {
            final allowed = await PinProtection.requirePinIfNeeded(
              context,
              isRequired: () => PinService().isPinRequired(PinKeys.editCustomer),
              title: 'Edit Customer',
              subtitle: 'Enter PIN to edit customer',
            );
            if (!allowed || !context.mounted) return;
            final customer = customerAsync.asData?.value;
            if (customer == null) return;
            await showCustomerEditorSheet(context,
                ref: ref, existing: customer);
          },
        ),
        IconButton(
          icon: const Icon(Icons.delete_outline),
          onPressed: () async {
            final customer = customerAsync.asData?.value;
            if (customer == null) return;
            final allowed = await PinProtection.requirePinIfNeeded(
              context,
              isRequired: () => PinService().isPinRequired(PinKeys.deleteCustomer),
              title: 'Delete Customer',
              subtitle: 'Enter PIN to delete customer',
            );
            if (!allowed || !context.mounted) return;
            final due =
                await ref.read(customerAmountDueProvider(customer.id).future);
            if (!context.mounted) return;
            final warning = customerDeleteWarning(
              name: customer.name,
              amountDue: due,
              creditBalance: customer.creditBalance,
            );
            final confirmed = await showDialog<bool>(
              context: context,
              builder: (dctx) => AlertDialog(
                title: const Text('Delete customer?'),
                content: Text(warning.message),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(dctx, false),
                      child: const Text('Cancel')),
                  FilledButton(
                      style: warning.hasBalance
                          ? FilledButton.styleFrom(
                              backgroundColor: context.appExtras.danger)
                          : null,
                      onPressed: () => Navigator.pop(dctx, true),
                      child: Text(warning.hasBalance
                          ? 'Delete anyway'
                          : 'Delete')),
                ],
              ),
            );
            if (confirmed != true || !context.mounted) return;
            await ref
                .read(customerRepositoryProvider)
                .deleteCustomer(customer.id);
            SyncEventBus.instance.emit(reason: 'customer_deleted');
            DataSyncTriggers.trigger(reason: 'customer_deleted');
            if (context.mounted) Navigator.of(context).pop();
          },
        ),
        const SizedBox(width: 6),
      ],
      scrollable: true,
      child: customerAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        loading: () => const Padding(
          padding: EdgeInsets.all(AppTokens.space3),
          child: Center(child: CircularProgressIndicator()),
        ),
        error: (e, _) => Padding(
          padding: const EdgeInsets.all(AppTokens.space3),
          child: Text('Error: $e'),
        ),
        data: (customer) {
          if (customer == null) {
            return const Padding(
              padding: EdgeInsets.all(AppTokens.space3),
              child: Text('Customer not found.'),
            );
          }
          final customerSales = salesAsync.asData?.value ?? const <Sale>[];
          final entries = entriesAsync.asData?.value ?? [];
          final payments = paymentsAsync.asData?.value ??
              const <CustomerPaymentEntry>[];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _HeaderPanel(customer: customer),
              const SizedBox(height: AppTokens.space3),
              Row(
                children: [
                  Expanded(
                    child: AppStatTile(
                      label: 'Purchases',
                      value: '${customer.totalPurchases}',
                      icon: Icons.receipt_long_outlined,
                    ),
                  ),
                  const SizedBox(width: AppTokens.space2),
                  Expanded(
                    child: AppStatTile(
                      label: 'Total spent',
                      value: formatMoney(customer.totalSpent),
                      icon: Icons.attach_money_outlined,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppTokens.space4),
              const AppSectionHeader(title: 'Credit & Bonus'),
              AppPanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _KvRow(
                      label: 'Current balance',
                      value: formatMoney(customer.creditBalance),
                      valueColor: customer.creditBalance > 0
                          ? extras.success
                          : null,
                      valueBold: true,
                    ),
                    const SizedBox(height: 6),
                    _KvRow(
                      label: 'Bonuses earned',
                      value:
                          formatMoney(customer.totalBonusEarned),
                    ),
                    const SizedBox(height: 6),
                    _KvRow(
                      label: 'Credit redeemed',
                      value:
                          formatMoney(customer.totalCreditRedeemed),
                    ),
                    const SizedBox(height: AppTokens.space2),
                    OutlinedButton.icon(
                      onPressed: () => _showAdjustDialog(context, ref, customer),
                      icon: const Icon(Icons.tune),
                      label: const Text('Manual adjustment'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppTokens.space4),
              const AppSectionHeader(title: 'Amount Due'),
              _AmountDuePanel(
                customer: customer,
                amountDue: amountDueAsync.asData?.value ?? 0,
                unpaid: unpaidAsync.asData?.value ?? const [],
                onRecordPayment: () async {
                  final allowed = await PinProtection.requirePinIfNeeded(
                    context,
                    isRequired: () =>
                        PinService().isPinRequired(PinKeys.editCustomer),
                    title: 'Record Payment',
                    subtitle: 'Enter PIN to record customer payment',
                  );
                  if (!allowed || !context.mounted) return;
                  await showCustomerRepaymentDialog(
                    context,
                    ref: ref,
                    customer: customer,
                    defaultAmount: amountDueAsync.asData?.value ?? 0,
                  );
                },
              ),
              const SizedBox(height: AppTokens.space4),
              const AppSectionHeader(title: 'Payments'),
              AppPanel(
                child: payments.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(AppTokens.space2),
                        child: Text('No payments recorded yet.',
                            style: TextStyle(color: extras.muted)),
                      )
                    : Column(
                        children: payments
                            .take(20)
                            .map((p) => _PaymentRow(payment: p))
                            .toList(),
                      ),
              ),
              const SizedBox(height: AppTokens.space4),
              const AppSectionHeader(title: 'Spending History'),
              AppPanel(
                child: customerSales.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(AppTokens.space2),
                        child: Text('No purchases yet.',
                            style: TextStyle(color: extras.muted)),
                      )
                    : Column(
                        children: customerSales
                            .take(20)
                            .map((s) => _SaleRow(sale: s))
                            .toList(),
                      ),
              ),
              const SizedBox(height: AppTokens.space4),
              const AppSectionHeader(title: 'Credit History'),
              AppPanel(
                child: entries.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(AppTokens.space2),
                        child: Text('No credit activity yet.',
                            style: TextStyle(color: extras.muted)),
                      )
                    : Column(
                        children: entries
                            .take(30)
                            .map((e) => _CreditRow(entry: e))
                            .toList(),
                      ),
              ),
              if ((customer.address ?? '').isNotEmpty ||
                  (customer.notes ?? '').isNotEmpty) ...[
                const SizedBox(height: AppTokens.space4),
                const AppSectionHeader(title: 'Details'),
                AppPanel(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if ((customer.address ?? '').isNotEmpty) ...[
                        Text('Address',
                            style: TextStyle(
                                color: extras.muted, fontSize: 12)),
                        Text(customer.address!),
                        const SizedBox(height: 8),
                      ],
                      if ((customer.notes ?? '').isNotEmpty) ...[
                        Text('Notes',
                            style: TextStyle(
                                color: extras.muted, fontSize: 12)),
                        Text(customer.notes!),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: AppTokens.space4),
            ],
          );
        },
      ),
    );
  }

  Future<void> _showAdjustDialog(
    BuildContext context,
    WidgetRef ref,
    Customer customer,
  ) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editCustomer),
      title: 'Adjust Credit',
      subtitle: 'Enter PIN to adjust customer credit',
    );
    if (!allowed || !context.mounted) return;
    final adjustment = await showDialog<_Adjustment>(
      context: context,
      builder: (_) => _CreditAdjustDialog(balance: customer.creditBalance),
    );
    if (adjustment == null) return;
    await BonusEngine().recordManualAdjustment(
      customerId: customer.id,
      amount: adjustment.amount,
      reason: adjustment.reason,
    );
    SyncEventBus.instance.emit(reason: 'customer_credit_adjusted');
    DataSyncTriggers.trigger(reason: 'customer_credit_adjusted');
  }
}

class _HeaderPanel extends StatelessWidget {
  final Customer customer;
  const _HeaderPanel({required this.customer});

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return AppPanel(
      emphasized: true,
      child: Row(
        children: [
          CircleAvatar(
            radius: 28,
            backgroundColor: context.appExtras.panelAlt,
            child: Text(
              customer.name.isEmpty
                  ? '?'
                  : customer.name.substring(0, 1).toUpperCase(),
              style: TextStyle(
                fontSize: 22,
                color: Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: AppTokens.space2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(customer.name,
                    style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 4),
                if ((customer.phone ?? '').isNotEmpty)
                  Text(customer.phone!,
                      style: TextStyle(color: extras.muted)),
                if ((customer.email ?? '').isNotEmpty)
                  Text(customer.email!,
                      style: TextStyle(color: extras.muted)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _KvRow extends StatelessWidget {
  final String label;
  final String value;
  final Color? valueColor;
  final bool valueBold;
  const _KvRow({
    required this.label,
    required this.value,
    this.valueColor,
    this.valueBold = false,
  });

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label, style: TextStyle(color: extras.muted)),
        Text(
          value,
          style: TextStyle(
            fontWeight: valueBold ? FontWeight.w700 : FontWeight.w500,
            color: valueColor,
          ),
        ),
      ],
    );
  }
}

class _SaleRow extends StatelessWidget {
  final Sale sale;
  const _SaleRow({required this.sale});

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final d = sale.createdAt;
    final date =
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final time =
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    final hasDue = sale.amountDue > 0.000001;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(formatMoney(sale.total),
              style: const TextStyle(fontWeight: FontWeight.w700)),
          if (hasDue) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: extras.danger.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(AppTokens.radiusS),
                border:
                    Border.all(color: extras.danger.withValues(alpha: 0.4)),
              ),
              child: Text(
                'DUE ${formatMoney(sale.amountDue)}',
                style: TextStyle(
                  color: extras.danger,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ],
      ),
      subtitle: Text(
        '${sale.items.length} items - ${sale.paymentMethod}'
        '${sale.bonusEarned > 0 ? ' - +${formatMoney(sale.bonusEarned)} bonus' : ''}'
        '${sale.creditApplied > 0 ? ' - -${formatMoney(sale.creditApplied)} credit' : ''}',
        style: TextStyle(color: extras.muted, fontSize: 12),
      ),
      trailing: Text('$date\n$time',
          textAlign: TextAlign.right,
          style: TextStyle(color: extras.muted, fontSize: 12)),
    );
  }
}

class _AmountDuePanel extends StatelessWidget {
  final Customer customer;
  final double amountDue;
  final List<Sale> unpaid;
  final VoidCallback onRecordPayment;

  const _AmountDuePanel({
    required this.customer,
    required this.amountDue,
    required this.unpaid,
    required this.onRecordPayment,
  });

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final hasDue = amountDue > 0.000001;
    return AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('Outstanding', style: TextStyle(color: extras.muted)),
              Text(
                formatMoney(amountDue),
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: hasDue ? extras.danger : null,
                  fontSize: 18,
                ),
              ),
            ],
          ),
          if (unpaid.isNotEmpty) ...[
            const SizedBox(height: AppTokens.space2),
            ...unpaid.take(5).map((s) => _UnpaidSaleRow(sale: s)),
            if (unpaid.length > 5)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '+${unpaid.length - 5} more unpaid',
                  style: TextStyle(color: extras.muted, fontSize: 12),
                ),
              ),
          ] else ...[
            const SizedBox(height: AppTokens.space1),
            Text(
              'No unpaid sales.',
              style: TextStyle(color: extras.muted, fontSize: 12),
            ),
          ],
          const SizedBox(height: AppTokens.space2),
          FilledButton.icon(
            onPressed: hasDue ? onRecordPayment : null,
            icon: const Icon(Icons.payments_outlined),
            label: const Text('Record payment'),
          ),
        ],
      ),
    );
  }
}

class _UnpaidSaleRow extends StatelessWidget {
  final Sale sale;
  const _UnpaidSaleRow({required this.sale});

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final d = sale.createdAt;
    final date =
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${formatMoney(sale.total)} \u00B7 ${sale.paymentMethod}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                Text(
                  '$date \u00B7 paid ${formatMoney(sale.amountPaid)}',
                  style: TextStyle(color: extras.muted, fontSize: 12),
                ),
              ],
            ),
          ),
          Text(
            'Due ${formatMoney(sale.amountDue)}',
            style: TextStyle(
              color: extras.danger,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

/// One recorded repayment: when, how much, and how many receipts it
/// settled (plus any overpayment kept as store credit).
class _PaymentRow extends StatelessWidget {
  final CustomerPaymentEntry payment;
  const _PaymentRow({required this.payment});

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final d = payment.createdAt;
    final date =
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final time =
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    final receipts = payment.allocations.length;
    final parts = <String>[
      if (receipts > 0) '$receipts receipt${receipts == 1 ? '' : 's'}',
      if (payment.creditedAmount > 0.000001)
        '${formatMoney(payment.creditedAmount)} kept as credit',
      if ((payment.note ?? '').isNotEmpty) payment.note!,
    ];
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: Icon(Icons.payments_outlined, color: extras.success, size: 20),
      title: Text(formatMoney(payment.collected)),
      subtitle: parts.isEmpty
          ? null
          : Text(parts.join(' · '),
              style: TextStyle(color: extras.muted, fontSize: 12)),
      trailing: Text('$date\n$time',
          textAlign: TextAlign.right,
          style: TextStyle(color: extras.muted, fontSize: 12)),
    );
  }
}

class _CreditRow extends StatelessWidget {
  final CustomerCreditEntry entry;
  const _CreditRow({required this.entry});

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final isCredit = entry.amount >= 0;
    final icon = switch (entry.type) {
      CustomerCreditEntryType.bonus => Icons.star_border,
      CustomerCreditEntryType.redeem => Icons.shopping_bag_outlined,
      CustomerCreditEntryType.manualAdjustment => Icons.tune,
    };
    // Receipt edits and deletes write positive redeem lines (credit given
    // back) and negative bonus lines (bonus taken back).
    final label = switch (entry.type) {
      CustomerCreditEntryType.bonus =>
        isCredit ? 'Bonus earned' : 'Bonus taken back',
      CustomerCreditEntryType.redeem =>
        isCredit ? 'Credit returned' : 'Credit redeemed',
      CustomerCreditEntryType.manualAdjustment => 'Manual adjustment',
    };
    final d = entry.createdAt;
    final date =
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: Icon(icon,
          color: isCredit ? extras.success : extras.danger, size: 20),
      title: Text(label),
      subtitle: Text(
        entry.reason ?? (entry.saleId != null ? 'Sale ${entry.saleId}' : ''),
        style: TextStyle(color: extras.muted, fontSize: 12),
      ),
      trailing: Text(
        '${isCredit ? '+' : '-'}${formatMoney(entry.amount.abs())}\n$date',
        textAlign: TextAlign.right,
        style: TextStyle(
          color: isCredit ? extras.success : extras.danger,
          fontWeight: FontWeight.w700,
          fontSize: 12,
        ),
      ),
    );
  }
}

/// What deleting a customer leaves behind, for the confirmation dialog.
@visibleForTesting
({String message, bool hasBalance}) customerDeleteWarning({
  required String name,
  required double amountDue,
  required double creditBalance,
}) {
  final parts = <String>[
    if (amountDue > 0.000001) '${formatMoney(amountDue)} still due',
    if (creditBalance > 0.000001) '${formatMoney(creditBalance)} store credit',
  ];
  if (parts.isEmpty) {
    return (
      message: 'Remove $name? Past receipts are kept.',
      hasBalance: false,
    );
  }
  return (
    message: '$name has ${parts.join(' and ')}. Deleting removes them from '
        'customer totals and the amount due list, and the credit can no '
        'longer be used. Past receipts are kept. Settle the balance first '
        'if you can.',
    hasBalance: true,
  );
}

class _Adjustment {
  const _Adjustment(this.amount, this.reason);
  final double amount;
  final String? reason;
}

/// Adds or removes store credit by hand. A deduction cannot take the
/// balance below zero.
class _CreditAdjustDialog extends StatefulWidget {
  const _CreditAdjustDialog({required this.balance});

  final double balance;

  @override
  State<_CreditAdjustDialog> createState() => _CreditAdjustDialogState();
}

class _CreditAdjustDialogState extends State<_CreditAdjustDialog> {
  final _amount = TextEditingController();
  final _reason = TextEditingController();
  bool _deduct = false;
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    _reason.dispose();
    super.dispose();
  }

  void _submit() {
    final v = double.tryParse(_amount.text.trim().replaceAll(',', ''));
    if (v == null || v <= 0) {
      setState(() => _error = 'Enter an amount greater than zero');
      return;
    }
    if (_deduct && v > widget.balance + 0.000001) {
      setState(() => _error =
          'Only ${formatMoney(widget.balance)} of credit is left to remove');
      return;
    }
    final reason = _reason.text.trim();
    Navigator.pop(
      context,
      _Adjustment(_deduct ? -v : v, reason.isEmpty ? null : reason),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Adjust store credit'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Current credit: ${formatMoney(widget.balance)}'),
          const SizedBox(height: AppTokens.space2),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('Add')),
              ButtonSegment(value: true, label: Text('Remove')),
            ],
            selected: {_deduct},
            onSelectionChanged: (v) => setState(() {
              _deduct = v.first;
              _error = null;
            }),
          ),
          const SizedBox(height: AppTokens.space2),
          TextField(
            controller: _amount,
            autofocus: true,
            keyboardType:
                const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: 'Amount',
              errorText: _error,
            ),
            onChanged: (_) => setState(() => _error = null),
          ),
          const SizedBox(height: AppTokens.space2),
          TextField(
            controller: _reason,
            decoration: const InputDecoration(labelText: 'Reason (optional)'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Apply')),
      ],
    );
  }
}
