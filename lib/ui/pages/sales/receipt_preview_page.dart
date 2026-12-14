import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';

import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../models/customer.dart';
import '../../../models/license_policy.dart';
import '../../../models/product.dart';
import '../../../models/sale.dart';
import '../../../providers/customer_provider.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/printer_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../services/bonus_rule_service.dart';
import '../../../services/pin_service.dart';
import '../../../services/product_popularity.dart';
import '../../../services/receipt_document.dart';
import '../../../services/receipt_print_service.dart';
import '../../../services/sale_ledger_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_panel.dart';
import '../../design_system/widgets/app_search_field.dart';
import '../../widgets/printer_picker_dialog.dart';
import 'catalog_entry.dart';
import 'widgets/customer_picker_sheet.dart';

/// One receipt: a 320 px thermal-paper preview built from the same
/// [ReceiptDocument] the printer and the shared text use, with the profit
/// in a staff-only panel below the paper. Lines can be edited, added and
/// removed, and the receipt deleted, unless [readOnly].
class ReceiptPreviewPage extends ConsumerStatefulWidget {
  final Sale sale;

  /// For sales loaded only from the cloud archive: view and reprint, but
  /// no edit, delete or item changes (those would move stock for a sale
  /// this device does not hold).
  final bool readOnly;

  const ReceiptPreviewPage({
    super.key,
    required this.sale,
    this.readOnly = false,
  });

  @override
  ConsumerState<ReceiptPreviewPage> createState() => _ReceiptPreviewPageState();
}

class _ReceiptPreviewPageState extends ConsumerState<ReceiptPreviewPage> {
  late Sale _sale;

  static const TextStyle _mono = TextStyle(
    fontFamily: AppTokens.fontMono,
    fontSize: 12,
    height: 1.35,
    color: AppTokens.ink,
  );

  @override
  void initState() {
    super.initState();
    _sale = widget.sale;
  }

  Customer? _customer() {
    final id = _sale.customerId;
    if (id == null) return null;
    return ref.watch(customerByIdProvider(id)).asData?.value;
  }

  ReceiptDocument _document(ReceiptSettings settings, {Customer? customer}) {
    return ReceiptDocument.build(
      _sale,
      settings,
      customer: customer,
      bonusRuleEnabled: ref.read(bonusRuleProvider).enabled,
      fallbackShopName: accountShopName(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(receiptSettingsProvider);
    ref.watch(bonusRuleProvider);
    ref.watch(moneyFormatProvider);
    final colors = Theme.of(context).colorScheme;
    final document = _document(settings, customer: _customer());

    return Scaffold(
      appBar: AppBar(
        title: const Text('Receipt'),
        actions: [
          if (!widget.readOnly) ...[
            IconButton(
              icon: Icon(Icons.delete_outline, color: colors.error),
              tooltip: 'Delete Receipt',
              onPressed: () => _deleteReceipt(context),
            ),
            IconButton(
              icon: const Icon(Icons.edit),
              tooltip: 'Edit Sale Details',
              onPressed: () => _showEditSaleDialog(context),
            ),
          ],
          IconButton(
            icon: const Icon(Icons.print),
            tooltip: 'Print',
            onPressed: () => _printReceipt(settings),
          ),
        ],
      ),
      backgroundColor: colors.surfaceContainerLow,
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(
                  vertical: AppTokens.space4, horizontal: AppTokens.space3),
              child: Center(
                child: Column(
                  children: [
                    if (widget.readOnly)
                      SizedBox(
                        width: 320,
                        child: Padding(
                          padding:
                              const EdgeInsets.only(bottom: AppTokens.space2),
                          child: Text(
                            'From the cloud archive: view and reprint only.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: context.appExtras.muted),
                          ),
                        ),
                      ),
                    _paper(context, document),
                    _ProfitPanel(sale: _sale),
                  ],
                ),
              ),
            ),
          ),
          Container(
            color: colors.surface,
            padding: const EdgeInsets.symmetric(
                vertical: AppTokens.space2, horizontal: AppTokens.space3),
            child: SafeArea(
              top: false,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  TextButton.icon(
                    onPressed: () => _printReceipt(settings),
                    icon: const Icon(Icons.print),
                    label: const Text('Print'),
                  ),
                  TextButton.icon(
                    onPressed: () => _shareReceipt(document, settings),
                    icon: const Icon(Icons.share_outlined),
                    label: const Text('Share'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ======================= PAPER =======================

  Widget _paper(BuildContext context, ReceiptDocument document) {
    return Container(
      width: 320,
      padding: const EdgeInsets.fromLTRB(20, 22, 20, 22),
      decoration: BoxDecoration(
        // Paper on purpose, in both themes: it previews thermal paper.
        color: AppTokens.paper,
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
          width: AppTokens.border,
        ),
      ),
      child: DefaultTextStyle(
        style: _mono,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final line in document.header) _line(line),
            const _DashedDivider(),
            for (final item in document.items) _itemRow(context, item),
            if (!widget.readOnly)
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 2),
                child: OutlinedButton.icon(
                  onPressed: () => _showAddItemDialog(context),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Add Item'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTokens.ink,
                    side: const BorderSide(
                        color: AppTokens.line, width: AppTokens.border),
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    minimumSize: const Size(double.infinity, 32),
                    textStyle: _mono.copyWith(fontWeight: FontWeight.w600),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppTokens.radiusS),
                    ),
                  ),
                ),
              ),
            const _DashedDivider(),
            for (final line in document.footer) _line(line),
          ],
        ),
      ),
    );
  }

  Widget _line(ReceiptLine line) {
    switch (line) {
      case ReceiptTitle(:final text):
        return Text(
          text,
          textAlign: TextAlign.center,
          style: _mono.copyWith(
              fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: 1.2),
        );
      case ReceiptCentered(:final text, :final bold):
        return Padding(
          padding: EdgeInsets.only(top: bold ? 2 : 0),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: bold
                ? _mono.copyWith(
                    fontWeight: FontWeight.w700, letterSpacing: 0.6)
                : null,
          ),
        );
      case ReceiptText(:final text, :final indent, :final muted):
        return Padding(
          padding: EdgeInsets.only(left: 12.0 * indent),
          child: Text(
            text,
            style: muted
                ? _mono.copyWith(fontSize: 11, color: AppTokens.mutedText)
                : null,
          ),
        );
      case ReceiptMeta(:final date, :final reference):
        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(date),
            Text(reference, style: _mono.copyWith(fontWeight: FontWeight.w600)),
          ],
        );
      case ReceiptPair(:final label, :final value, :final emphasis):
        final style = switch (emphasis) {
          ReceiptEmphasis.normal => _mono,
          ReceiptEmphasis.bold => _mono.copyWith(fontWeight: FontWeight.w700),
          ReceiptEmphasis.total => _mono.copyWith(
              fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: 0.8),
          ReceiptEmphasis.alert => _mono.copyWith(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AppTokens.danger),
        };
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(child: Text(label, style: style)),
              Text(value, style: style),
            ],
          ),
        );
      case ReceiptItemLine():
        return const SizedBox.shrink();
      case ReceiptDivider():
        return const _DashedDivider();
    }
  }

  Widget _itemRow(BuildContext context, ReceiptItemLine line) {
    final bold = _mono.copyWith(fontWeight: FontWeight.w600);
    final amount = Text(line.amount,
        style: _mono.copyWith(fontWeight: FontWeight.w700));
    return InkWell(
      onTap: widget.readOnly
          ? null
          : () => _editItem(context, line.index, _sale.items[line.index]),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: line.singleLine
                  ? Row(
                      children: [
                        Expanded(child: Text(line.name, style: bold)),
                        amount,
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(line.name, style: bold),
                        Padding(
                          padding: const EdgeInsets.only(left: 12, top: 1),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(line.detail!,
                                  style: _mono.copyWith(
                                      color: AppTokens.mutedText)),
                              amount,
                            ],
                          ),
                        ),
                      ],
                    ),
            ),
            if (!widget.readOnly)
              SizedBox(
                width: 24,
                child: IconButton(
                  icon: const Icon(Icons.close,
                      size: 14, color: AppTokens.mutedText),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Remove item',
                  onPressed: () => _removeItem(context, line.index),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ======================= EDITS =======================

  /// Cloud-archive receipts are never changed here (the ledger service
  /// also refuses receipts this phone does not hold).
  bool _refuseReadOnly() {
    if (!widget.readOnly) return false;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
          content: Text('This receipt is from the cloud archive: view only.')),
    );
    return true;
  }

  Future<bool> _editPin(String subtitle) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editReceipt),
      title: 'Edit Receipt',
      subtitle: subtitle,
    );
    return allowed && mounted;
  }

  Future<void> _editItem(BuildContext context, int index, SaleItem item) async {
    if (_refuseReadOnly()) return;
    if (!await _editPin('Enter PIN to edit receipt items')) return;

    final quantityController =
        TextEditingController(text: item.quantity.toString());
    final priceController = TextEditingController(
        text: item.price.toStringAsFixed(MoneyFormat.current.decimalDigits));
    final nameController = TextEditingController(text: item.productName);

    if (!context.mounted) return;
    var saving = false;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Edit Item'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(labelText: 'Product Name'),
              ),
              const SizedBox(height: AppTokens.space3),
              TextField(
                controller: quantityController,
                decoration: const InputDecoration(labelText: 'Quantity'),
                keyboardType: TextInputType.number,
              ),
              const SizedBox(height: AppTokens.space3),
              TextField(
                controller: priceController,
                decoration: InputDecoration(
                  labelText: 'Price',
                  prefixText: '${MoneyFormat.current.symbol} ',
                ),
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              // Disabled while saving: a second tap would apply the stock
              // change again.
              onPressed: saving
                  ? null
                  : () async {
                      final quantity = int.tryParse(quantityController.text) ??
                          item.quantity;
                      final price =
                          double.tryParse(priceController.text) ?? item.price;
                      if (quantity <= 0 || price <= 0) {
                        ScaffoldMessenger.of(dialogContext).showSnackBar(
                          const SnackBar(
                              content: Text(
                                  'Quantity and price must be greater than 0')),
                        );
                        return;
                      }
                      final name = nameController.text.trim().isEmpty
                          ? item.productName
                          : nameController.text.trim();
                      final updatedItems = List<SaleItem>.from(_sale.items);
                      updatedItems[index] = SaleItem(
                        productId: item.productId,
                        productName: name,
                        quantity: quantity,
                        price: price,
                        packageId: item.packageId,
                        packageName: item.packageName,
                        unitsPerPackage: item.unitsPerPackage,
                        costPrice: item.costPrice,
                      );
                      setDialogState(() => saving = true);
                      final saved = await _updateSaleItems(updatedItems);
                      if (!dialogContext.mounted) return;
                      if (saved) {
                        Navigator.pop(dialogContext);
                      } else {
                        setDialogState(() => saving = false);
                      }
                    },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    quantityController.dispose();
    priceController.dispose();
    nameController.dispose();
  }

  Future<void> _removeItem(BuildContext context, int index) async {
    if (_refuseReadOnly()) return;
    if (!await _editPin('Enter PIN to remove items')) return;
    if (!context.mounted) return;
    if (_sale.items.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cannot remove the last item')),
      );
      return;
    }
    final remaining = List<SaleItem>.from(_sale.items)..removeAt(index);
    final repaid = await _repaidCreditForEdit(remaining);
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Remove Item'),
        content: Text(
          'Remove ${_sale.items[index].productName} from this receipt?'
          '${repaid > 0 ? ' ${_repaidCreditNotice(repaid)}' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: TextButton.styleFrom(
                foregroundColor: Theme.of(dialogContext).colorScheme.error),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _updateSaleItems(remaining, repaidConfirmed: repaid);
  }

  Future<void> _showAddItemDialog(BuildContext context) async {
    if (_refuseReadOnly()) return;
    if (!await _editPin('Enter PIN to add items')) return;
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _AddItemDialog(
        onItemAdded: (entry, quantity) async {
          final product = entry.product;
          final pkg = entry.isPackage ? entry.package : null;
          final newItem = SaleItem(
            productId: product.id,
            productName: entry.isPackage ? entry.displayName : product.name,
            quantity: quantity,
            price: entry.isPackage ? entry.price : product.price,
            packageId: pkg?.id,
            packageName: pkg?.name,
            unitsPerPackage: pkg?.unitsPerPackage,
            costPrice: pkg?.packageCostPrice != null
                ? pkg!.packageCostPrice! / pkg.unitsPerPackage
                : product.costPrice,
          );
          return _updateSaleItems(
              List<SaleItem>.from(_sale.items)..add(newItem));
        },
      ),
    );
  }

  SaleLedgerService _ledger() => SaleLedgerService(
        productRepository: ref.read(productRepositoryProvider),
        saleRepository: ref.read(saleRepositoryProvider),
      );

  /// Repaid money saving [items] would keep as store credit (zero when
  /// it cannot be worked out: the save itself still decides).
  Future<double> _repaidCreditForEdit(List<SaleItem> items) async {
    if (_sale.customerId == null) return 0;
    try {
      return await _ledger().repaidCreditForEdit(_sale, items);
    } catch (_) {
      return 0;
    }
  }

  String _repaidCreditNotice(double amount) {
    final who = _sale.customerNameSnapshot?.trim();
    final customer = who == null || who.isEmpty ? 'the customer' : who;
    return 'The ${formatMoney(amount)} already repaid that the receipt no '
        'longer needs will be kept as store credit for $customer.';
  }

  /// Asks before an edit keeps repaid money as store credit. True to go
  /// ahead.
  Future<bool> _confirmRepaidCredit(double amount) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Keep as store credit'),
        content: Text(_repaidCreditNotice(amount)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  bool _itemsSaving = false;

  /// Saves new lines through the ledger service (stock, rollback, the
  /// customer's credit and bonus, sync). When the smaller receipt frees
  /// repaid money (kept as store credit), the cashier confirms first,
  /// unless the figure was already shown ([repaidConfirmed]). One save at
  /// a time: a second tap while saving is ignored. True when saved.
  Future<bool> _updateSaleItems(
    List<SaleItem> updatedItems, {
    double? repaidConfirmed,
  }) async {
    if (_refuseReadOnly() || _itemsSaving) return false;
    _itemsSaving = true;
    try {
      return await _saveItems(updatedItems, repaidConfirmed);
    } finally {
      _itemsSaving = false;
    }
  }

  Future<bool> _saveItems(
    List<SaleItem> updatedItems,
    double? repaidConfirmed,
  ) async {
    final repaid = await _repaidCreditForEdit(updatedItems);
    if (!mounted) return false;
    if (repaid > 0.000001 &&
        (repaidConfirmed == null || repaidConfirmed + 0.000001 < repaid) &&
        !await _confirmRepaidCredit(repaid)) {
      return false;
    }
    final SaleWriteResult result;
    try {
      result = await _ledger().updateSaleItems(_sale, updatedItems);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e')),
        );
      }
      return false;
    }

    // Refresh the sources; derived providers follow them.
    ref.invalidate(productsProvider);
    ref.invalidate(salesProvider);
    ref.invalidate(inventoryMovementsProvider);

    if (mounted) {
      setState(() => _sale = result.sale);
      final kept = result.repaidKeptAsCredit;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(result.customerWarning ??
              (kept > 0
                  ? 'Items updated. ${formatMoney(kept)} kept as store credit.'
                  : 'Items updated successfully')),
        ),
      );
    }
    return true;
  }

  /// Shares the receipt as plain text (WhatsApp, SMS, email…). The same
  /// document as the paper, so never cost or profit.
  Future<void> _shareReceipt(
      ReceiptDocument document, ReceiptSettings settings) async {
    final text = document.toPlainText();
    if (kIsWeb ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux) {
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Receipt copied')),
      );
      return;
    }
    final shop = settings.headerName(accountShopName());
    await Share.share(
      text,
      subject: shop.isEmpty ? 'Receipt' : 'Receipt from $shop',
    );
  }

  Future<void> _deleteReceipt(BuildContext context) async {
    if (_refuseReadOnly()) return;
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.deleteReceipt),
      title: 'Delete Receipt',
      subtitle: 'Enter PIN to delete this receipt',
    );
    if (!allowed || !context.mounted) return;

    final hasCustomer = _sale.customerId != null;
    var repaid = 0.0;
    if (hasCustomer) {
      try {
        repaid = await _ledger().repaidCreditForDelete(_sale);
      } catch (_) {
        repaid = 0;
      }
      if (!context.mounted) return;
    }
    final shouldDelete = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete Receipt'),
        content: Text(
          'Delete this receipt? Its items go back into stock'
          '${hasCustomer ? ', any store credit it used goes back to the '
              'customer, and any bonus it earned is taken back' : ''}. '
          '${repaid > 0.000001 ? 'The ${formatMoney(repaid)} the customer '
              'already repaid on it will be kept as their store credit. ' : ''}'
          'This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(dialogContext).colorScheme.error,
            ),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (shouldDelete != true || !context.mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final SaleDeleteResult result;
    try {
      // Restock, the delete + tombstone, rollback, the customer reversal
      // and the sync trigger all live in the ledger service.
      result = await _ledger().deleteSale(_sale);
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Error deleting receipt: $e')),
      );
      return;
    }

    ref.invalidate(productsProvider);
    ref.invalidate(salesProvider);
    ref.invalidate(inventoryMovementsProvider);
    if (!mounted) return;

    navigator.pop();
    final missing = result.missingProducts;
    final kept = result.repaidKeptAsCredit;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          result.customerWarning ??
              [
                missing > 0
                    ? 'Receipt deleted. $missing removed product(s) were not restocked.'
                    : 'Receipt deleted successfully.',
                if (kept > 0) '${formatMoney(kept)} kept as store credit.',
              ].join(' '),
        ),
      ),
    );
  }

  Future<void> _showEditSaleDialog(BuildContext context) async {
    if (_refuseReadOnly()) return;
    if (!await _editPin('Enter PIN to edit receipt details')) return;
    final ledger = _ledger();
    final original = _sale;
    // Moving a receipt that used credit, still has money due or earned a
    // bonus to another customer would leave their balances wrong, so it
    // stays put.
    final customerLocked = !await ledger.canChangeCustomer(original);
    if (!context.mounted) return;
    String? customerId = original.customerId;
    String? customerName = original.customerNameSnapshot;
    String paymentMethod = original.paymentMethod;
    DateTime selectedDate = original.createdAt;
    TimeOfDay selectedTime = TimeOfDay.fromDateTime(original.createdAt);

    final updated = await showDialog<Sale>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final methods = original.switchablePaymentMethods();
          if (!methods.contains(paymentMethod)) {
            paymentMethod = original.paymentMethod;
          }
          final methodLocked = methods.length == 1;
          return AlertDialog(
            title: const Text('Edit Sale Details'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Customer'),
                    subtitle: Text(customerLocked
                        ? '${customerName ?? 'None'} (has credit, bonus or '
                            'amount due)'
                        : (customerName ?? 'None')),
                    trailing: customerLocked
                        ? null
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (customerId != null)
                                IconButton(
                                  tooltip: 'Clear customer',
                                  icon: const Icon(Icons.clear),
                                  onPressed: () => setDialogState(() {
                                    customerId = null;
                                    customerName = null;
                                  }),
                                ),
                              const Icon(Icons.chevron_right),
                            ],
                          ),
                    onTap: customerLocked
                        ? null
                        : () async {
                            final picked =
                                await showCustomerPickerSheet(dialogContext);
                            if (picked != null) {
                              setDialogState(() {
                                customerId = picked.id;
                                customerName = picked.name;
                              });
                            }
                          },
                  ),
                  const SizedBox(height: AppTokens.space3),
                  DropdownButtonFormField<String>(
                    key: ValueKey('method-${methods.join('|')}-$paymentMethod'),
                    initialValue: paymentMethod,
                    decoration: InputDecoration(
                      labelText: 'Payment Method',
                      helperText: methodLocked && !original.isPaidInFull
                          ? 'Record a payment to settle what is due first.'
                          : null,
                      helperMaxLines: 2,
                    ),
                    items: [
                      for (final m in methods)
                        DropdownMenuItem(value: m, child: Text(m)),
                    ],
                    onChanged: methodLocked
                        ? null
                        : (val) => setDialogState(() => paymentMethod = val!),
                  ),
                  const SizedBox(height: AppTokens.space3),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Date & Time'),
                    subtitle: Text(DateFormat('yyyy-MM-dd HH:mm').format(
                      DateTime(
                        selectedDate.year,
                        selectedDate.month,
                        selectedDate.day,
                        selectedTime.hour,
                        selectedTime.minute,
                      ),
                    )),
                    trailing: const Icon(Icons.calendar_today),
                    onTap: () async {
                      final date = await showDatePicker(
                        context: dialogContext,
                        initialDate: selectedDate,
                        firstDate: DateTime(2000),
                        lastDate: DateTime.now(),
                      );
                      if (date == null || !dialogContext.mounted) return;
                      final time = await showTimePicker(
                        context: dialogContext,
                        initialTime: selectedTime,
                      );
                      if (time != null) {
                        setDialogState(() {
                          selectedDate = date;
                          selectedTime = time;
                        });
                      }
                    },
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () {
                  Navigator.pop(
                    dialogContext,
                    original.withPaymentMethod(paymentMethod).copyWith(
                          customerId: customerId,
                          customerNameSnapshot: customerName,
                          createdAt: DateTime(
                            selectedDate.year,
                            selectedDate.month,
                            selectedDate.day,
                            selectedTime.hour,
                            selectedTime.minute,
                          ),
                        ),
                  );
                },
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
    if (updated == null || !mounted) return;

    final messenger = ScaffoldMessenger.of(this.context);
    final SaleWriteResult result;
    try {
      result = await ledger.updateSaleDetails(original, updated);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Error: $e')));
      return;
    }
    ref.invalidate(salesProvider);
    if (!mounted) return;
    setState(() => _sale = result.sale);
    messenger.showSnackBar(
      SnackBar(
          content: Text(result.customerWarning ?? 'Sale updated successfully')),
    );
  }

  // ======================= PRINT =======================

  Future<void> _printReceipt(ReceiptSettings settings) async {
    if (!await LicenseGate.ensure(context, FeatureKey.printing)) return;
    final printerService = ref.read(printerServiceProvider);
    final receiptPrintService = ReceiptPrintService();

    try {
      // A copy was printed already: reprints always need the PIN.
      if (await receiptPrintService.getPrintCount(_sale.id) >= 1) {
        if (!mounted) return;
        final allowed = await PinProtection.requirePinIfNeeded(
          context,
          isRequired: () async => true,
          title: 'Reprint Receipt',
          subtitle: 'Enter PIN to reprint this receipt',
        );
        if (!allowed || !mounted) return;
      }

      // Numbering happens inside the print job, so a concurrent auto-print
      // cannot also claim the original.
      final number =
          await receiptPrintService.printSale(printerService, _sale, settings);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Printing... (${receiptPrintService.buildPrintLabel(number)})'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Print Error: $e')),
        );
        showDialog<void>(
          context: context,
          builder: (_) => const PrinterDialog(),
        );
      }
    }
  }
}

/// Staff-only profit for the receipt, below the paper (never printed or
/// shared). Hidden when no line has a cost.
class _ProfitPanel extends StatelessWidget {
  const _ProfitPanel({required this.sale});

  final Sale sale;

  @override
  Widget build(BuildContext context) {
    final lines = [
      for (var i = 0; i < sale.items.length; i++)
        if (sale.items[i].profit != null) (i, sale.items[i]),
    ];
    if (lines.isEmpty) return const SizedBox.shrink();
    final extras = context.appExtras;
    final total = lines.fold<double>(0, (sum, l) => sum + l.$2.profit!);
    Color tone(double v) => v >= 0 ? extras.success : extras.danger;

    return Container(
      width: 320,
      margin: const EdgeInsets.only(top: AppTokens.space3),
      child: AppPanel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.lock_outline, size: 16, color: extras.muted),
                const SizedBox(width: AppTokens.space1),
                Expanded(
                  child: Text('Profit (staff only)',
                      style: TextStyle(
                          color: extras.muted, fontWeight: FontWeight.w600)),
                ),
                Text(
                  formatMoney(total),
                  style: TextStyle(
                      color: tone(total), fontWeight: FontWeight.w700),
                ),
              ],
            ),
            if (lines.length > 1) ...[
              const Divider(height: AppTokens.space3),
              for (final (i, item) in lines)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${i + 1}. ${item.productName}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: extras.muted, fontSize: 12),
                        ),
                      ),
                      Text(
                        formatMoney(item.profit!),
                        style: TextStyle(color: tone(item.profit!), fontSize: 12),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _AddItemDialog extends ConsumerStatefulWidget {
  const _AddItemDialog({required this.onItemAdded});

  /// Adds [quantity] of the entry; true when the receipt was saved.
  final Future<bool> Function(CatalogEntry entry, int quantity) onItemAdded;

  @override
  ConsumerState<_AddItemDialog> createState() => _AddItemDialogState();
}

class _AddItemDialogState extends ConsumerState<_AddItemDialog> {
  final TextEditingController _quantityController =
      TextEditingController(text: '1');
  String _searchQuery = '';
  CatalogEntry? _selected;
  bool _saving = false;

  @override
  void dispose() {
    _quantityController.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final entry = _selected;
    if (entry == null || _saving) return;
    final quantity = int.tryParse(_quantityController.text) ?? 0;
    if (quantity <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a valid quantity')),
      );
      return;
    }
    final unitsNeeded =
        quantity * (entry.isPackage ? entry.package!.unitsPerPackage : 1);
    if (entry.product.stock < unitsNeeded) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('Only ${entry.product.stock} units available.')),
      );
      return;
    }
    setState(() => _saving = true);
    final saved = await widget.onItemAdded(entry, quantity);
    if (!mounted) return;
    setState(() => _saving = false);
    if (saved) Navigator.pop(context);
  }

  Future<void> _createProduct() async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.addProduct),
      title: 'Add Product',
      subtitle: 'Enter PIN to add a product',
    );
    if (!allowed || !mounted) return;
    final router = GoRouter.of(context);
    Navigator.pop(context);
    router.push('/products/add?name=${Uri.encodeComponent(_searchQuery)}');
  }

  @override
  Widget build(BuildContext context) {
    final productsAsync = ref.watch(productsProvider);
    final extras = context.appExtras;
    final colors = Theme.of(context).colorScheme;
    final size = MediaQuery.of(context).size;

    return Dialog(
      child: SizedBox(
        width: size.width * 0.9,
        height: size.height * 0.8,
        child: Padding(
          padding: const EdgeInsets.all(AppTokens.space3),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Add Item to Receipt',
                      style: Theme.of(context)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: AppTokens.space2),
              AppSearchField(
                hintText: 'Search name, barcode or SKU',
                onChanged: (v) =>
                    setState(() => _searchQuery = v.trim().toLowerCase()),
              ),
              const SizedBox(height: AppTokens.space2),
              Expanded(
                child: productsAsync.when(
                  skipLoadingOnReload: true,
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (err, _) =>
                      Center(child: Text('Error loading products: $err')),
                  data: (products) {
                    // Best sellers first, in search results too.
                    final popularity =
                        ref.watch(productPopularityProvider).valueOrNull ??
                            ProductPopularity.empty;
                    final entries = buildCatalogEntries(popularity.sort(
                        products.where(
                            (p) => productMatchesQuery(p, _searchQuery)),
                        _searchQuery));
                    if (entries.isEmpty) {
                      return Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.search_off,
                                size: 64, color: extras.borderStrong),
                            const SizedBox(height: AppTokens.space3),
                            Text(
                              _searchQuery.isEmpty
                                  ? 'No products available'
                                  : 'No products found for "$_searchQuery"',
                              style: TextStyle(color: extras.muted),
                            ),
                            if (_searchQuery.isNotEmpty) ...[
                              const SizedBox(height: AppTokens.space4),
                              FilledButton.icon(
                                onPressed: _createProduct,
                                icon: const Icon(Icons.add),
                                label: const Text('Create Product'),
                              ),
                            ],
                          ],
                        ),
                      );
                    }
                    return ListView.separated(
                      itemCount: entries.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final entry = entries[index];
                        final isSelected = _selected?.key == entry.key;
                        final low =
                            StockLevels.needsReorder(entry.product.stock);
                        return ListTile(
                          selected: isSelected,
                          selectedTileColor: extras.accentSoft,
                          leading: Container(
                            width: 48,
                            height: 48,
                            decoration: BoxDecoration(
                              color: extras.panelAlt,
                              borderRadius:
                                  BorderRadius.circular(AppTokens.radiusS),
                            ),
                            child: Icon(Icons.inventory_2_outlined,
                                color: extras.muted),
                          ),
                          title: Text(entry.displayName,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w500)),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(formatMoney(entry.price)),
                              Text(
                                entry.stockLabel,
                                style: TextStyle(
                                  color: low ? extras.danger : extras.muted,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                          trailing: isSelected
                              ? Icon(Icons.check_circle, color: colors.primary)
                              : null,
                          onTap: () => setState(() => _selected = entry),
                        );
                      },
                    );
                  },
                ),
              ),
              if (_selected != null) ...[
                const Divider(height: AppTokens.space4),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _quantityController,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText:
                              _selected!.isPackage ? 'Packs' : 'Quantity',
                        ),
                        keyboardType: TextInputType.number,
                      ),
                    ),
                    const SizedBox(width: AppTokens.space3),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        onPressed: _saving ? null : _add,
                        icon: const Icon(Icons.add),
                        label: Text(
                          'Add to Receipt (${formatMoney(_selected!.price * (int.tryParse(_quantityController.text) ?? 1))})',
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Thin dashed rule between sections of the receipt preview, like the
/// dashes a thermal printer draws.
class _DashedDivider extends StatelessWidget {
  const _DashedDivider();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          const dashWidth = 4.0;
          const dashSpace = 3.0;
          final count =
              (constraints.maxWidth / (dashWidth + dashSpace)).floor();
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: List.generate(
              count,
              (_) => const SizedBox(
                width: dashWidth,
                height: 1,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: AppTokens.mutedText),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Plain-text receipt for sharing: the same [ReceiptDocument] as the
/// paper and the printer, so never cost or profit.
@visibleForTesting
String receiptShareText(
  Sale sale,
  ReceiptSettings settings, {
  Customer? customer,
  String? fallbackShopName,
}) {
  return ReceiptDocument.build(
    sale,
    settings,
    customer: customer,
    fallbackShopName: fallbackShopName,
  ).toPlainText();
}
