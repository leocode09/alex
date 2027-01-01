import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../helpers/license_gate.dart';
import '../../../../helpers/pin_protection.dart';
import '../../../../models/inventory_movement.dart';
import '../../../../models/license_policy.dart';
import '../../../../models/product.dart';
import '../../../../providers/product_provider.dart';
import '../../../../services/pin_service.dart';
import '../../../design_system/app_theme_extensions.dart';
import '../../../design_system/app_tokens.dart';
import '../../../design_system/widgets/app_search_field.dart';
import 'package_quantity.dart';

/// The one set of stock dialogs (add / set / record variance), shared by
/// the product details page and the Restock & Variance page. Each opener
/// runs the licence gate and the adjust-stock PIN first, and every change
/// goes through [ProductNotifier] so it is logged as a movement and synced.

/// Add receives units, Set types the counted total.
enum StockAdjustMode { add, set }

/// Licence gate, then the adjust-stock PIN. True when the change may go on.
Future<bool> ensureCanAdjustStock(
  BuildContext context, {
  required String title,
  String subtitle = 'Enter PIN to adjust stock levels',
}) async {
  if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit)) {
    return false;
  }
  if (!context.mounted) return false;
  final allowed = await PinProtection.requirePinIfNeeded(
    context,
    isRequired: () => PinService().isPinRequired(PinKeys.adjustStock),
    title: title,
    subtitle: subtitle,
  );
  return allowed && context.mounted;
}

void _toast(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Add stock (a pure delta, `restock`) or set it (`stock_set`) for
/// [product]. [source] ends up in the movement note.
Future<void> showStockAdjustDialog(
  BuildContext context,
  WidgetRef ref,
  Product product, {
  StockAdjustMode initialMode = StockAdjustMode.add,
  String source = 'inventory',
}) async {
  if (!await ensureCanAdjustStock(context, title: 'Adjust Stock')) return;
  if (!context.mounted) return;
  final result = await showDialog<_AdjustResult>(
    context: context,
    builder: (_) => _StockAdjustDialog(product: product, mode: initialMode),
  );
  if (result == null || !context.mounted) return;

  final notifier = ref.read(productNotifierProvider.notifier);
  final what = result.describe(product);
  switch (result.mode) {
    case StockAdjustMode.add:
      // A delta, so it stays right even if a sale or sync changed the
      // stock while the dialog was open.
      final ok = await notifier.applyStockChanges(
        {product.id: result.value},
        movementReason: 'restock',
        syncReason: 'product_stock_updated',
        note: 'Added $what from $source',
        sealedPackages:
            result.packages.isEmpty ? const {} : {product.id: result.packages},
      );
      if (!context.mounted) return;
      _toast(
        context,
        ok ? 'Added $what to ${product.name}' : 'Failed to add stock',
      );
    case StockAdjustMode.set:
      final ok = await notifier.updateStock(
        product.id,
        result.value,
        reason: 'stock_set',
        note: 'Set stock to $what from $source',
      );
      if (!context.mounted) return;
      _toast(
        context,
        ok
            ? '${product.name} stock set to ${result.value}'
            : 'Failed to set stock',
      );
  }
}

class _AdjustResult {
  final StockAdjustMode mode;
  final PackageQuantity quantity;

  const _AdjustResult(this.mode, this.quantity);

  /// Total in units (packages counted as their units).
  int get value => quantity.units;
  Map<String, int> get packages => quantity.packages;
  String describe(Product product) => quantity.describe(product);
}

class _StockAdjustDialog extends StatefulWidget {
  const _StockAdjustDialog({required this.product, required this.mode});

  final Product product;
  final StockAdjustMode mode;

  @override
  State<_StockAdjustDialog> createState() => _StockAdjustDialogState();
}

class _StockAdjustDialogState extends State<_StockAdjustDialog> {
  late StockAdjustMode _mode = widget.mode;

  late final PackageQuantityController _qty = PackageQuantityController(
    widget.product,
    initialSingles: _startText(widget.mode),
  );
  String? _error;

  /// Set starts from the current stock when it is typed in units only.
  String _startText(StockAdjustMode mode) =>
      mode == StockAdjustMode.set && countablePackages(widget.product).isEmpty
          ? '${widget.product.stock}'
          : '';

  @override
  void initState() {
    super.initState();
    _qty.addListener(_clearError);
  }

  void _clearError() {
    if (_error != null) setState(() => _error = null);
  }

  @override
  void dispose() {
    _qty.dispose();
    super.dispose();
  }

  void _switchMode(StockAdjustMode mode) {
    setState(() {
      _mode = mode;
      _qty.reset(_startText(mode));
      _error = null;
    });
  }

  void _save() {
    final isAdd = _mode == StockAdjustMode.add;
    final total = _qty.total;
    final valid = _qty.typedAnything && (isAdd ? total > 0 : total >= 0);
    if (!valid) {
      setState(() => _error = isAdd
          ? (_qty.hasPackages
              ? 'Enter how many packages or units to add'
              : 'Enter how many units to add')
          : 'Enter the stock on hand');
      return;
    }
    Navigator.of(context).pop(_AdjustResult(_mode, _qty.value));
  }

  @override
  Widget build(BuildContext context) {
    final isAdd = _mode == StockAdjustMode.add;
    final extras = context.appExtras;
    final stock = widget.product.stock;
    return AlertDialog(
      title: Text('Adjust ${widget.product.name}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<StockAdjustMode>(
              segments: const [
                ButtonSegment(
                  value: StockAdjustMode.add,
                  label: Text('Add'),
                  icon: Icon(Icons.add_box_outlined),
                ),
                ButtonSegment(
                  value: StockAdjustMode.set,
                  label: Text('Set'),
                  icon: Icon(Icons.tune_outlined),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: (s) => _switchMode(s.first),
            ),
            const SizedBox(height: AppTokens.space3),
            Text(
              'Current stock: $stock',
              style: TextStyle(color: extras.muted),
            ),
            const SizedBox(height: AppTokens.space2),
            if (_qty.hasPackages) ...[
              Text(
                isAdd
                    ? 'Type the packages and loose units received.'
                    : 'Type the packages and loose units you counted.',
                style: TextStyle(color: extras.muted, fontSize: 13),
              ),
              const SizedBox(height: AppTokens.space2),
            ],
            PackageQuantityFields(
              key: ValueKey(_mode),
              controller: _qty,
              keyPrefix: 'stock-adjust',
              unitsLabel: isAdd ? 'Units to add' : 'New stock quantity',
              totalText: (total) => isAdd
                  ? 'Adds $total units. New stock: ${stock + total}'
                  : 'New stock: $total units',
              onSubmitted: _save,
            ),
            if (_error != null) ...[
              const SizedBox(height: AppTokens.space2),
              Text(_error!, style: TextStyle(color: extras.danger)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _save,
          child: Text(isAdd ? 'Add' : 'Set'),
        ),
      ],
    );
  }
}

/// Records a physical count (`variance_<reason>`). With several [products]
/// the product is picked from a searchable list; [initialProduct] is
/// preselected.
Future<void> showRecordVarianceDialog(
  BuildContext context,
  WidgetRef ref, {
  required List<Product> products,
  Product? initialProduct,
}) async {
  if (products.isEmpty && initialProduct == null) {
    _toast(context, 'No products available');
    return;
  }
  if (!await ensureCanAdjustStock(
    context,
    title: 'Record Variance',
    subtitle: 'Enter PIN to record stock variance',
  )) {
    return;
  }
  if (!context.mounted) return;
  final result = await showDialog<_VarianceResult>(
    context: context,
    builder: (_) => _VarianceDialog(
      products: products,
      initialProduct: initialProduct,
    ),
  );
  if (result == null || !context.mounted) return;

  final product = result.product;
  final delta = result.counted - product.stock;
  final ok =
      await ref.read(productNotifierProvider.notifier).recordProductVariance(
            product.id,
            countedStock: result.counted,
            reasonCode: result.reasonCode,
            referenceId: 'variance_${DateTime.now().millisecondsSinceEpoch}',
            note: result.note,
          );
  if (!context.mounted) return;
  if (!ok) {
    _toast(context, 'Failed to record variance');
    return;
  }
  final change = delta == 0
      ? 'No stock change'
      : 'Stock change: ${delta > 0 ? '+' : ''}$delta';
  _toast(context, 'Variance saved for ${product.name}. $change');
}

class _VarianceResult {
  final Product product;
  final int counted;
  final String reasonCode;
  final String? note;

  const _VarianceResult({
    required this.product,
    required this.counted,
    required this.reasonCode,
    required this.note,
  });
}

class _VarianceDialog extends StatefulWidget {
  const _VarianceDialog({required this.products, this.initialProduct});

  final List<Product> products;
  final Product? initialProduct;

  @override
  State<_VarianceDialog> createState() => _VarianceDialogState();
}

class _VarianceDialogState extends State<_VarianceDialog> {
  Product? _product;
  PackageQuantityController? _count;
  final _noteController = TextEditingController();
  String _reason = InventoryMovement.varianceReasons.keys.first;
  String? _error;

  bool get _canPick =>
      widget.products.length > 1 || widget.initialProduct == null;

  @override
  void initState() {
    super.initState();
    _setProduct(widget.initialProduct ??
        (widget.products.length == 1 ? widget.products.first : null));
  }

  void _setProduct(Product? product) {
    _product = product;
    _count?.dispose();
    // Counted in units, it starts from the expected stock; in packages,
    // from empty boxes.
    _count = product == null
        ? null
        : PackageQuantityController(
            product,
            initialSingles:
                countablePackages(product).isEmpty ? '${product.stock}' : '',
          );
  }

  @override
  void dispose() {
    _count?.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    final picked = await showProductPickerSheet(context, widget.products);
    if (picked != null && mounted) {
      setState(() {
        _setProduct(picked);
        _error = null;
      });
    }
  }

  void _save() {
    final product = _product;
    if (product == null) {
      setState(() => _error = 'Pick a product');
      return;
    }
    final count = _count;
    final counted = count != null && count.typedAnything ? count.total : null;
    if (counted == null || counted < 0) {
      setState(() => _error = 'Enter a valid stock count');
      return;
    }
    final note = _noteController.text.trim();
    Navigator.of(context).pop(_VarianceResult(
      product: product,
      counted: counted,
      reasonCode: _reason,
      note: note.isEmpty ? null : note,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final product = _product;
    final extras = context.appExtras;
    return AlertDialog(
      title: Text(product != null && !_canPick
          ? 'Record Variance - ${product.name}'
          : 'Record Variance'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_canPick) ...[
              OutlinedButton.icon(
                key: const ValueKey('variance-product'),
                onPressed: _pick,
                icon: const Icon(Icons.search, size: 18),
                label: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    product?.name ?? 'Pick a product',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(height: AppTokens.space2),
            ],
            if (product != null)
              Text(
                'Expected stock: ${product.stock}',
                style: TextStyle(color: extras.muted),
              ),
            const SizedBox(height: AppTokens.space2),
            if (_count != null)
              PackageQuantityFields(
                key: ValueKey(product?.id),
                controller: _count!,
                keyPrefix: 'variance',
                autofocus: false,
                unitsLabel: 'Counted stock',
                totalText: (total) => 'Counted: $total units',
              ),
            const SizedBox(height: AppTokens.space2),
            DropdownButtonFormField<String>(
              initialValue: _reason,
              decoration: const InputDecoration(labelText: 'Reason'),
              items: [
                for (final entry in InventoryMovement.varianceReasons.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
              onChanged: (value) {
                if (value != null) setState(() => _reason = value);
              },
            ),
            const SizedBox(height: AppTokens.space2),
            TextField(
              controller: _noteController,
              maxLines: 2,
              decoration: const InputDecoration(labelText: 'Note (optional)'),
            ),
            if (_error != null) ...[
              const SizedBox(height: AppTokens.space2),
              Text(_error!, style: TextStyle(color: extras.danger)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}

/// Bottom sheet listing [products] (sorted by name) with a search box
/// (name, barcode, SKU or category). Resolves to the tapped product.
Future<Product?> showProductPickerSheet(
  BuildContext context,
  List<Product> products,
) {
  return showModalBottomSheet<Product>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _ProductPickerSheet(products: products),
  );
}

class _ProductPickerSheet extends StatefulWidget {
  const _ProductPickerSheet({required this.products});

  final List<Product> products;

  @override
  State<_ProductPickerSheet> createState() => _ProductPickerSheetState();
}

class _ProductPickerSheetState extends State<_ProductPickerSheet> {
  late final List<Product> _sorted = [...widget.products]
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  late List<Product> _visible = _sorted;

  void _onQuery(String query) {
    setState(() {
      // As typed first, then by letters; each still by name.
      _visible = [
        for (final rank in const [0, 1, 2])
          for (final p in _sorted)
            if (productSearchRank(p, query) == rank) p,
      ];
    });
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final height = MediaQuery.sizeOf(context).height * 0.7;
    return SizedBox(
      height: height,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
                AppTokens.space3, 0, AppTokens.space3, AppTokens.space2),
            child: AppSearchField(
              hintText: 'Search products…',
              onChanged: _onQuery,
            ),
          ),
          Expanded(
            child: _visible.isEmpty
                ? Center(
                    child: Text(
                      'No products match.',
                      style: TextStyle(color: extras.muted),
                    ),
                  )
                : ListView.separated(
                    itemCount: _visible.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final product = _visible[index];
                      return ListTile(
                        title: Text(product.name),
                        subtitle: Text(
                          [
                            'Stock ${product.stock}',
                            if (product.category != null &&
                                product.category!.isNotEmpty)
                              product.category!,
                          ].join(' · '),
                          style: TextStyle(color: extras.muted),
                        ),
                        onTap: () => Navigator.of(context).pop(product),
                      );
                    },
                  ),
          ),
          SizedBox(height: MediaQuery.viewInsetsOf(context).bottom),
        ],
      ),
    );
  }
}
