import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

/// Packages of [product] that can be counted whole (each holds units).
List<ProductPackage> _countablePackages(Product product) => [
      for (final pkg in product.packages)
        if (pkg.id != productPackageSingleItemId && pkg.unitsPerPackage > 0)
          pkg,
    ];

class _AdjustResult {
  final StockAdjustMode mode;

  /// Total in units (packages counted as their units).
  final int value;

  /// Whole packages typed, by package id.
  final Map<String, int> packages;

  /// Units typed outside packages.
  final int singles;

  const _AdjustResult(
    this.mode,
    this.value, {
    this.packages = const {},
    this.singles = 0,
  });

  /// "3 Carton, 5 singles (77 units)", or "5 units" without packages.
  String describe(Product product) {
    if (packages.isEmpty) return '$value units';
    final parts = [
      for (final pkg in _countablePackages(product))
        if ((packages[pkg.id] ?? 0) > 0) '${packages[pkg.id]} ${pkg.name}',
      if (singles > 0) '$singles single${singles == 1 ? '' : 's'}',
    ];
    return '${parts.join(', ')} ($value units)';
  }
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

  /// Single units (the only field for a product without packages).
  late final TextEditingController _controller = TextEditingController(
    text: widget.mode == StockAdjustMode.set ? '${widget.product.stock}' : '',
  );

  late final List<ProductPackage> _packages =
      _countablePackages(widget.product);

  /// One box per package: how many whole packages.
  late final Map<String, TextEditingController> _packageControllers = {
    for (final pkg in _packages) pkg.id: TextEditingController(),
  };
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    for (final c in _packageControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  int _read(TextEditingController c) => int.tryParse(c.text.trim()) ?? 0;

  Map<String, int> get _packageCounts => {
        for (final pkg in _packages)
          if (_read(_packageControllers[pkg.id]!) > 0)
            pkg.id: _read(_packageControllers[pkg.id]!),
      };

  /// Units of everything typed.
  int get _total {
    var total = _read(_controller);
    for (final pkg in _packages) {
      total += _read(_packageControllers[pkg.id]!) * pkg.unitsPerPackage;
    }
    return total;
  }

  bool get _typedAnything =>
      _controller.text.trim().isNotEmpty ||
      _packageControllers.values.any((c) => c.text.trim().isNotEmpty);

  void _switchMode(StockAdjustMode mode) {
    setState(() {
      _mode = mode;
      _error = null;
      _controller.text = mode == StockAdjustMode.set && _packages.isEmpty
          ? '${widget.product.stock}'
          : '';
      for (final c in _packageControllers.values) {
        c.clear();
      }
    });
  }

  void _save() {
    final isAdd = _mode == StockAdjustMode.add;
    final total = _total;
    final valid = _typedAnything && (isAdd ? total > 0 : total >= 0);
    if (!valid) {
      setState(() => _error = isAdd
          ? (_packages.isEmpty
              ? 'Enter how many units to add'
              : 'Enter how many packages or units to add')
          : 'Enter the stock on hand');
      return;
    }
    Navigator.of(context).pop(_AdjustResult(
      _mode,
      total,
      packages: _packageCounts,
      singles: _read(_controller),
    ));
  }

  Widget _numberField({
    required Key key,
    required TextEditingController controller,
    required String label,
    String? helper,
    bool autofocus = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppTokens.space2),
      child: TextField(
        key: key,
        controller: controller,
        autofocus: autofocus,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        textInputAction: TextInputAction.next,
        onChanged: (_) => setState(() => _error = null),
        onSubmitted: (_) => _save(),
        decoration: InputDecoration(labelText: label, helperText: helper),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isAdd = _mode == StockAdjustMode.add;
    final extras = context.appExtras;
    final hasPackages = _packages.isNotEmpty;
    final total = _total;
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
              'Current stock: ${widget.product.stock}',
              style: TextStyle(color: extras.muted),
            ),
            const SizedBox(height: AppTokens.space2),
            if (hasPackages) ...[
              Text(
                isAdd
                    ? 'Type the packages and loose units received.'
                    : 'Type the packages and loose units you counted.',
                style: TextStyle(color: extras.muted, fontSize: 13),
              ),
              const SizedBox(height: AppTokens.space2),
              for (final (i, pkg) in _packages.indexed)
                _numberField(
                  key: ValueKey('stock-adjust-pkg-${pkg.id}'),
                  controller: _packageControllers[pkg.id]!,
                  label: '${pkg.name} (${pkg.unitsPerPackage} each)',
                  autofocus: i == 0,
                ),
            ],
            _numberField(
              key: const ValueKey('stock-adjust-value'),
              controller: _controller,
              label: hasPackages
                  ? 'Single units'
                  : isAdd
                      ? 'Units to add'
                      : 'New stock quantity',
              autofocus: !hasPackages,
            ),
            if (hasPackages)
              Text(
                isAdd
                    ? 'Adds $total units. New stock: '
                        '${widget.product.stock + total}'
                    : 'New stock: $total units',
                key: const ValueKey('stock-adjust-total'),
                style: const TextStyle(fontWeight: FontWeight.w600),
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
  final _countController = TextEditingController();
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
    _countController.text = product == null ? '' : '${product.stock}';
  }

  @override
  void dispose() {
    _countController.dispose();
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
    final counted = int.tryParse(_countController.text.trim());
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
            TextField(
              controller: _countController,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'Counted stock'),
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
      _visible = [
        for (final p in _sorted)
          if (productMatchesQuery(p, query)) p,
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
