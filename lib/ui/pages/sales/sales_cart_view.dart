import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../helpers/pin_protection.dart';
import '../../../models/product.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../services/pin_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import 'sales_cart.dart';
import 'widgets/customer_picker_sheet.dart';

/// Cart tab of the Sales page: lines with −/typed/+ quantity (stock-aware),
/// tap the price to adjust it (PIN-gated), the customer tile, the totals
/// and the Checkout button.
class SalesCartView extends ConsumerWidget {
  const SalesCartView({
    super.key,
    required this.cart,
    required this.onCheckout,
  });

  final SalesCart cart;
  final VoidCallback onCheckout;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(moneyFormatProvider);
    final extras = context.appExtras;
    return ListenableBuilder(
      listenable: cart,
      builder: (context, _) => Column(
        children: [
          Expanded(
            child: cart.isEmpty
                ? Center(
                    child: Text('Cart is empty',
                        style: TextStyle(color: extras.muted)),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(AppTokens.space3),
                    itemCount: cart.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) => _CartLineRow(
                      line: cart.lines[index],
                      onDecrement: () {
                        cart.decrement(index);
                        HapticFeedback.lightImpact();
                      },
                      onIncrement: () => _increment(context, ref, index),
                      onQuantity: (text) =>
                          _commitQuantity(context, ref, index, text),
                      onEditPrice: () => _editPrice(context, index),
                    ),
                  ),
          ),
          Container(
            padding: const EdgeInsets.all(AppTokens.space3),
            decoration: BoxDecoration(
              color: extras.panel,
              border: Border(
                top: BorderSide(color: extras.border, width: AppTokens.border),
              ),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                children: [
                  _CustomerTile(cart: cart),
                  const SizedBox(height: AppTokens.space2),
                  CartTotals(cart: cart),
                  const SizedBox(height: AppTokens.space2),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: onCheckout,
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            vertical: AppTokens.space3),
                      ),
                      child: const Text('Checkout'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<Product?> _productFor(WidgetRef ref, CartLine line) async {
    final products = await ref.read(productsProvider.future);
    for (final p in products) {
      if (p.id == line.productId) return p;
    }
    return null;
  }

  Future<void> _increment(
      BuildContext context, WidgetRef ref, int index) async {
    final line = cart.lines[index];
    final product = await _productFor(ref, line);
    if (product == null || !context.mounted) return;
    ProductPackage? pkg;
    if (line.packageId != null) {
      pkg = product.packages
              .where((p) => p.id == line.packageId)
              .firstOrNull ??
          ProductPackage(
            id: line.packageId!,
            name: line.packageName ?? '',
            unitsPerPackage: line.units,
          );
    }
    if (cart.add(product, package: pkg)) {
      HapticFeedback.lightImpact();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Not enough stock for ${product.name}')),
      );
    }
  }

  Future<void> _commitQuantity(
    BuildContext context,
    WidgetRef ref,
    int index,
    String raw,
  ) async {
    final parsed = int.tryParse(raw.trim());
    if (parsed == null || index >= cart.length) return;
    if (parsed <= 0) {
      cart.removeAt(index);
      HapticFeedback.lightImpact();
      return;
    }
    final line = cart.lines[index];
    final product = await _productFor(ref, line);
    if (product == null || !context.mounted) return;
    // The line may have moved while the products loaded.
    final current = cart.lines.indexOf(line);
    if (current < 0) return;
    final result = cart.setQuantity(current, parsed, product);
    if (result == CartQuantityResult.capped ||
        (result == CartQuantityResult.removed && parsed > 0)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Not enough stock for ${product.name}')),
      );
    }
    HapticFeedback.lightImpact();
  }

  Future<void> _editPrice(BuildContext context, int index) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.applyDiscount),
      title: 'Adjust Price',
      subtitle: 'Enter PIN to adjust item price',
    );
    if (!allowed || !context.mounted || index >= cart.length) return;
    final line = cart.lines[index];
    final controller = TextEditingController(
      text: line.price.toStringAsFixed(MoneyFormat.current.decimalDigits),
    );
    final price = await showDialog<double>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Edit Price - ${line.name}'),
        content: TextField(
          controller: controller,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          autofocus: true,
          decoration: InputDecoration(
            labelText: 'Price',
            prefixText: '${MoneyFormat.current.symbol} ',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final value = double.tryParse(controller.text);
              if (value == null || value <= 0) {
                ScaffoldMessenger.of(dialogContext).showSnackBar(
                  const SnackBar(content: Text('Please enter a valid price')),
                );
                return;
              }
              Navigator.pop(dialogContext, value);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (price == null) return;
    final now = cart.lines.indexOf(line);
    if (now >= 0) cart.setPrice(now, price);
  }
}

class _CartLineRow extends StatelessWidget {
  const _CartLineRow({
    required this.line,
    required this.onDecrement,
    required this.onIncrement,
    required this.onQuantity,
    required this.onEditPrice,
  });

  final CartLine line;
  final VoidCallback onDecrement;
  final VoidCallback onIncrement;
  final Future<void> Function(String text) onQuantity;
  final VoidCallback onEditPrice;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final extras = context.appExtras;
    final pkgName = line.packageName;
    return Padding(
      padding: const EdgeInsets.symmetric(
          vertical: AppTokens.space2, horizontal: AppTokens.space1),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(line.displayName,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600, fontSize: 14)),
                if (pkgName != null) ...[
                  const SizedBox(height: 3),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: extras.accentSoft,
                      borderRadius: BorderRadius.circular(AppTokens.radiusS),
                    ),
                    child: Text(
                      '$pkgName · ${line.units}u per pack',
                      style: TextStyle(
                          color: colors.primary,
                          fontSize: 11,
                          fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
                const SizedBox(height: 3),
                InkWell(
                  onTap: onEditPrice,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${formatMoney(line.price)}'
                        '${pkgName != null ? ' / pack' : ' / unit'}',
                        style: TextStyle(color: extras.muted, fontSize: 12),
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.edit, size: 12, color: colors.primary),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    onPressed: onDecrement,
                    tooltip: 'One less',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.remove_circle_outline, size: 26),
                  ),
                  _CartQuantityField(
                    key: ValueKey('${line.productId}_${line.packageId ?? ''}'),
                    quantity: line.quantity,
                    onCommitted: onQuantity,
                  ),
                  IconButton(
                    onPressed: onIncrement,
                    tooltip: 'One more',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.add_circle_outline, size: 26),
                  ),
                ],
              ),
              Text(
                formatMoney(line.lineTotal),
                style:
                    const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
              ),
              if (pkgName != null && line.units > 1)
                Text(
                  '${line.baseUnits} units total',
                  style: TextStyle(color: extras.muted, fontSize: 11),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Subtotal, applied credit and total of [cart].
class CartTotals extends StatelessWidget {
  const CartTotals({super.key, required this.cart});

  final SalesCart cart;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final colors = Theme.of(context).colorScheme;
    Widget row(String label, double value, {bool strong = false}) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: TextStyle(
              color: strong ? colors.onSurface : extras.muted,
              fontSize: strong ? 14 : 12,
              fontWeight: strong ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
          Text(
            formatMoney(value),
            style: TextStyle(
              fontSize: strong ? 16 : 12,
              fontWeight: strong ? FontWeight.w700 : FontWeight.w500,
              color: value < 0
                  ? extras.success
                  : (strong ? colors.onSurface : extras.muted),
            ),
          ),
        ],
      );
    }

    return Container(
      padding: const EdgeInsets.all(AppTokens.space2),
      decoration: BoxDecoration(
        color: extras.panelAlt,
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        border: Border.all(color: extras.border, width: AppTokens.border),
      ),
      child: Column(
        children: [
          row('Subtotal', cart.subtotal),
          if (cart.effectiveCredit > 0) ...[
            const SizedBox(height: 4),
            row('Credit applied', -cart.effectiveCredit),
          ],
          const Divider(height: AppTokens.space3),
          row('Total', cart.total, strong: true),
        ],
      ),
    );
  }
}

class _CustomerTile extends StatelessWidget {
  const _CustomerTile({required this.cart});

  final SalesCart cart;

  Future<void> _pick(BuildContext context) async {
    final picked = await showCustomerPickerSheet(context);
    if (picked != null) cart.setCustomer(picked);
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final customer = cart.customer;
    return Material(
      color: extras.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        side: BorderSide(color: extras.borderStrong, width: AppTokens.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _pick(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: AppTokens.space3, vertical: AppTokens.space2),
          child: Row(
            children: [
              Icon(
                customer == null ? Icons.person_add_alt_1 : Icons.person_outline,
                size: 18,
                color: extras.muted,
              ),
              const SizedBox(width: AppTokens.space2),
              Expanded(
                child: customer == null
                    ? Text('Select customer (optional)',
                        style: TextStyle(color: extras.muted, fontSize: 13))
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(customer.name,
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600)),
                          if (customer.creditBalance > 0)
                            Text(
                              'Credit: ${formatMoney(customer.creditBalance)}',
                              style: TextStyle(
                                  color: extras.success, fontSize: 11),
                            ),
                        ],
                      ),
              ),
              if (customer != null)
                IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Clear customer',
                  onPressed: () => cart.setCustomer(null),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CartQuantityField extends StatefulWidget {
  const _CartQuantityField({
    super.key,
    required this.quantity,
    required this.onCommitted,
  });

  final int quantity;
  final Future<void> Function(String text) onCommitted;

  @override
  State<_CartQuantityField> createState() => _CartQuantityFieldState();
}

class _CartQuantityFieldState extends State<_CartQuantityField> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: '${widget.quantity}');
    _focusNode = FocusNode()..addListener(_onFocusChange);
  }

  void _onFocusChange() {
    if (!_focusNode.hasFocus) _submit();
  }

  @override
  void didUpdateWidget(_CartQuantityField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.quantity != oldWidget.quantity && !_focusNode.hasFocus) {
      _controller.text = '${widget.quantity}';
    }
  }

  Future<void> _submit() async {
    await widget.onCommitted(_controller.text);
    if (mounted) _controller.text = '${widget.quantity}';
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_onFocusChange)
      ..dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 44,
      child: TextField(
        controller: _controller,
        focusNode: _focusNode,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        textAlign: TextAlign.center,
        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
        decoration: const InputDecoration(
          isDense: true,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          filled: false,
          contentPadding: EdgeInsets.symmetric(vertical: 2),
        ),
        onSubmitted: (_) => _focusNode.unfocus(),
      ),
    );
  }
}
