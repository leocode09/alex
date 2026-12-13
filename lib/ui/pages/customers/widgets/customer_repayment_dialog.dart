import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../helpers/license_gate.dart';
import '../../../../models/customer.dart';
import '../../../../models/license_policy.dart';
import '../../../../models/sale.dart';
import '../../../../providers/printer_provider.dart';
import '../../../../providers/receipt_provider.dart';
import '../../../../providers/sale_provider.dart';
import '../../../../repositories/sale_repository.dart';
import '../../../../services/receipt_print_service.dart';
import '../../../../services/sale_ledger_service.dart';
import '../../../../utils/money_format.dart';
import '../../../design_system/app_theme_extensions.dart';
import '../../../design_system/app_tokens.dart';

/// Reprints each receipt whose paid / amount-due figures changed after a
/// repayment. Skipped when printing is disabled by the license. Errors on
/// one receipt (printer offline, paper out) do not stop the others.
Future<void> reprintRepaidReceipts(
  WidgetRef ref,
  List<Sale> updatedSales,
) async {
  if (updatedSales.isEmpty) return;
  if (!LicenseGate.isAllowed(FeatureKey.printing)) return;
  final printerService = ref.read(printerServiceProvider);
  final receiptSettings = ref.read(receiptSettingsProvider);
  final receiptPrintService = ReceiptPrintService();
  for (final sale in updatedSales) {
    try {
      await receiptPrintService.printSale(
          printerService, sale, receiptSettings);
    } catch (_) {
      // One failed printout must not block the rest of the batch.
    }
  }
}

/// "Record payment": applies the amount oldest-first across the
/// customer's unpaid sales ([SaleRepository.recordCustomerPayment]), or
/// only to [saleId] when given. Money beyond what is due can be kept as
/// store credit. Sync and reprints run in the background.
Future<void> showCustomerRepaymentDialog(
  BuildContext context, {
  required WidgetRef ref,
  required Customer customer,
  required double defaultAmount,
  String? saleId,
}) async {
  final allUnpaid =
      await ref.read(customerUnpaidSalesProvider(customer.id).future);
  if (!context.mounted) return;
  final unpaid = saleId == null
      ? allUnpaid
      : allUnpaid.where((s) => s.id == saleId).toList();
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (saleId != null && unpaid.isEmpty) {
    // A cloud-archive copy, a receipt deleted here, or one paid off by
    // another phone: a payment would find nothing to settle and land
    // entirely as store credit while the receipt still shows due.
    messenger?.showSnackBar(
      const SnackBar(
          content: Text('This receipt has nothing due on this phone.')),
    );
    return;
  }
  final request = await showDialog<_Repayment>(
    context: context,
    builder: (_) => _RepaymentDialog(
      customer: customer,
      // A single receipt shows what this phone has due on it.
      due: saleId != null ? unpaid.single.amountDue : defaultAmount,
      unpaid: unpaid,
      singleReceipt: saleId != null,
    ),
  );
  if (request == null) return;

  // The payment log entry, the sale rows, overpayment credit, the bonus
  // re-check and the sync trigger all live in the ledger service.
  final RepaymentOutcome outcome;
  try {
    outcome = await SaleLedgerService(
      saleRepository: ref.read(saleRepositoryProvider),
    ).recordRepayment(
      customerId: customer.id,
      amount: request.amount,
      saleId: saleId,
      keepExtraAsCredit: request.keepExtraAsCredit,
    );
  } catch (e) {
    messenger?.showSnackBar(
      SnackBar(content: Text('Payment not recorded: $e')),
    );
    return;
  }
  final result = outcome.payment;
  messenger?.showSnackBar(
    SnackBar(
        content: Text(outcome.warning ?? _summary(result, outcome.credited))),
  );
  // Paper proof of the new paid / amount-due totals, without holding up
  // the confirmation.
  unawaited(reprintRepaidReceipts(ref, result.updatedSales));
}

String _summary(CustomerPaymentResult result, double credited) {
  if (!result.didApplyAnything && credited <= 0) {
    return 'No outstanding balance to apply this payment to.';
  }
  final cleared = result.updatedSales.where((s) => s.isPaidInFull).length;
  final partial = result.updatedSales.length - cleared;
  final parts = <String>[
    if (result.didApplyAnything) 'Applied ${formatMoney(result.totalApplied)}',
    if (cleared > 0) '$cleared cleared',
    if (partial > 0) '$partial partial',
    if (credited > 0) '${formatMoney(credited)} added as store credit',
  ];
  return parts.join(' · ');
}

class _Repayment {
  const _Repayment(this.amount, this.keepExtraAsCredit);
  final double amount;
  final bool keepExtraAsCredit;
}

class _RepaymentDialog extends StatefulWidget {
  const _RepaymentDialog({
    required this.customer,
    required this.due,
    required this.unpaid,
    required this.singleReceipt,
  });

  final Customer customer;
  final double due;
  final List<Sale> unpaid;
  final bool singleReceipt;

  @override
  State<_RepaymentDialog> createState() => _RepaymentDialogState();
}

class _RepaymentDialogState extends State<_RepaymentDialog> {
  late final TextEditingController _amount = TextEditingController(
    text: widget.due > 0
        ? widget.due.toStringAsFixed(MoneyFormat.current.decimalDigits)
        : '',
  );
  bool _keepExtra = true;
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  double? get _typed => double.tryParse(_amount.text.trim().replaceAll(',', ''));

  void _submit() {
    final v = _typed;
    if (v == null || v <= 0) {
      setState(() => _error = 'Enter an amount greater than zero');
      return;
    }
    // Credit is kept only when the box was shown (more than is due was
    // typed) and is ticked.
    Navigator.pop(context, _Repayment(v, v > widget.due && _keepExtra));
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final typed = _typed;
    final extra =
        typed != null && typed > widget.due ? typed - widget.due : 0.0;
    final symbol = MoneyFormat.current.symbol;
    return AlertDialog(
      title: Text('Record payment · ${widget.customer.name}'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Outstanding: ${formatMoney(widget.due)}',
              style: TextStyle(
                color: widget.due > 0 ? extras.danger : extras.muted,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: AppTokens.space3),
            TextField(
              controller: _amount,
              autofocus: true,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Amount received',
                prefixText: '$symbol ',
                errorText: _error,
              ),
              onChanged: (_) => setState(() => _error = null),
              onSubmitted: (_) => _submit(),
            ),
            if (extra > 0.000001)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _keepExtra,
                onChanged: (v) => setState(() => _keepExtra = v ?? false),
                title: Text(
                  'Keep the extra ${formatMoney(extra)} as store credit',
                ),
                subtitle: _keepExtra
                    ? null
                    : Text(
                        'The extra is not recorded anywhere.',
                        style: TextStyle(color: extras.muted),
                      ),
              ),
            if (widget.unpaid.isNotEmpty) ...[
              const SizedBox(height: AppTokens.space3),
              Text(
                widget.singleReceipt
                    ? 'Applies to this receipt:'
                    : 'Clears the oldest first:',
                style: TextStyle(color: extras.muted, fontSize: 12),
              ),
              const SizedBox(height: AppTokens.space1),
              for (final s in widget.unpaid.take(3)) _OutstandingRow(sale: s),
              if (widget.unpaid.length > 3)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '+${widget.unpaid.length - 3} more',
                    style: TextStyle(color: extras.muted, fontSize: 12),
                  ),
                ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Record')),
      ],
    );
  }
}

class _OutstandingRow extends StatelessWidget {
  const _OutstandingRow({required this.sale});

  final Sale sale;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final d = sale.createdAt;
    final date = '${d.year}-${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '$date · ${formatMoney(sale.total)}',
              style: TextStyle(color: extras.muted, fontSize: 12),
            ),
          ),
          Text(
            'Due ${formatMoney(sale.amountDue)}',
            style: TextStyle(
              color: extras.danger,
              fontWeight: FontWeight.w700,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
}
