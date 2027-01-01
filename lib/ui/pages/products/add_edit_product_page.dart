import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';
import '../../../models/category.dart';
import '../../../models/license_policy.dart';
import '../../../models/product.dart';
import '../../../providers/category_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../repositories/product_repository.dart';
import '../../../services/pin_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../inventory/widgets/stock_invoice_access.dart';
import '../inventory/widgets/stock_repricing.dart';

/// Dropdown value of the "New category…" item (never saved).
const String _newCategoryValue = '\u0000new-category';

class AddEditProductPage extends ConsumerStatefulWidget {
  final String? productId;
  final String? initialName;

  const AddEditProductPage({
    super.key,
    this.productId,
    this.initialName,
  });

  @override
  ConsumerState<AddEditProductPage> createState() => _AddEditProductPageState();
}

class _AddEditProductPageState extends ConsumerState<AddEditProductPage> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _priceController = TextEditingController();
  final _costPriceController = TextEditingController();
  final _stockController = TextEditingController();
  final _barcodeController = TextEditingController();
  final _supplierController = TextEditingController();

  String? _selectedCategory;

  /// Bumped when the category is changed from code (a category created
  /// here, or the "New category…" item cancelled) so the dropdown shows it.
  int _categoryFieldRev = 0;
  List<ProductPackage> _packages = [];
  int _computedLoose = 0;
  bool _isLoading = false;
  bool _loaded = false;

  /// The stored product being edited; fields the form does not show
  /// (SKU, description, creation date) are carried over from it.
  Product? _original;

  /// Stock shown when the form opened. When the field still holds it on
  /// save, the stored stock is kept (it may have changed since).
  int? _loadedStock;

  bool get isEditing => widget.productId != null;

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  void _onStockChanged(String text) {
    setState(() {
      if (_hasPackages) {
        _autoDistribute();
      } else {
        // Without packages every unit is loose, so a package added next
        // counts on top of what was typed.
        _computedLoose = int.tryParse(text.trim()) ?? 0;
      }
    });
  }

  void _onPriceFieldChanged(String _) {
    if (_hasPackages) setState(() {});
  }

  /// Bottom-up: recalculate total units from manual package counts,
  /// then update the stock field (onChanged won't fire for programmatic sets).
  void _recomputeTotalFromPackages() {
    final inPackages = _packages.fold<int>(
      0,
      (sum, p) => sum + p.packageCount * p.unitsPerPackage,
    );
    final total = inPackages + _computedLoose;
    _stockController.text = '$total';
  }

  /// Callers ask for the add/edit PIN before opening this page.
  Future<void> _loadData() async {
    if (isEditing) {
      await _loadProductData();
    } else if (widget.initialName != null && widget.initialName!.isNotEmpty) {
      _nameController.text = widget.initialName!;
    }
    if (mounted) setState(() => _loaded = true);
  }

  Future<void> _loadProductData() async {
    final product = await ref
        .read(productRepositoryProvider)
        .getProductById(widget.productId!);

    if (product != null && mounted) {
      setState(() {
        _original = product;
        _loadedStock = product.stock;
        _nameController.text = product.name;
        _priceController.text =
            product.price > 0 ? product.price.toString() : '';
        _costPriceController.text = product.costPrice?.toString() ?? '';
        _stockController.text = product.stock.toString();
        _barcodeController.text = product.barcode ?? '';
        _selectedCategory = product.category;
        _supplierController.text = product.supplier ?? '';
        _packages = List.from(product.packages);
        _computedLoose = product.looseStock;
        // Counts that do not add up to the stock (saved by an older app
        // version) are refitted first, so editing a package can never turn
        // them into extra stock.
        if (totalBaseUnitsStock(product) != product.stock) _autoDistribute();
      });
    }
  }

  bool get _hasPackages => _packages.isNotEmpty;

  /// Fits the package counts to the total in the stock field: loose units
  /// make up the difference, and when the counted packages exceed the
  /// total the smallest are opened. `loose + Σ packages = stock` always.
  /// The distribution preview shows how many of each size the total
  /// could make; that figure is display only.
  void _autoDistribute() {
    final total = int.tryParse(_stockController.text.trim()) ?? 0;
    final fitted = ProductRepository.withStock(
      Product(id: '', name: '', price: 0, stock: 0, packages: _packages),
      total,
    );
    _packages = fitted.packages;
    _computedLoose = fitted.looseStock;
  }

  Future<void> _saveProduct() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }

    if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit)) {
      return;
    }

    final unitPrice = double.tryParse(_priceController.text.trim());
    if (_hasPackages) {
      final needsUnitOrFixed = unitPrice == null || unitPrice <= 0;
      if (needsUnitOrFixed) {
        for (final p in _packages) {
          if (p.packagePrice == null) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: const Text(
                    'Enter a unit price, or set a fixed price on every package.',
                  ),
                  backgroundColor: context.appExtras.danger,
                ),
              );
            }
            return;
          }
        }
      }
    }

    if (_barcodeController.text.isNotEmpty) {
      final barcodeExists =
          await ref.read(productNotifierProvider.notifier).barcodeExists(
                _barcodeController.text,
                excludeId: widget.productId,
              );

      if (barcodeExists) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text('A product with this barcode already exists'),
              backgroundColor: context.appExtras.danger,
            ),
          );
        }
        return;
      }
    }

    setState(() {
      _isLoading = true;
    });

    try {
      final totalStock = int.tryParse(_stockController.text.trim()) ?? 0;

      final parsedSelling = double.tryParse(_priceController.text.trim());
      final sellingPrice = _hasPackages
          ? (parsedSelling != null && parsedSelling > 0 ? parsedSelling : 0.0)
          : (parsedSelling ?? 0);

      final original = _original;
      final product = Product(
        id: original?.id ?? widget.productId ?? const Uuid().v4(),
        name: _nameController.text.trim(),
        price: sellingPrice,
        stock: totalStock,
        looseStock: _computedLoose,
        category: _selectedCategory,
        barcode:
            _barcodeController.text.isEmpty ? null : _barcodeController.text,
        costPrice: _costPriceController.text.isEmpty
            ? null
            : double.parse(_costPriceController.text),
        supplier:
            _supplierController.text.isEmpty ? null : _supplierController.text,
        sku: original?.sku,
        description: original?.description,
        packages: _packages,
        createdAt: original?.createdAt,
      );

      final notifier = ref.read(productNotifierProvider.notifier);
      final ok = isEditing
          ? await notifier.updateProduct(
              product,
              keepStock: totalStock == _loadedStock,
            )
          : await notifier.addProduct(product);

      if (!mounted) return;
      if (!ok) {
        _showError(isEditing
            ? 'The product could not be saved. Try again.'
            : 'The product could not be added. Try again.');
        return;
      }
      // A new price goes on the last Sold receipt too.
      final repriced =
          original != null && await repriceAfterEdit(ref, original, product);
      if (!mounted) return;
      if (repriced) refreshStock(ref);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(repriced
              ? 'Product and Sold receipt updated'
              : isEditing
                  ? 'Product updated'
                  : 'Product added'),
        ),
      );
      context.pop();
    } catch (e) {
      if (mounted) _showError('Error: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  /// "New category…": asks for a name, creates the category (the same
  /// licence gate and PIN as the Categories page) and selects it. A name
  /// that already exists is simply selected.
  Future<void> _createCategory() async {
    final previous = _selectedCategory;
    void restore() {
      if (mounted) {
        setState(() {
          _selectedCategory = previous;
          _categoryFieldRev++;
        });
      }
    }

    if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit) ||
        !mounted) {
      restore();
      return;
    }
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.addCategory),
      title: 'Add Category',
      subtitle: 'Enter PIN to add a category',
    );
    if (!allowed || !mounted) {
      restore();
      return;
    }
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _NewCategoryDialog(),
    );
    if (name == null || name.isEmpty || !mounted) {
      restore();
      return;
    }

    // Ask the repository, not the provider: the provider may not have
    // loaded yet, and inserting a second entity with the same name would
    // leave a duplicate category.
    final lower = name.toLowerCase();
    String? chosen;
    try {
      final stored =
          await ref.read(categoryRepositoryProvider).getAllCategories();
      for (final c in stored) {
        if (c.name.toLowerCase() == lower) {
          chosen = c.name;
          break;
        }
      }
    } catch (_) {
      if (!mounted) return;
      _showError('Categories could not be read. Try again.');
      restore();
      return;
    }
    if (!mounted) return;
    // A name only used on products is picked as it is.
    if (chosen == null) {
      for (final c in ref.read(categoryChoicesProvider)) {
        if (c.toLowerCase() == lower) {
          chosen = c;
          break;
        }
      }
    }
    if (chosen == null) {
      final now = DateTime.now();
      final saved = await ref.read(categoriesListProvider.notifier).addCategory(
            Category(
              id: 'cat_${const Uuid().v4()}',
              name: name,
              icon: 'category',
              createdAt: now,
              updatedAt: now,
            ),
          );
      if (!mounted) return;
      if (!saved) {
        _showError('The category could not be added. Try again.');
        restore();
        return;
      }
      chosen = name;
    }
    setState(() {
      _selectedCategory = chosen;
      _categoryFieldRev++;
    });
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: context.appExtras.danger,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }
    ref.watch(moneyFormatProvider);

    // Categories from the Categories page (live, so one added there shows
    // at once) plus any still only named on products, so older values stay
    // selectable.
    final categories = mergeCategoryNames(
      ref.watch(categoryChoicesProvider),
      [
        if (_selectedCategory != null && _selectedCategory!.isNotEmpty)
          _selectedCategory!,
      ],
    );

    return Scaffold(
      appBar: AppBar(
        title: Text(isEditing ? 'Edit Product' : 'Add Product',
            style: const TextStyle(fontWeight: FontWeight.w600)),
        actions: [
          TextButton(
            onPressed: _isLoading ? null : _saveProduct,
            child: _isLoading
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('Save',
                    style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _buildSectionTitle('Basic Info'),
            _buildTextField(
              controller: _nameController,
              label: 'Product Name',
              validator: (v) => v == null || v.isEmpty ? 'Required' : null,
            ),
            const SizedBox(height: 24),
            _buildPackagesSection(context),
            const SizedBox(height: 24),
            _buildSectionTitle('Pricing & Stock'),
            Row(
              children: [
                Expanded(
                  child: _buildTextField(
                    controller: _priceController,
                    label: _hasPackages
                        ? 'Unit sell price (opt.)'
                        : 'Selling Price',
                    keyboardType: TextInputType.number,
                    onChanged: _onPriceFieldChanged,
                    validator: (v) {
                      if (!_hasPackages) {
                        if (v == null || v.isEmpty) return 'Required';
                        final value = double.tryParse(v);
                        if (value == null || value <= 0) {
                          return 'Enter a valid price';
                        }
                        return null;
                      }
                      if (v == null || v.isEmpty) return null;
                      final value = double.tryParse(v);
                      if (value == null || value < 0) {
                        return 'Enter a valid price';
                      }
                      return null;
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildTextField(
                    controller: _costPriceController,
                    label: _hasPackages
                        ? 'Unit cost price (opt.)'
                        : 'Cost Price',
                    keyboardType: TextInputType.number,
                    onChanged: _onPriceFieldChanged,
                    validator: (v) {
                      if (v == null || v.isEmpty) return null;
                      final value = double.tryParse(v);
                      if (value == null || value < 0) {
                        return 'Enter a valid cost';
                      }
                      return null;
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildTextField(
                    controller: _stockController,
                    label: 'Total units in stock',
                    keyboardType: TextInputType.number,
                    onChanged: _onStockChanged,
                    validator: (v) {
                      if (v == null || v.isEmpty) return 'Required';
                      final value = int.tryParse(v);
                      if (value == null || value < 0) {
                        return 'Enter a valid stock';
                      }
                      return null;
                    },
                  ),
                ),
              ],
            ),
            if (_hasPackages) ...[
              const SizedBox(height: 12),
              _buildDistributionDashboard(context),
            ],
            const SizedBox(height: 24),
            _buildSectionTitle('Category'),
            DropdownButtonFormField<String>(
                key: ValueKey('category-$_categoryFieldRev'),
                initialValue: _selectedCategory,
                decoration: const InputDecoration(labelText: 'Category'),
                hint: Text(
                    categories.isEmpty ? 'No categories yet' : 'No category'),
                items: [
                  if (_selectedCategory != null)
                    const DropdownMenuItem<String>(
                      value: null,
                      child: Text('No category'),
                    ),
                  for (final c in categories)
                    DropdownMenuItem(value: c, child: Text(c)),
                  const DropdownMenuItem<String>(
                    value: _newCategoryValue,
                    child: Row(
                      children: [
                        Icon(Icons.add, size: 18),
                        SizedBox(width: AppTokens.space1),
                        Text('New category…'),
                      ],
                    ),
                  ),
                ],
                onChanged: (v) {
                  if (v == _newCategoryValue) {
                    _createCategory();
                  } else {
                    setState(() => _selectedCategory = v);
                  }
                },
            ),
            const SizedBox(height: 24),
            _buildSectionTitle('Additional Details'),
            _buildTextField(
              controller: _barcodeController,
              label: 'Barcode (Optional)',
            ),
            const SizedBox(height: 16),
            _buildTextField(
              controller: _supplierController,
              label: 'Supplier',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPackagesSection(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppTokens.radiusM),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Packages (optional)',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Define alternate sell units. Units not counted in packages are kept as single units.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 16),
            if (_packages.isEmpty)
              _buildPackagesEmptyState(context)
            else
              ..._packages.asMap().entries.map((e) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _buildPackageTile(
                    context,
                    package: e.value,
                    index: e.key,
                  ),
                );
              }),
            const SizedBox(height: 4),
            OutlinedButton.icon(
              onPressed: () => _showPackageEditorDialog(),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('Add package'),
              style: OutlinedButton.styleFrom(
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPackagesEmptyState(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 14),
        child: Text(
          'No packages defined. Add one to sell by case, bundle, or other unit.',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.4,
          ),
        ),
      ),
    );
  }

  Widget _buildPackageTile(
    BuildContext context, {
    required ProductPackage package,
    required int index,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final sell = _packageSellPrice(package);
    final cost = _packageCostPrice(package);
    final margin = (cost != null && sell != null) ? (sell - cost) : null;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _showPackageEditorDialog(existing: package),
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        child: Ink(
          decoration: BoxDecoration(
            color: index.isEven ? cs.surface : cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(AppTokens.radiusS),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              package.name,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${package.unitsPerPackage} units / pkg',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      _buildPackagePricingRichText(
                        context,
                        sell: sell,
                        cost: cost,
                        margin: margin,
                      ),
                    ],
                  ),
                ),
                if (_hasPackages && package.packageCount > 0) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 52,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          '${package.packageCount}',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          'in stock',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.delete_outline, color: cs.onSurfaceVariant),
                  tooltip: 'Remove',
                  onPressed: () {
                    // Removing a package size keeps the stock: its packages
                    // become loose units.
                    setState(() {
                      _packages.removeWhere((x) => x.id == package.id);
                      _computedLoose +=
                          package.packageCount * package.unitsPerPackage;
                      _recomputeTotalFromPackages();
                    });
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPackagePricingRichText(
    BuildContext context, {
    required double? sell,
    required double? cost,
    required double? margin,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final baseStyle = theme.textTheme.bodySmall?.copyWith(
      color: cs.onSurfaceVariant,
      height: 1.35,
    );
    final spans = <InlineSpan>[
      TextSpan(
        text: sell != null ? 'Sell ${formatMoney(sell)}' : 'Sell —',
        style: baseStyle,
      ),
    ];
    if (cost != null) {
      spans.add(TextSpan(text: ' · ', style: baseStyle));
      spans.add(TextSpan(
        text: 'Cost ${formatMoney(cost)}',
        style: baseStyle,
      ));
    }
    if (margin != null) {
      spans.add(TextSpan(text: ' · ', style: baseStyle));
      spans.add(TextSpan(
        text: formatMoney(margin),
        style: baseStyle?.copyWith(
          color: margin < 0 ? cs.error : context.appExtras.success,
          fontWeight: FontWeight.w500,
        ),
      ));
      spans.add(TextSpan(text: ' margin', style: baseStyle));
    }
    return Text.rich(TextSpan(children: spans));
  }

  double? _packageSellPrice(ProductPackage p) {
    final unit = _draftUnitPrice;
    if (unit != null && unit > 0) {
      return sellingPriceForPackage(unitPrice: unit, pkg: p);
    }
    return p.packagePrice;
  }

  double? _packageCostPrice(ProductPackage p) {
    if (p.packageCostPrice != null) return p.packageCostPrice;
    final unit = _draftUnitCostPrice;
    if (unit != null && unit > 0) {
      return unit * p.unitsPerPackage;
    }
    return null;
  }

  Widget _buildDistributionDashboard(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final total = int.tryParse(_stockController.text.trim()) ?? 0;

    if (total <= 0) {
      return DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppTokens.radiusS),
          color: cs.surfaceContainerLow,
          border: Border.all(color: cs.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Text(
            'Enter total units in stock to see how many full packages of each size that quantity represents.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        color: cs.surfaceContainerLow,
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  'Distribution preview',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Text(
                  '$total units',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Each line is independent: full packages of that size that fit in the total.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            ..._packages.asMap().entries.map((e) {
              final p = e.value;
              final i = e.key;
              final u = p.unitsPerPackage;
              final pkgsFromTotal = u > 0 ? total ~/ u : 0;
              final remainderForPackSize = u > 0 ? total % u : total;
              final sell = _packageSellPrice(p);
              final cost = _packageCostPrice(p);
              final margin =
                  (sell != null && cost != null) ? sell - cost : null;
              final rowBg =
                  i.isEven ? cs.surface : cs.surfaceContainerHighest;
              return Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: rowBg,
                    borderRadius: BorderRadius.circular(AppTokens.radiusS),
                    border: Border.all(color: cs.outlineVariant),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                p.name,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '$pkgsFromTotal × $u units'
                                '${remainderForPackSize > 0 ? ' · $remainderForPackSize remainder' : ''}',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              if (sell != null || cost != null) ...[
                                const SizedBox(height: 2),
                                _buildDistRowPricing(
                                  context,
                                  sell: sell,
                                  cost: cost,
                                  margin: margin,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Text(
                          '$pkgsFromTotal',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  Widget _buildDistRowPricing(
    BuildContext context, {
    required double? sell,
    required double? cost,
    required double? margin,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final style = theme.textTheme.bodySmall?.copyWith(
      color: cs.onSurfaceVariant,
      fontSize: 11,
    );
    final parts = <InlineSpan>[];
    if (sell != null) {
      parts.add(TextSpan(text: 'Sell ${formatMoney(sell)}', style: style));
    }
    if (cost != null) {
      if (parts.isNotEmpty) parts.add(TextSpan(text: ' · ', style: style));
      parts.add(TextSpan(text: 'Cost ${formatMoney(cost)}', style: style));
    }
    if (margin != null) {
      if (parts.isNotEmpty) parts.add(TextSpan(text: ' · ', style: style));
      parts.add(TextSpan(
        text: '${formatMoney(margin)} margin',
        style: style?.copyWith(
          color: margin < 0 ? cs.error : context.appExtras.success,
          fontWeight: FontWeight.w500,
        ),
      ));
    }
    return Text.rich(TextSpan(children: parts));
  }

  double? get _draftUnitPrice =>
      double.tryParse(_priceController.text.trim());

  double? get _draftUnitCostPrice =>
      double.tryParse(_costPriceController.text.trim());

  Future<void> _showPackageEditorDialog({ProductPackage? existing}) async {
    final nameController = TextEditingController(text: existing?.name ?? '');
    final unitsController = TextEditingController(
      text: existing != null ? '${existing.unitsPerPackage}' : '',
    );
    final packagePriceController = TextEditingController(
      text: existing?.packagePrice?.toString() ?? '',
    );
    final packageCostPriceController = TextEditingController(
      text: existing?.packageCostPrice?.toString() ?? '',
    );
    final packageCountController = TextEditingController(
      text: existing != null ? '${existing.packageCount}' : '0',
    );
    final isEdit = existing != null;
    final currencyPrefix = ref.read(moneyFormatProvider).symbol;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isEdit ? 'Edit Package' : 'Add Package'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: 'Package name (e.g. 1/4 pack, Half pack)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: unitsController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Units per package',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: packagePriceController,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: 'Selling price (optional)',
                  helperText: 'Leave empty = unit price × units',
                  prefixText: '$currencyPrefix ',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: packageCostPriceController,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: 'Cost price (optional)',
                  helperText: 'What you pay for this package',
                  prefixText: '$currencyPrefix ',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: packageCountController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Number of packages (optional)',
                  helperText: 'Total units will be recalculated',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () {
              final name = nameController.text.trim();
              final units = int.tryParse(unitsController.text.trim());
              if (name.isEmpty || units == null || units < 1) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: const Text('Enter a valid name and units (≥ 1)'),
                    backgroundColor: context.appExtras.danger,
                  ),
                );
                return;
              }
              final priceRaw = packagePriceController.text.trim();
              double? pkgPrice;
              if (priceRaw.isNotEmpty) {
                pkgPrice = double.tryParse(priceRaw);
                if (pkgPrice == null || pkgPrice <= 0) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: const Text('Enter a valid package price or leave empty'),
                      backgroundColor: context.appExtras.danger,
                    ),
                  );
                  return;
                }
              }
              final costRaw = packageCostPriceController.text.trim();
              double? pkgCostPrice;
              if (costRaw.isNotEmpty) {
                pkgCostPrice = double.tryParse(costRaw);
                if (pkgCostPrice == null || pkgCostPrice < 0) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: const Text('Enter a valid cost price or leave empty'),
                      backgroundColor: context.appExtras.danger,
                    ),
                  );
                  return;
                }
              }
              final pkgCount = int.tryParse(
                packageCountController.text.trim(),
              );
              if (pkgCount != null && pkgCount < 0) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: const Text('Package count cannot be negative'),
                    backgroundColor: context.appExtras.danger,
                  ),
                );
                return;
              }
              final hasManualCount = pkgCount != null && pkgCount > 0;
              final existingId = existing?.id;
              setState(() {
                final pkg = ProductPackage(
                  id: existingId ?? const Uuid().v4(),
                  name: name,
                  unitsPerPackage: units,
                  packagePrice: pkgPrice,
                  packageCostPrice: pkgCostPrice,
                  packageCount: hasManualCount ? pkgCount : 0,
                );
                if (isEdit && existingId != null) {
                  final i = _packages.indexWhere((x) => x.id == existingId);
                  if (i >= 0) {
                    _packages[i] = pkg;
                  }
                } else {
                  _packages.add(pkg);
                }
                // A typed count (0 included) changes the total by the
                // difference against the old count; loose units stay. With
                // the count left empty the total stays and the buckets are
                // refitted to it.
                if (pkgCount != null) {
                  _recomputeTotalFromPackages();
                } else {
                  _autoDistribute();
                }
              });
              Navigator.pop(ctx);
            },
            child: Text(isEdit ? 'Save' : 'Add'),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Text(
        title,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
      ),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required String label,
    TextInputType? keyboardType,
    String? Function(String?)? validator,
    Widget? suffixIcon,
    ValueChanged<String>? onChanged,
  }) {
    return TextFormField(
      controller: controller,
      keyboardType: keyboardType,
      validator: validator,
      onChanged: onChanged,
      decoration: InputDecoration(
        labelText: label,
        suffixIcon: suffixIcon,
      ),
    );
  }
}

class _NewCategoryDialog extends StatefulWidget {
  const _NewCategoryDialog();

  @override
  State<_NewCategoryDialog> createState() => _NewCategoryDialogState();
}

class _NewCategoryDialogState extends State<_NewCategoryDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final name = _controller.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New category'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textCapitalization: TextCapitalization.words,
        onSubmitted: (_) => _save(),
        decoration: const InputDecoration(labelText: 'Name'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Add')),
      ],
    );
  }
}
