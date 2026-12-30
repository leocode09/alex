import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_search_field.dart';
import '../../../models/license_policy.dart';
import '../../../models/product.dart';
import '../../../providers/category_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../services/pin_service.dart';
import '../../../services/product_popularity.dart';
import '../../../utils/money_format.dart';
import '../inventory/widgets/stock_invoice_access.dart';

class ProductCatalogPage extends ConsumerStatefulWidget {
  const ProductCatalogPage({super.key});

  @override
  ConsumerState<ProductCatalogPage> createState() => _ProductCatalogPageState();
}

class _ProductCatalogPageState extends ConsumerState<ProductCatalogPage> {
  final _searchController = TextEditingController();
  /// Best sellers first by default (search results too).
  String _sortBy = 'popular';

  // Memoized sort result: re-cloning and re-sorting the full list on every
  // build is wasted work when neither the list nor the sort mode changed.
  List<Product>? _sortInput;
  String? _sortInputMode;
  ProductPopularity? _sortPopularity;
  List<Product>? _sortResult;

  @override
  void initState() {
    super.initState();
    // The query lives in a provider that outlives this page: show it, so
    // the list is never filtered by text the user cannot see.
    _searchController.text = ref.read(searchQueryProvider);
  }

  // AppSearchField debounces typing, so only the settled query refilters.
  void _onSearchChanged(String query) {
    ref.read(searchQueryProvider.notifier).state = query;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<Product> _sortProducts(
    List<Product> products,
    ProductPopularity popularity,
  ) {
    if (identical(products, _sortInput) &&
        _sortBy == _sortInputMode &&
        (_sortBy != 'popular' || identical(popularity, _sortPopularity)) &&
        _sortResult != null) {
      return _sortResult!;
    }
    var sorted = List<Product>.from(products);
    if (_sortBy == 'popular') {
      sorted = popularity.sort(sorted, ref.read(searchQueryProvider));
    } else if (_sortBy == 'name') {
      sorted.sort((a, b) => a.name.compareTo(b.name));
    } else if (_sortBy == 'stock') {
      sorted.sort((a, b) => a.stock.compareTo(b.stock));
    } else if (_sortBy == 'price') {
      sorted.sort((a, b) => a.price.compareTo(b.price));
    }
    _sortInput = products;
    _sortInputMode = _sortBy;
    _sortPopularity = popularity;
    _sortResult = sorted;
    return sorted;
  }

  @override
  Widget build(BuildContext context) {
    final filteredProductsAsync = ref.watch(filteredProductsProvider);
    ref.watch(moneyFormatProvider);
    final categories = ref.watch(categoryChoicesProvider);
    final selectedCategory = ref.watch(selectedCategoryProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Inventory',
            style: TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
        actions: [
          // Straight to what is in the store, what came in and what sold.
          StockReceiptsEntry(
            child: IconButton(
              icon: const Icon(Icons.receipt_long_outlined),
              tooltip: 'Stock receipts',
              onPressed: () => StockInvoiceAccess.open(context),
            ),
          ),
          // No PIN to open: every change on that page asks for it.
          IconButton(
            icon: const Icon(Icons.add_box_outlined),
            tooltip: 'Restock & Variance',
            onPressed: () => context.push('/inventory'),
          ),
          IconButton(
            icon: const Icon(Icons.category_outlined),
            tooltip: 'Manage Categories',
            onPressed: () async {
              if (await PinProtection.requirePinIfNeeded(
                context,
                isRequired: () => PinService().isPinRequired(PinKeys.viewCategories),
                title: 'Categories Access',
                subtitle: 'Enter PIN to access categories',
              )) {
                if (!context.mounted) {
                  return;
                }
                context.push('/categories');
              }
            },
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.sort),
            onSelected: (value) => setState(() => _sortBy = value),
            itemBuilder: (context) => [
              const PopupMenuItem(
                  value: 'popular', child: Text('Best sellers')),
              const PopupMenuItem(value: 'name', child: Text('Name')),
              const PopupMenuItem(value: 'stock', child: Text('Stock')),
              const PopupMenuItem(value: 'price', child: Text('Price')),
            ],
          ),
          const SizedBox(width: 8),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () async {
          if (await PinProtection.requirePinIfNeeded(
            context,
            isRequired: () => PinService().isPinRequired(PinKeys.addProduct),
            title: 'Add Product',
            subtitle: 'Enter PIN to add a product',
          )) {
            if (!context.mounted) {
              return;
            }
            context.push('/products/add');
          }
        },
        tooltip: 'Add product',
        child: const Icon(Icons.add),
      ),
      body: Column(
        children: [
          // Search & Filter
          Padding(
            padding: const EdgeInsets.fromLTRB(AppTokens.space3,
                AppTokens.space3, AppTokens.space3, AppTokens.space2),
            child: AppSearchField(
              controller: _searchController,
              hintText: 'Search inventory…',
              onChanged: _onSearchChanged,
            ),
          ),
          if (categories.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding:
                    const EdgeInsets.symmetric(horizontal: AppTokens.space3),
                children: [
                  for (final category in [null, ...categories])
                    Padding(
                      padding: const EdgeInsets.only(right: AppTokens.space1),
                      child: ChoiceChip(
                        label: Text(category ?? 'All'),
                        selected: category == null
                            ? selectedCategory == null ||
                                selectedCategory.isEmpty
                            : selectedCategory == category,
                        onSelected: (_) => ref
                            .read(selectedCategoryProvider.notifier)
                            .state = category,
                      ),
                    ),
                ],
              ),
            ),

          // Product List
          Expanded(
            child: filteredProductsAsync.when(
              data: (products) {
                final sortedProducts = _sortProducts(
                  products,
                  ref.watch(productPopularityProvider).valueOrNull ??
                      ProductPopularity.empty,
                );
                if (sortedProducts.isEmpty) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.inventory_2_outlined,
                            size: 48, color: context.appExtras.muted),
                        const SizedBox(height: AppTokens.space3),
                        Text('No products found',
                            style: TextStyle(color: context.appExtras.muted)),
                        const SizedBox(height: 24),
                        ElevatedButton.icon(
                          onPressed: () async {
                            final searchQuery = _searchController.text.trim();
                            if (await PinProtection.requirePinIfNeeded(
                              context,
                              isRequired: () =>
                                  PinService().isPinRequired(PinKeys.addProduct),
                              title: 'Add Product',
                              subtitle: 'Enter PIN to add a product',
                            )) {
                              if (!context.mounted) {
                                return;
                              }
                              if (searchQuery.isNotEmpty) {
                                context.push(
                                    '/products/add?name=${Uri.encodeComponent(searchQuery)}');
                              } else {
                                context.push('/products/add');
                              }
                            }
                          },
                          icon: const Icon(Icons.add),
                          label: const Text('Create Product'),
                          style: ElevatedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 24, vertical: 12),
                          ),
                        ),
                      ],
                    ),
                  );
                }
                return ListView.separated(
                  padding: const EdgeInsets.only(bottom: 80),
                  itemCount: sortedProducts.length,
                  separatorBuilder: (_, __) =>
                      const Divider(height: 1, indent: 16, endIndent: 16),
                  itemBuilder: (context, index) {
                    final product = sortedProducts[index];
                    return Dismissible(
                      key: Key(product.id),
                      direction: DismissDirection.endToStart,
                      background: Container(
                        color: context.appExtras.danger,
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.only(right: 20),
                        child: Icon(Icons.delete,
                            color: Theme.of(context).colorScheme.onError),
                      ),
                      confirmDismiss: (direction) async {
                        if (!await LicenseGate.ensure(
                          context,
                          FeatureKey.inventoryEdit,
                        )) {
                          return false;
                        }
                        if (!context.mounted) {
                          return false;
                        }
                        final canDelete =
                            await PinProtection.requirePinIfNeeded(
                          context,
                          isRequired: () =>
                              PinService().isPinRequired(PinKeys.deleteProduct),
                          title: 'Delete Product',
                          subtitle: 'Enter PIN to delete a product',
                        );
                        if (!canDelete) {
                          return false;
                        }
                        if (!context.mounted) {
                          return false;
                        }
                        final confirmed = await showDialog<bool>(
                          context: context,
                          builder: (dialogContext) => AlertDialog(
                            title: const Text('Delete product?'),
                            content: Text(
                                'Delete ${product.name}? Past receipts keep their lines.'),
                            actions: [
                              TextButton(
                                onPressed: () =>
                                    Navigator.pop(dialogContext, false),
                                child: const Text('Cancel'),
                              ),
                              TextButton(
                                onPressed: () =>
                                    Navigator.pop(dialogContext, true),
                                style: TextButton.styleFrom(
                                    foregroundColor:
                                        dialogContext.appExtras.danger),
                                child: const Text('Delete'),
                              ),
                            ],
                          ),
                        );
                        if (confirmed != true || !context.mounted) {
                          return false;
                        }
                        // Delete before the row leaves the tree: a failed
                        // delete keeps the row instead of leaving a
                        // dismissed Dismissible behind.
                        final deleted = await ref
                            .read(productNotifierProvider.notifier)
                            .deleteProduct(product.id);
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(deleted
                                  ? '${product.name} deleted'
                                  : 'Failed to delete ${product.name}'),
                            ),
                          );
                        }
                        return deleted;
                      },
                      child: ListTile(
                        onTap: () async {
                          if (await PinProtection.requirePinIfNeeded(
                            context,
                            isRequired: () => PinService()
                                .isPinRequired(PinKeys.viewProductDetails),
                            title: 'Product Details',
                            subtitle: 'Enter PIN to view product details',
                          )) {
                            if (!context.mounted) {
                              return;
                            }
                            context.push('/products/${product.id}',
                                extra: product);
                          }
                        },
                        leading: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: context.appExtras.panelAlt,
                            borderRadius:
                                BorderRadius.circular(AppTokens.radiusS),
                          ),
                          child: Icon(Icons.inventory_2_outlined,
                              size: 20, color: context.appExtras.muted),
                        ),
                        title: Text(product.name,
                            style:
                                const TextStyle(fontWeight: FontWeight.w500)),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const SizedBox(height: 2),
                            Text(
                              'Stock: ${product.stock}${product.category != null ? ' · ${product.category}' : ''}',
                              style: TextStyle(
                                  color: context.appExtras.muted,
                                  fontSize: 12),
                            ),
                            if (product.packages.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Wrap(
                                  spacing: 4,
                                  runSpacing: 4,
                                  children: product.packages.map((p) {
                                    final sell = sellingPriceForPackage(
                                        unitPrice: product.price, pkg: p);
                                    return Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: context.appExtras.panelAlt,
                                        border: Border.all(
                                            color: context.appExtras.border,
                                            width: AppTokens.border),
                                        borderRadius: BorderRadius.circular(
                                            AppTokens.radiusS),
                                      ),
                                      child: Text(
                                        '${p.name} (${p.unitsPerPackage}u) '
                                        '${formatMoney(sell)}',
                                        style: const TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w500),
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                          ],
                        ),
                        trailing: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              product.price > 0
                                  ? formatMoney(product.price)
                                  : '—',
                              style:
                                  const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            if (product.costPrice != null &&
                                product.price > 0)
                              Text(
                                formatSignedMoney(
                                    product.price - product.costPrice!),
                                style: TextStyle(
                                  color:
                                      (product.price - product.costPrice!) >= 0
                                          ? context.appExtras.success
                                          : context.appExtras.danger,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (err, stack) => Center(child: Text('Error: $err')),
              skipLoadingOnReload: true,
              skipLoadingOnRefresh: true,
            ),
          ),
        ],
      ),
    );
  }
}

/// A margin with its sign in front: `+$2.00`, `−$2.00` (never `+$-2.00`).
String formatSignedMoney(num value) =>
    '${value < 0 ? '−' : '+'}${formatMoney(value.abs())}';
