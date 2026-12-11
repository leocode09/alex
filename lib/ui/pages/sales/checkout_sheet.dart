import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../models/license_policy.dart';
import '../../../models/sale.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/printer_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../services/identity_label.dart';
import '../../../services/pin_service.dart';
import '../../../services/printer_service.dart';
import '../../../services/receipt_print_service.dart';
import '../../../services/sale_ledger_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import 'sales_cart.dart';
import 'sales_cart_view.dart';

/// What the customer pays at checkout for [method] on [total]: nothing
/// for Pay Later (everything is due), the cash handed over when Cash is
/// less than the total (the rest is due), otherwise the total.
double amountPaidUpFront(String method, double total, {double? cash}) {
  if (method == kPaymentPayLater) return 0.0;
  if (method == kPaymentCash && cash != null && cash > 0 && cash < total) {
    return cash;
  }
  return total;
}

const Map<String, IconData> _methodIcons = {
  kPaymentCash: Icons.money,
  kPaymentCard: Icons.credit_card,
  kPaymentMobileMoney: Icons.phone_android,
  kPaymentPayLater: Icons.schedule,
};

/// Opens the checkout sheet for [cart]. [onCompleted] runs after a sale
/// was booked (the cart is already empty then).
Future<void> showCheckoutSheet(
  BuildContext context, {
  required SalesCart cart,
  required VoidCallback onCompleted,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => CheckoutSheet(cart: cart, onCompleted: onCompleted),
  );
}

/// Payment method, store credit, cash received, then Pay: books the sale
/// through [SaleLedgerService] and prints in the background.
class CheckoutSheet extends ConsumerStatefulWidget {
  const CheckoutSheet({
    super.key,
    required this.cart,
    required this.onCompleted,
  });

  final SalesCart cart;
  final VoidCallback onCompleted;

  @override
  ConsumerState<CheckoutSheet> createState() => _CheckoutSheetState();
}

class _CheckoutSheetState extends ConsumerState<CheckoutSheet> {
  final _cashController = TextEditingController();
  final _creditController = TextEditingController();
  String _method = kPaymentCash;

  /// A second tap on Pay must not book the sale (and its stock) twice.
  bool _inFlight = false;

  SalesCart get _cart => widget.cart;

  @override
  void initState() {
    super.initState();
    final credit = _cart.effectiveCredit;
    if (credit > 0) {
      _creditController.text =
          credit.toStringAsFixed(MoneyFormat.current.decimalDigits);
    }
  }

  @override
  void dispose() {
    _cashController.dispose();
    _creditController.dispose();
    super.dispose();
  }

  double? get _cash => double.tryParse(_cashController.text.trim());

  double get _paid => amountPaidUpFront(_method, _cart.total, cash: _cash);

  Future<void> _pay() async {
    if (_inFlight || _cart.isEmpty) return;
    _inFlight = true;
    try {
      await _checkout();
    } finally {
      _inFlight = false;
    }
  }

  Future<void> _checkout() async {
    if (!await LicenseGate.ensure(context, FeatureKey.sales)) return;
    if (!mounted) return;

    if (_cart.effectiveCredit > 0) {
      final allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.applyDiscount),
        title: 'Apply Credit',
        subtitle: 'Enter PIN to apply customer credit',
      );
      if (!allowed || !mounted) return;
    }

    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.createSale),
      title: 'Create Sale',
      subtitle: 'Enter PIN to create a sale',
    );
    if (!allowed || !mounted) return;

    final method = _method;
    final total = _cart.total;
    final paid = amountPaidUpFront(method, total, cash: _cash);
    final customer = _cart.customer;
    if (total - paid > 0.000001 && customer == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(method == kPaymentPayLater
              ? 'Select a customer before using Pay Later.'
              : 'Partial payment requires a selected customer.'),
        ),
      );
      return;
    }

    // Everything needed after the sheet closes is captured now.
    final rootNavigator = Navigator.of(context, rootNavigator: true);
    final sheetNavigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final colors = Theme.of(context).colorScheme;
    final ledger = SaleLedgerService(
      productRepository: ref.read(productRepositoryProvider),
      saleRepository: ref.read(saleRepositoryProvider),
    );
    final printer = ref.read(printerServiceProvider);
    final settings = ref.read(receiptSettingsProvider);

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );

    try {
      double? cashReceived;
      double? change;
      final cash = _cash;
      if (method == kPaymentCash && cash != null && cash > 0) {
        cashReceived = cash;
        if (cash >= total) change = cash - total;
      }

      // Sales are attributed to the one signed-in person identity.
      await IdentityLabel.initialize();
      final sale = Sale(
        id: const Uuid().v4(),
        items: _cart.toSaleItems(),
        total: total,
        paymentMethod: method,
        employeeId: IdentityLabel.current,
        // Only a picked customer: typed text is never a customer id.
        customerId: customer?.id,
        customerNameSnapshot: customer?.name,
        cashReceived: cashReceived,
        change: change,
        creditApplied: _cart.effectiveCredit,
        amountPaid: paid,
        createdAt: DateTime.now(),
      );

      // Stock, the sale row, rollback, the customer's ledger and the sync
      // trigger all live in the ledger service.
      final result = await ledger.commitSale(sale);

      // Printing runs off the spinner path: BLE writes take seconds.
      if (LicenseGate.isAllowed(FeatureKey.printing)) {
        unawaited(_printInBackground(
            printer, result.sale, settings, messenger, colors));
      }

      // Refresh the sources; derived providers follow them.
      ref.invalidate(productsProvider);
      ref.invalidate(salesProvider);
      ref.invalidate(inventoryMovementsProvider);

      _cart.clear();
      rootNavigator.pop(); // spinner
      sheetNavigator.pop(); // this sheet
      widget.onCompleted();

      final warning = result.customerWarning;
      messenger.showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Icon(
                warning == null ? Icons.check_circle : Icons.warning_amber,
                color: warning == null ? null : colors.onError,
              ),
              const SizedBox(width: AppTokens.space2),
              Expanded(
                child: Text(
                  warning ?? 'Payment successful! ${formatMoney(total)}',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style:
                      warning == null ? null : TextStyle(color: colors.onError),
                ),
              ),
            ],
          ),
          backgroundColor: warning == null ? null : colors.error,
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: warning == null ? 3 : 6),
        ),
      );
    } catch (e) {
      rootNavigator.pop(); // spinner
      messenger.showSnackBar(
        SnackBar(
          content: Text('Error: $e', style: TextStyle(color: colors.onError)),
          backgroundColor: colors.error,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// Auto-print: silent when no printer was ever paired; a failure shows a
  /// snackbar but never blocks the sale.
  static Future<void> _printInBackground(
    PrinterService printer,
    Sale sale,
    ReceiptSettings settings,
    ScaffoldMessengerState messenger,
    ColorScheme colors,
  ) async {
    if (!await printer.hasKnownPrinter()) return;
    try {
      await ReceiptPrintService().printSale(printer, sale, settings);
    } catch (e) {
      debugPrint('Auto-print failed: $e');
      messenger.showSnackBar(
        SnackBar(
          content: Text('Print failed: Check printer connection',
              style: TextStyle(color: colors.onError)),
          backgroundColor: colors.error,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(moneyFormatProvider);
    final colors = Theme.of(context).colorScheme;
    final extras = context.appExtras;
    final customer = _cart.customer;
    final money = MoneyFormat.current;

    return ListenableBuilder(
      listenable: _cart,
      builder: (context, _) {
        final total = _cart.total;
        final paid = _paid;
        final due = total - paid;
        return Padding(
          padding: EdgeInsets.only(
            left: AppTokens.space3,
            right: AppTokens.space3,
            bottom:
                MediaQuery.of(context).viewInsets.bottom + AppTokens.space3,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Checkout',
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: AppTokens.space3),
                CartTotals(cart: _cart),
                if (customer != null && customer.creditBalance > 0) ...[
                  const SizedBox(height: AppTokens.space3),
                  _Notice(
                    color: extras.success,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Available credit: '
                          '${formatMoney(customer.creditBalance)}',
                          style: TextStyle(
                              color: extras.success,
                              fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: AppTokens.space2),
                        TextField(
                          controller: _creditController,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          decoration: InputDecoration(
                            labelText: 'Apply credit',
                            prefixText: '${money.symbol} ',
                            isDense: true,
                            suffixIcon: TextButton(
                              onPressed: () {
                                _cart.requestCredit(_cart.maxApplicableCredit);
                                _creditController.text = _cart.effectiveCredit
                                    .toStringAsFixed(money.decimalDigits);
                              },
                              child: const Text('Max'),
                            ),
                          ),
                          onChanged: (v) =>
                              _cart.requestCredit(double.tryParse(v) ?? 0.0),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: AppTokens.space3),
                const Text('Payment Method',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: AppTokens.space2),
                GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: AppTokens.space2,
                  crossAxisSpacing: AppTokens.space2,
                  childAspectRatio: 3.2,
                  children: [
                    for (final m in kPaymentMethods)
                      _MethodChip(
                        label: m,
                        icon: _methodIcons[m] ?? Icons.payments_outlined,
                        selected: _method == m,
                        onTap: () => setState(() => _method = m),
                      ),
                  ],
                ),
                if (_method == kPaymentPayLater) ...[
                  const SizedBox(height: AppTokens.space3),
                  _Notice(
                    color: extras.warning,
                    child: Text(
                      customer == null
                          ? 'Select a customer first: Pay Later books the '
                              'full ${formatMoney(total)} as amount due.'
                          : 'Booking ${formatMoney(total)} as amount due '
                              'for ${customer.name}.',
                      style: TextStyle(color: extras.warning),
                    ),
                  ),
                ],
                if (_method == kPaymentCash) ...[
                  const SizedBox(height: AppTokens.space3),
                  TextField(
                    controller: _cashController,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(
                      labelText: 'Cash Received',
                      prefixText: '${money.symbol} ',
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  if ((_cash ?? 0) > 0) ...[
                    const SizedBox(height: AppTokens.space2),
                    _Notice(
                      color: _cash! >= total ? extras.success : extras.warning,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            _cash! >= total ? 'Change Due' : 'Amount Due',
                            style: TextStyle(
                              color: _cash! >= total
                                  ? extras.success
                                  : extras.warning,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            formatMoney((_cash! - total).abs()),
                            style: TextStyle(
                              color: _cash! >= total
                                  ? extras.success
                                  : extras.warning,
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
                const SizedBox(height: AppTokens.space4),
                FilledButton(
                  onPressed: _pay,
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.primary,
                    foregroundColor: colors.onPrimary,
                    padding:
                        const EdgeInsets.symmetric(vertical: AppTokens.space3),
                  ),
                  child: Text(due > 0.000001
                      ? 'Charge ${formatMoney(paid)} now · '
                          '${formatMoney(due)} due'
                      : 'Pay ${formatMoney(total)}'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(AppTokens.space2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        border: Border.all(
            color: color.withValues(alpha: 0.4), width: AppTokens.border),
      ),
      child: child,
    );
  }
}

class _MethodChip extends StatelessWidget {
  const _MethodChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final extras = context.appExtras;
    final fg = selected ? colors.onPrimary : colors.onSurface;
    return Material(
      color: selected ? colors.primary : extras.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        side: BorderSide(
          color: selected ? colors.primary : extras.border,
          width: AppTokens.border,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 18, color: selected ? fg : extras.muted),
            const SizedBox(width: AppTokens.space1),
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    color: fg, fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
