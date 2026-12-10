import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';
import '../../../models/sale.dart';
import '../../../models/product.dart';
import '../../../providers/customer_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../providers/printer_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/account_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../models/license_policy.dart';
import '../../../services/bonus_rule_service.dart';
import '../../../services/pin_service.dart';
import '../../../services/receipt_print_service.dart';
import '../../../services/data_sync_triggers.dart';
import '../../../utils/money_format.dart';
import '../../../services/bonus_engine.dart';
import 'receipts_page.dart'; // For PrinterDialog
import 'widgets/customer_picker_sheet.dart';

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

  @override
  void initState() {
    super.initState();
    _sale = widget.sale;
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(receiptSettingsProvider);
    final bonusRuleEnabled = ref.watch(bonusRuleProvider).enabled;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Receipt',
            style: TextStyle(fontWeight: FontWeight.w600)),
        actions: [
          if (!widget.readOnly) ...[
            IconButton(
              icon: const Icon(Icons.delete_outline, color: Colors.red),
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
            icon: const Icon(Icons.store),
            tooltip: 'Shop Settings',
            onPressed: () => _showSettingsDialog(context, settings),
          ),
          IconButton(
            icon: const Icon(Icons.print),
            tooltip: 'Print',
            onPressed: () => _printReceipt(settings),
          ),
        ],
      ),
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
              child: Center(
                child: Container(
                  width: 320,
                  padding: const EdgeInsets.fromLTRB(20, 22, 20, 22),
                  decoration: BoxDecoration(
                    // White on purpose: it previews thermal paper.
                    color: Colors.white,
                    border: Border.all(
                      color: Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                  child: DefaultTextStyle(
                    style: const TextStyle(
                      fontFamily: 'IBMPlexMono',
                      fontSize: 12,
                      height: 1.35,
                      color: Colors.black,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // ===== HEADER =====
                        Text(
                          settings.shopName.toUpperCase(),
                          style: const TextStyle(
                            fontFamily: 'IBMPlexMono',
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1.2,
                            color: Colors.black,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        if (settings.addressLine1.isNotEmpty ||
                            settings.addressLine2.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              [
                                if (settings.addressLine1.isNotEmpty)
                                  settings.addressLine1,
                                if (settings.addressLine2.isNotEmpty)
                                  settings.addressLine2,
                              ].join(' · '),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        if (settings.phone.isNotEmpty)
                          Text(
                            settings.phone,
                            textAlign: TextAlign.center,
                          ),

                        // ===== META =====
                        const _DashedDivider(),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              DateFormat('d MMM y HH:mm')
                                  .format(_sale.createdAt),
                            ),
                            Text(
                              '#${_sale.id.substring(0, 6)}',
                              style: const TextStyle(
                                fontFamily: 'IBMPlexMono',
                                fontWeight: FontWeight.w600,
                                color: Colors.black,
                              ),
                            ),
                          ],
                        ),

                        // ===== PARTIES =====
                        if ((_sale.employeeId.trim().isNotEmpty &&
                                _sale.employeeId != 'default-employee') ||
                            _sale.customerId != null) ...[
                          const _DashedDivider(),
                          if (_sale.employeeId.trim().isNotEmpty &&
                              _sale.employeeId != 'default-employee')
                            Text('Seller: ${_sale.employeeId}'),
                          if (_sale.customerId != null) _buildCustomerBlock(),
                        ],

                        // ===== ITEMS =====
                        const _DashedDivider(),
                        ..._sale.items.asMap().entries.map((entry) {
                          final index = entry.key;
                          final item = entry.value;
                          return _buildItemRow(context, index, item);
                        }),
                        if (!widget.readOnly)
                        Padding(
                          padding: const EdgeInsets.only(top: 6, bottom: 2),
                          child: OutlinedButton.icon(
                            onPressed: () => _showAddItemDialog(context),
                            icon: const Icon(Icons.add, size: 16),
                            label: const Text('Add Item'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.black,
                              side: const BorderSide(
                                color: Colors.black26,
                              ),
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              minimumSize: const Size(double.infinity, 32),
                              textStyle: const TextStyle(
                                fontFamily: 'IBMPlexMono',
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                        ),

                        // ===== TOTALS =====
                        const _DashedDivider(),
                        if (_sale.creditApplied > 0) ...[
                          _buildLineRow(
                            'Subtotal',
                            '\$${(_sale.total + _sale.creditApplied).toStringAsFixed(2)}',
                          ),
                          _buildLineRow(
                            'Credit applied',
                            '-\$${_sale.creditApplied.toStringAsFixed(2)}',
                          ),
                          const SizedBox(height: 2),
                        ],
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text(
                              'TOTAL',
                              style: TextStyle(
                                fontFamily: 'IBMPlexMono',
                                fontSize: 18,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.8,
                                color: Colors.black,
                              ),
                            ),
                            Text(
                              '\$${_sale.total.toStringAsFixed(2)}',
                              style: const TextStyle(
                                fontFamily: 'IBMPlexMono',
                                fontSize: 18,
                                fontWeight: FontWeight.w700,
                                color: Colors.black,
                              ),
                            ),
                          ],
                        ),
                        Builder(builder: (_) {
                          final profit = _computeSaleProfit(_sale);
                          if (profit == null) return const SizedBox.shrink();
                          return Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Text(
                                  'Profit',
                                  style: TextStyle(
                                    fontFamily: 'IBMPlexMono',
                                    fontSize: 11,
                                    color: Colors.black54,
                                  ),
                                ),
                                Text(
                                  '\$${profit.toStringAsFixed(2)}',
                                  style: TextStyle(
                                    fontFamily: 'IBMPlexMono',
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: profit >= 0
                                        ? Colors.green[800]
                                        : Colors.red[800],
                                  ),
                                ),
                              ],
                            ),
                          );
                        }),
                        const SizedBox(height: 4),

                        // Payment block: Cash + Change for cash, otherwise method + amount
                        if (_sale.paymentMethod == 'Cash' &&
                            _sale.cashReceived != null) ...[
                          _buildLineRow(
                            'Cash Received',
                            '\$${_sale.cashReceived!.toStringAsFixed(2)}',
                          ),
                          if (_sale.change != null && _sale.change! > 0)
                            _buildLineRow(
                              'Change Due',
                              '\$${_sale.change!.toStringAsFixed(2)}',
                              bold: true,
                            ),
                        ] else
                          _buildLineRow(
                            _sale.paymentMethod,
                            '\$${_sale.amountPaid.toStringAsFixed(2)}',
                          ),

                        // Pay-later / partial: only show Paid + Amount Due
                        // when not already covered by the cash branch above.
                        if (!_sale.isPaidInFull) ...[
                          if (!(_sale.paymentMethod == 'Cash' &&
                              _sale.cashReceived != null))
                            _buildLineRow(
                              'Paid',
                              '\$${_sale.amountPaid.toStringAsFixed(2)}',
                            ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text(
                                'Amount Due',
                                style: TextStyle(
                                  fontFamily: 'IBMPlexMono',
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFFC62828),
                                ),
                              ),
                              Text(
                                '\$${_sale.amountDue.toStringAsFixed(2)}',
                                style: const TextStyle(
                                  fontFamily: 'IBMPlexMono',
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFFC62828),
                                ),
                              ),
                            ],
                          ),
                        ],

                        // ===== REWARDS =====
                        if (bonusRuleEnabled &&
                            _sale.customerId != null &&
                            (_sale.bonusEarned > 0 ||
                                _sale.customerCreditBalanceAfter > 0 ||
                                _sale.customerTotalSpentAfter > 0)) ...[
                          const _DashedDivider(),
                          const Text(
                            'REWARDS',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontFamily: 'IBMPlexMono',
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1,
                              color: Colors.black,
                            ),
                          ),
                          const SizedBox(height: 2),
                          if (_sale.bonusEarned > 0)
                            _buildLineRow(
                              'Bonus earned',
                              '+\$${_sale.bonusEarned.toStringAsFixed(2)}',
                              bold: true,
                            ),
                          if (_sale.customerCreditBalanceAfter > 0 ||
                              _sale.bonusEarned > 0 ||
                              _sale.creditApplied > 0)
                            _buildLineRow(
                              'Credit balance',
                              '\$${_sale.customerCreditBalanceAfter.toStringAsFixed(2)}',
                            ),
                          if (_sale.customerTotalSpentAfter > 0)
                            _buildLineRow(
                              'Lifetime spent',
                              '\$${_sale.customerTotalSpentAfter.toStringAsFixed(2)}',
                            ),
                        ],

                        // ===== FOOTER =====
                        const _DashedDivider(),
                        Text(
                          settings.footerMessage,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontFamily: 'IBMPlexMono',
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.6,
                            color: Colors.black,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Container(
            color: Theme.of(context).colorScheme.surface,
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _buildActionButton(
                  icon: Icons.settings,
                  label: 'Settings',
                  onTap: () => _showSettingsDialog(context, settings),
                ),
                _buildActionButton(
                  icon: Icons.print,
                  label: 'Print',
                  onTap: () => _printReceipt(settings),
                ),
                _buildActionButton(
                  icon: Icons.share_outlined,
                  label: 'Share',
                  onTap: () => _shareReceipt(settings),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLineRow(String label, String value, {bool bold = false}) {
    final style = TextStyle(
      fontFamily: 'IBMPlexMono',
      fontSize: 12,
      fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
      color: Colors.black,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: style),
          Text(value, style: style),
        ],
      ),
    );
  }

  Widget _buildItemRow(BuildContext context, int index, SaleItem item) {
    final canSingleLine =
        item.quantity == 1 && (item.discount == null || item.discount == 0);
    final lineNumber = '${index + 1}.';
    final numberedName = '$lineNumber ${item.productName}';

    return InkWell(
      onTap: widget.readOnly ? null : () => _editItem(context, index, item),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (canSingleLine)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            numberedName,
                            style: const TextStyle(
                              fontFamily: 'IBMPlexMono',
                              fontWeight: FontWeight.w600,
                              color: Colors.black,
                            ),
                          ),
                        ),
                        Text(
                          '\$${item.subtotal.toStringAsFixed(2)}',
                          style: const TextStyle(
                            fontFamily: 'IBMPlexMono',
                            fontWeight: FontWeight.w700,
                            color: Colors.black,
                          ),
                        ),
                      ],
                    )
                  else ...[
                    Text(
                      numberedName,
                      style: const TextStyle(
                        fontFamily: 'IBMPlexMono',
                        fontWeight: FontWeight.w600,
                        color: Colors.black,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 12, top: 1),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            '${item.quantity} x \$${item.price.toStringAsFixed(2)}',
                            style: const TextStyle(
                              fontFamily: 'IBMPlexMono',
                              color: Colors.black87,
                            ),
                          ),
                          Text(
                            '\$${item.subtotal.toStringAsFixed(2)}',
                            style: const TextStyle(
                              fontFamily: 'IBMPlexMono',
                              fontWeight: FontWeight.w700,
                              color: Colors.black,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (item.profit != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 12, top: 1),
                      child: Text(
                        'Profit: \$${item.profit!.toStringAsFixed(2)}',
                        style: TextStyle(
                          fontFamily: 'IBMPlexMono',
                          fontSize: 10,
                          color: item.profit! >= 0
                              ? Colors.green[800]
                              : Colors.red[800],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (!widget.readOnly)
            SizedBox(
              width: 24,
              child: IconButton(
                icon: const Icon(Icons.close, size: 14, color: Colors.black54),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                visualDensity: VisualDensity.compact,
                tooltip: 'Remove item',
                onPressed: () => _removeItem(context, index),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCustomerBlock() {
    final rawId = _sale.customerId!;
    final looksLikeId = rawId.startsWith('cust_');
    const nameStyle = TextStyle(
      fontFamily: 'IBMPlexMono',
      fontSize: 12,
      color: Colors.black,
    );
    const subStyle = TextStyle(
      fontFamily: 'IBMPlexMono',
      fontSize: 11,
      color: Colors.black87,
    );
    if (!looksLikeId) {
      return Text('Customer: $rawId', style: nameStyle);
    }
    final async = ref.watch(customerByIdProvider(rawId));
    final displayName = async.asData?.value?.name ??
        _sale.customerNameSnapshot ??
        rawId;
    final phone = async.asData?.value?.phone;
    final email = async.asData?.value?.email;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Customer: $displayName', style: nameStyle),
        if ((phone ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Text(phone!, style: subStyle),
          ),
        if ((email ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Text(email!, style: subStyle),
          ),
      ],
    );
  }

  Widget _buildActionButton(
      {required IconData icon,
      required String label,
      required VoidCallback onTap}) {
    return InkWell(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: Theme.of(context).colorScheme.primary),
          const SizedBox(height: 4),
          Text(
            label,
            style: TextStyle(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  double? _computeSaleProfit(Sale sale) {
    double totalProfit = 0;
    bool hasCost = false;
    for (final item in sale.items) {
      final p = item.profit;
      if (p != null) {
        totalProfit += p;
        hasCost = true;
      }
    }
    return hasCost ? totalProfit : null;
  }

  Map<String, int> _buildItemQuantities(List<SaleItem> items) {
    final quantities = <String, int>{};
    for (final item in items) {
      quantities[item.productId] =
          (quantities[item.productId] ?? 0) + item.baseUnitsSold;
    }
    return quantities;
  }

  Map<String, int> _buildStockDeltas({
    required Map<String, int> oldQuantities,
    required Map<String, int> newQuantities,
  }) {
    final stockDeltas = <String, int>{};
    final productIds = <String>{...oldQuantities.keys, ...newQuantities.keys};
    for (final productId in productIds) {
      final oldQuantity = oldQuantities[productId] ?? 0;
      final newQuantity = newQuantities[productId] ?? 0;
      final delta = oldQuantity - newQuantity;
      if (delta != 0) {
        stockDeltas[productId] = delta;
      }
    }
    return stockDeltas;
  }

  Map<String, int> _invertStockDeltas(Map<String, int> deltas) {
    return {
      for (final entry in deltas.entries) entry.key: -entry.value,
    };
  }

  Future<void> _editItem(BuildContext context, int index, SaleItem item) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editReceipt),
      title: 'Edit Receipt',
      subtitle: 'Enter PIN to edit receipt items',
    );
    if (!allowed) {
      return;
    }
    if (!mounted) {
      return;
    }

    final quantityController =
        TextEditingController(text: item.quantity.toString());
    final priceController =
        TextEditingController(text: item.price.toStringAsFixed(2));
    final nameController = TextEditingController(text: item.productName);

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit Item'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameController,
              decoration: const InputDecoration(labelText: 'Product Name'),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: quantityController,
              decoration: const InputDecoration(labelText: 'Quantity'),
              keyboardType: TextInputType.number,
            ),
            const SizedBox(height: 16),
            TextField(
              controller: priceController,
              decoration: const InputDecoration(labelText: 'Price'),
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () async {
              final quantity =
                  int.tryParse(quantityController.text) ?? item.quantity;
              final price = double.tryParse(priceController.text) ?? item.price;
              if (quantity <= 0 || price <= 0) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                      content:
                          Text('Quantity and price must be greater than 0')),
                );
                return;
              }

              final name = nameController.text.isEmpty
                  ? item.productName
                  : nameController.text;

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

              await _updateSaleItems(updatedItems);
              if (mounted) Navigator.pop(context);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _removeItem(BuildContext context, int index) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editReceipt),
      title: 'Edit Receipt',
      subtitle: 'Enter PIN to remove items',
    );
    if (!allowed) {
      return;
    }
    if (!mounted) {
      return;
    }

    if (_sale.items.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cannot remove the last item')),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove Item'),
        content:
            Text('Remove ${_sale.items[index].productName} from this receipt?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              final updatedItems = List<SaleItem>.from(_sale.items)
                ..removeAt(index);
              await _updateSaleItems(updatedItems);
              if (mounted) Navigator.pop(context);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
  }

  Future<void> _showAddItemDialog(BuildContext context) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editReceipt),
      title: 'Edit Receipt',
      subtitle: 'Enter PIN to add items',
    );
    if (!allowed) {
      return;
    }
    if (!mounted) {
      return;
    }

    showDialog(
      context: context,
      builder: (context) => _AddItemDialog(
        onItemAdded:
            (Product product, ProductPackage? package, int quantity) async {
          final isSinglePkg = package?.id == productPackageSingleItemId;
          final unitsPerPackage = package?.unitsPerPackage ?? 1;
          final price = (package != null && !isSinglePkg)
              ? sellingPriceForPackage(unitPrice: product.price, pkg: package)
              : product.price;
          final costPrice = (package != null &&
                  !isSinglePkg &&
                  package.packageCostPrice != null)
              ? package.packageCostPrice! / package.unitsPerPackage
              : product.costPrice;
          final newItem = SaleItem(
            productId: product.id,
            productName: (package != null && !isSinglePkg)
                ? '${product.name} (${package.name})'
                : product.name,
            quantity: quantity,
            price: price,
            packageId: (package != null && !isSinglePkg) ? package.id : null,
            packageName:
                (package != null && !isSinglePkg) ? package.name : null,
            unitsPerPackage:
                (package != null && !isSinglePkg) ? unitsPerPackage : null,
            costPrice: costPrice,
          );

          final updatedItems = List<SaleItem>.from(_sale.items)..add(newItem);
          await _updateSaleItems(updatedItems);
        },
      ),
    );
  }

  Future<void> _updateSaleItems(List<SaleItem> updatedItems) async {
    final updatedSale = _sale.withEditedItems(updatedItems);
    final creditReturned = _sale.creditApplied - updatedSale.creditApplied;

    final productRepo = ref.read(productRepositoryProvider);
    final saleRepo = ref.read(saleRepositoryProvider);
    final oldQuantities = _buildItemQuantities(_sale.items);
    final newQuantities = _buildItemQuantities(updatedItems);
    final stockDeltas = _buildStockDeltas(
      oldQuantities: oldQuantities,
      newQuantities: newQuantities,
    );
    bool stockApplied = false;
    bool bucketsReconciled = false;

    try {
      if (stockDeltas.isNotEmpty) {
        await productRepo.applyStockChanges(
          stockDeltas,
          reason: 'sale_receipt_edit',
          referenceId: _sale.id,
          note: 'Stock adjusted from receipt item update',
          absorbInventoryDrift: false,
        );
        stockApplied = true;
        await productRepo.reconcilePackageBucketsAfterSale(
          deduct: updatedItems,
          reverseFirst: _sale.items,
        );
        bucketsReconciled = true;
      }

      final updated = await saleRepo.updateSale(updatedSale);
      if (!updated) {
        throw Exception('Failed to update receipt.');
      }

      // Credit the smaller receipt no longer uses goes back to the
      // customer's balance.
      final customerId = _sale.customerId;
      if (creditReturned > 0.000001 && customerId != null) {
        await BonusEngine().recordManualAdjustment(
          customerId: customerId,
          amount: creditReturned,
          reason: 'Credit returned: receipt edited',
        );
      }

      DataSyncTriggers.trigger(reason: 'receipt_items_updated');
    } catch (e) {
      Object error = e;
      if (stockApplied) {
        try {
          await productRepo.applyStockChanges(
            _invertStockDeltas(stockDeltas),
            reason: 'rollback',
            referenceId: _sale.id,
            note: 'Rollback failed receipt stock update',
            recordMovement: false,
            absorbInventoryDrift: false,
          );
          if (bucketsReconciled) {
            await productRepo.reconcilePackageBucketsAfterSale(
              reverseFirst: updatedItems,
              deduct: _sale.items,
            );
          }
        } catch (rollbackError) {
          error = Exception('$e Stock rollback failed: $rollbackError');
        }
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $error')),
        );
      }
      return;
    }

    // Refresh the sources; derived providers follow them.
    ref.invalidate(productsProvider);
    ref.invalidate(salesProvider);
    ref.invalidate(inventoryMovementsProvider);

    if (mounted) {
      setState(() {
        _sale = updatedSale;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Items updated successfully')),
      );
    }
  }

  /// Shares the receipt as plain text (WhatsApp, SMS, email…). Never
  /// includes cost or profit.
  Future<void> _shareReceipt(ReceiptSettings settings) async {
    final text = receiptShareText(_sale, settings);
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
    await Share.share(text, subject: 'Receipt from ${settings.shopName}');
  }

  Future<void> _deleteReceipt(BuildContext context) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.deleteReceipt),
      title: 'Delete Receipt',
      subtitle: 'Enter PIN to delete this receipt',
    );
    if (!allowed) {
      return;
    }
    if (!mounted) {
      return;
    }

    final shouldDelete = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete Receipt'),
        content: const Text(
          'Delete this receipt permanently? This action cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (shouldDelete != true || !mounted) {
      return;
    }

    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final productRepo = ref.read(productRepositoryProvider);
    final saleRepo = ref.read(saleRepositoryProvider);
    final quantitiesToRestore = _buildItemQuantities(_sale.items);
    final restockChanges = <String, int>{};
    int missingProducts = 0;
    bool stockApplied = false;

    try {
      final products = await productRepo.getAllProducts();
      final existingProductIds = products.map((p) => p.id).toSet();

      for (final entry in quantitiesToRestore.entries) {
        if (existingProductIds.contains(entry.key)) {
          restockChanges[entry.key] = entry.value;
        } else {
          missingProducts += 1;
        }
      }

      if (restockChanges.isNotEmpty) {
        await productRepo.applyStockChanges(
          restockChanges,
          reason: 'sale_delete',
          referenceId: _sale.id,
          note: 'Stock restored from deleted receipt',
          absorbInventoryDrift: false,
        );
        await productRepo.reconcilePackageBucketsAfterSale(
          reverseFirst: _sale.items,
          deduct: const [],
        );
        stockApplied = true;
      }

      final deleted = await saleRepo.deleteSale(_sale.id);
      if (!deleted) {
        throw Exception('Failed to delete receipt.');
      }

      DataSyncTriggers.trigger(reason: 'receipt_deleted');

      // Refresh the sources; derived providers follow them.
      ref.invalidate(productsProvider);
      ref.invalidate(salesProvider);
      ref.invalidate(inventoryMovementsProvider);

      if (!mounted) {
        return;
      }

      navigator.pop();
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Text(
            missingProducts > 0
                ? 'Receipt deleted. $missingProducts removed product(s) were not restocked.'
                : 'Receipt deleted successfully.',
          ),
        ),
      );
    } catch (e) {
      if (stockApplied && restockChanges.isNotEmpty) {
        try {
          await productRepo.applyStockChanges(
            _invertStockDeltas(restockChanges),
            reason: 'rollback',
            referenceId: _sale.id,
            note: 'Rollback failed receipt delete stock restore',
            recordMovement: false,
            absorbInventoryDrift: false,
          );
          await productRepo.reconcilePackageBucketsAfterSale(
            deduct: _sale.items,
            reverseFirst: const [],
          );
        } catch (_) {}
      }

      if (mounted) {
        scaffoldMessenger.showSnackBar(
          SnackBar(content: Text('Error deleting receipt: $e')),
        );
      }
    }
  }

  Future<void> _showEditSaleDialog(BuildContext context) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editReceipt),
      title: 'Edit Receipt',
      subtitle: 'Enter PIN to edit receipt details',
    );
    if (!allowed) {
      return;
    }
    if (!mounted) {
      return;
    }

    // Moving a receipt that used credit or still has money due to another
    // customer would leave their balances wrong, so it stays put.
    final customerLocked =
        _sale.creditApplied > 0 || _sale.amountDue > 0.000001;
    String? customerId = _sale.customerId;
    String? customerName = _sale.customerNameSnapshot;
    String paymentMethod = _sale.paymentMethod;
    final methods = <String>{
      'Cash',
      'Card',
      'Mobile Money',
      'Other',
      paymentMethod,
    }.toList();
    DateTime selectedDate = _sale.createdAt;
    TimeOfDay selectedTime = TimeOfDay.fromDateTime(_sale.createdAt);

    showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Edit Sale Details'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Customer'),
                  subtitle: Text(customerLocked
                      ? '${customerName ?? 'None'} (has credit or amount due)'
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
                                onPressed: () => setState(() {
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
                              await showCustomerPickerSheet(context);
                          if (picked != null) {
                            setState(() {
                              customerId = picked.id;
                              customerName = picked.name;
                            });
                          }
                        },
                ),
                const SizedBox(height: 16),
                DropdownButtonFormField<String>(
                  value: paymentMethod,
                  decoration:
                      const InputDecoration(labelText: 'Payment Method'),
                  items: methods
                      .map((m) => DropdownMenuItem(value: m, child: Text(m)))
                      .toList(),
                  onChanged: (val) => setState(() => paymentMethod = val!),
                ),
                const SizedBox(height: 16),
                ListTile(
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
                      context: context,
                      initialDate: selectedDate,
                      firstDate: DateTime(2000),
                      lastDate: DateTime.now(),
                    );
                    if (date != null) {
                      final time = await showTimePicker(
                        context: context,
                        initialTime: selectedTime,
                      );
                      if (time != null) {
                        setState(() {
                          selectedDate = date;
                          selectedTime = time;
                        });
                      }
                    }
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () async {
                final newDateTime = DateTime(
                  selectedDate.year,
                  selectedDate.month,
                  selectedDate.day,
                  selectedTime.hour,
                  selectedTime.minute,
                );

                final updatedSale = _sale.copyWith(
                  paymentMethod: paymentMethod,
                  customerId: customerId,
                  customerNameSnapshot: customerName,
                  cashReceived:
                      paymentMethod == 'Cash' ? _sale.cashReceived : null,
                  change: paymentMethod == 'Cash' ? _sale.change : null,
                  createdAt: newDateTime,
                );

                await ref.read(saleRepositoryProvider).updateSale(updatedSale);
                DataSyncTriggers.trigger(reason: 'receipt_details_updated');

                // Derived sale providers follow the ledger.
                ref.invalidate(salesProvider);

                if (mounted) {
                  this.setState(() {
                    _sale = updatedSale;
                  });
                  Navigator.pop(context);
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Sale updated successfully')),
                  );
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showSettingsDialog(
      BuildContext context, ReceiptSettings currentSettings) async {
    final account = ref.read(currentAccountStateProvider);
    if (account.isStaff) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Receipt settings are managed by your shop owner and sync to all team devices.',
          ),
        ),
      );
      return;
    }

    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.receiptSettings),
      title: 'Receipt Settings',
      subtitle: 'Enter PIN to update receipt settings',
    );
    if (!allowed) {
      return;
    }
    if (!mounted) {
      return;
    }

    final shopNameController =
        TextEditingController(text: currentSettings.shopName);
    final address1Controller =
        TextEditingController(text: currentSettings.addressLine1);
    final address2Controller =
        TextEditingController(text: currentSettings.addressLine2);
    final phoneController = TextEditingController(text: currentSettings.phone);
    final footerController =
        TextEditingController(text: currentSettings.footerMessage);

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Receipt Settings'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: shopNameController,
                decoration: const InputDecoration(labelText: 'Shop Name'),
              ),
              TextField(
                controller: address1Controller,
                decoration: const InputDecoration(labelText: 'Address Line 1'),
              ),
              TextField(
                controller: address2Controller,
                decoration: const InputDecoration(labelText: 'Address Line 2'),
              ),
              TextField(
                controller: phoneController,
                decoration: const InputDecoration(labelText: 'Phone'),
              ),
              TextField(
                controller: footerController,
                decoration: const InputDecoration(labelText: 'Footer Message'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () async {
              final navigator = Navigator.of(context);
              final messenger = ScaffoldMessenger.of(context);
              final saved = await ref
                  .read(receiptSettingsProvider.notifier)
                  .updateSettings(
                    currentSettings.copyWith(
                      shopName: shopNameController.text,
                      addressLine1: address1Controller.text,
                      addressLine2: address2Controller.text,
                      phone: phoneController.text,
                      footerMessage: footerController.text,
                    ),
                  );
              navigator.pop();
              if (!saved) {
                messenger.showSnackBar(const SnackBar(
                  content: Text(
                    'Only the shop owner can change the receipt header. '
                    "It syncs to this phone from the owner's.",
                  ),
                ));
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _printReceipt(ReceiptSettings settings) async {
    if (!await LicenseGate.ensure(context, FeatureKey.printing)) {
      return;
    }
    final printerService = ref.read(printerServiceProvider);
    final receiptPrintService = ReceiptPrintService();

    try {
      final printCount = await receiptPrintService.getPrintCount(_sale.id);
      final nextPrintNumber = printCount + 1;
      if (!mounted) {
        return;
      }

      if (printCount >= 1) {
        final allowed = await PinProtection.requirePinIfNeeded(
          context,
          isRequired: () async => true,
          title: 'Reprint Receipt',
          subtitle: 'Enter PIN to reprint this receipt',
        );
        if (!mounted) {
          return;
        }
        if (!allowed) {
          return;
        }
      }

      await printerService.printReceipt(
        _sale,
        settings,
        printNumber: nextPrintNumber,
      );
      await receiptPrintService.markPrinted(
        _sale.id,
        printNumber: nextPrintNumber,
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Printing... (${receiptPrintService.buildPrintLabel(nextPrintNumber)})',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Print Error: $e')),
        );
        showDialog(
          context: context,
          builder: (context) => const PrinterDialog(),
        );
      }
    }
  }
}

class _AddEntry {
  final Product product;
  final ProductPackage? package;
  const _AddEntry(this.product, [this.package]);

  String get key => '${product.id}_${package?.id ?? ''}';
}

class _AddItemDialog extends ConsumerStatefulWidget {
  final Function(Product product, ProductPackage? package, int quantity)
      onItemAdded;

  const _AddItemDialog({required this.onItemAdded});

  @override
  ConsumerState<_AddItemDialog> createState() => _AddItemDialogState();
}

class _AddItemDialogState extends ConsumerState<_AddItemDialog> {
  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _quantityController =
      TextEditingController(text: '1');
  String _searchQuery = '';
  _AddEntry? _selectedEntry;

  @override
  void dispose() {
    _searchController.dispose();
    _quantityController.dispose();
    super.dispose();
  }

  List<_AddEntry> _buildEntries(List<Product> products) {
    final entries = <_AddEntry>[];
    for (final product in products) {
      if (product.packages.isEmpty) {
        entries.add(_AddEntry(product));
      } else {
        if (product.price > 0) {
          entries.add(_AddEntry(
            product,
            ProductPackage(
              id: productPackageSingleItemId,
              name: 'Single',
              unitsPerPackage: 1,
            ),
          ));
        }
        for (final pkg in product.packages) {
          entries.add(_AddEntry(product, pkg));
        }
      }
    }
    return entries;
  }

  @override
  Widget build(BuildContext context) {
    final productsAsync = ref.watch(productsProvider);

    return Dialog(
      child: Container(
        width: MediaQuery.of(context).size.width * 0.9,
        height: MediaQuery.of(context).size.height * 0.8,
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Add Item to Receipt',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const SizedBox(height: 16),

            // Search bar
            TextField(
              controller: _searchController,
              decoration: InputDecoration(
                hintText: 'Search products...',
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                suffixIcon: _searchController.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () {
                          setState(() {
                            _searchController.clear();
                            _searchQuery = '';
                          });
                        },
                      )
                    : null,
              ),
              onChanged: (value) {
                setState(() {
                  _searchQuery = value.toLowerCase();
                });
              },
            ),
            const SizedBox(height: 16),

            // Product list
            Expanded(
              child: productsAsync.when(
                data: (products) {
                  final filteredProducts = _searchQuery.isEmpty
                      ? products
                      : products
                          .where((p) =>
                              p.name.toLowerCase().contains(_searchQuery) ||
                              (p.barcode
                                      ?.toLowerCase()
                                      .contains(_searchQuery) ??
                                  false) ||
                              (p.sku?.toLowerCase().contains(_searchQuery) ??
                                  false))
                          .toList();
                  final filtered = _buildEntries(filteredProducts);

                  if (filtered.isEmpty) {
                    return Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.search_off,
                              size: 64, color: Colors.grey[400]),
                          const SizedBox(height: 16),
                          Text(
                            _searchQuery.isEmpty
                                ? 'No products available'
                                : 'No products found for "$_searchQuery"',
                            style: TextStyle(color: Colors.grey[600]),
                          ),
                          if (_searchQuery.isNotEmpty) ...[
                            const SizedBox(height: 24),
                            ElevatedButton.icon(
                              onPressed: () async {
                                final allowed =
                                    await PinProtection.requirePinIfNeeded(
                                  context,
                                  isRequired: () =>
                                      PinService().isPinRequired(PinKeys.addProduct),
                                  title: 'Add Product',
                                  subtitle: 'Enter PIN to add a product',
                                );
                                if (!allowed) {
                                  return;
                                }
                                if (!mounted) {
                                  return;
                                }
                                Navigator.pop(context);
                                context.push(
                                    '/products/add?name=${Uri.encodeComponent(_searchQuery)}');
                              },
                              icon: const Icon(Icons.add),
                              label: const Text('Create Product'),
                              style: ElevatedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 24,
                                  vertical: 12,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  }

                  return ListView.separated(
                    itemCount: filtered.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final entry = filtered[index];
                      final product = entry.product;
                      final pkg = entry.package;
                      final isSingleEntry =
                          pkg?.id == productPackageSingleItemId;
                      final isPackageEntry = pkg != null && !isSingleEntry;
                      final isSelected = _selectedEntry?.key == entry.key;
                      final displayPrice = isPackageEntry
                          ? sellingPriceForPackage(
                              unitPrice: product.price, pkg: pkg)
                          : product.price;
                      final stockCount = isPackageEntry
                          ? pkg.packageCount
                          : isSingleEntry
                              ? product.looseStock
                              : product.stock;
                      final displayName = pkg != null
                          ? '${product.name} (${pkg.name})'
                          : product.name;

                      return ListTile(
                        selected: isSelected,
                        selectedTileColor: Theme.of(context)
                            .colorScheme
                            .primary
                            .withOpacity(0.1),
                        leading: Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: Colors.grey[200],
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Icon(
                            Icons.inventory_2_outlined,
                            color: Colors.grey[600],
                          ),
                        ),
                        title: Text(
                          displayName,
                          style: const TextStyle(fontWeight: FontWeight.w500),
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('\$${displayPrice.toStringAsFixed(2)}'),
                            Text(
                              'Stock: $stockCount',
                              style: TextStyle(
                                color: stockCount < 10
                                    ? Colors.red[700]
                                    : Colors.grey[600],
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                        trailing: isSelected
                            ? Icon(
                                Icons.check_circle,
                                color: Theme.of(context).colorScheme.primary,
                              )
                            : null,
                        onTap: () {
                          setState(() {
                            _selectedEntry = entry;
                          });
                        },
                      );
                    },
                  );
                },
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (err, stack) => Center(
                  child: Text('Error loading products: $err'),
                ),
              ),
            ),

            // Quantity and Add button
            if (_selectedEntry != null) ...[
              const Divider(height: 24),
              Builder(builder: (context) {
                final selectedEntry = _selectedEntry!;
                final product = selectedEntry.product;
                final pkg = selectedEntry.package;
                final isSingleEntry =
                    pkg?.id == productPackageSingleItemId;
                final isPackageEntry = pkg != null && !isSingleEntry;
                final unitsPerPackage = pkg?.unitsPerPackage ?? 1;
                final unitPrice = isPackageEntry
                    ? sellingPriceForPackage(
                        unitPrice: product.price, pkg: pkg)
                    : product.price;
                final qty = int.tryParse(_quantityController.text) ?? 1;
                final displayName = pkg != null
                    ? '${product.name} (${pkg.name})'
                    : product.name;

                return Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _quantityController,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText:
                              isPackageEntry ? 'Packs' : 'Quantity',
                          border: const OutlineInputBorder(),
                        ),
                        keyboardType: TextInputType.number,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      flex: 2,
                      child: ElevatedButton.icon(
                        onPressed: () async {
                          final quantity =
                              int.tryParse(_quantityController.text) ?? 1;
                          if (quantity <= 0) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Please enter a valid quantity'),
                              ),
                            );
                            return;
                          }

                          final baseUnitsNeeded = quantity * unitsPerPackage;
                          if (product.stock < baseUnitsNeeded) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Only ${product.stock} units available.',
                                ),
                              ),
                            );
                            return;
                          }

                          await widget.onItemAdded(product, pkg, quantity);
                          if (mounted) {
                            Navigator.pop(context);
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  '$displayName added to receipt',
                                ),
                              ),
                            );
                          }
                        },
                        icon: const Icon(Icons.add),
                        label: Text(
                          'Add to Receipt (\$${(unitPrice * qty).toStringAsFixed(2)})',
                        ),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                      ),
                    ),
                  ],
                );
              }),
            ],
          ],
        ),
      ),
    );
  }
}

/// Thin dashed horizontal rule used between sections of the printed receipt
/// preview. Tighter and lower-contrast than [Divider] so the receipt feels
/// compact and readable in the same way thermal-printed dashes do.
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
                  decoration: BoxDecoration(color: Colors.black54),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Plain-text receipt for sharing: header, numbered lines, totals and
/// what is still due. No cost or profit.
@visibleForTesting
String receiptShareText(Sale sale, ReceiptSettings settings) {
  final d = sale.createdAt.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final lines = <String>[
    settings.shopName,
    if (settings.addressLine1.isNotEmpty) settings.addressLine1,
    if (settings.addressLine2.isNotEmpty) settings.addressLine2,
    if (settings.phone.isNotEmpty) 'Tel: ${settings.phone}',
    '',
    'Receipt #${sale.id.length > 8 ? sale.id.substring(0, 8).toUpperCase() : sale.id.toUpperCase()}',
    '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}',
    if ((sale.customerNameSnapshot ?? '').isNotEmpty)
      'Customer: ${sale.customerNameSnapshot}',
    '',
  ];
  for (var i = 0; i < sale.items.length; i++) {
    final item = sale.items[i];
    lines.add('${i + 1}. ${item.productName}  '
        '${item.quantity} x ${formatMoney(item.price)} = '
        '${formatMoney(item.subtotal)}');
  }
  lines.add('');
  if (sale.creditApplied > 0) {
    lines.add('Credit applied: -${formatMoney(sale.creditApplied)}');
  }
  lines.add('TOTAL: ${formatMoney(sale.total)}');
  lines.add('Payment: ${sale.paymentMethod}');
  if (sale.amountDue > 0.000001) {
    lines.add('Paid: ${formatMoney(sale.amountPaid)}');
    lines.add('Amount due: ${formatMoney(sale.amountDue)}');
  }
  if (settings.footerMessage.isNotEmpty) {
    lines
      ..add('')
      ..add(settings.footerMessage);
  }
  return lines.join('\n');
}
