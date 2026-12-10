import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../../models/license_policy.dart';
import '../../../models/product.dart';
import '../../../providers/product_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../services/pin_service.dart';

class ProductCatalogPage extends ConsumerStatefulWidget {
  const ProductCatalogPage({super.key});

  @override
  ConsumerState<ProductCatalogPage> createState() => _ProductCatalogPageState();
}

class _ProductCatalogPageState extends ConsumerState<ProductCatalogPage> {
  final _searchController = TextEditingController();
  String _sortBy = 'name';
  Timer? _searchDebounce;

  // Memoized sort result: re-cloning and re-sorting the full list on every
  // build is wasted work when neither the list nor the sort mode changed.
  List<Product>? _sortInput;
  String? _sortInputMode;
  List<Product>? _sortResult;

  @override
  void initState() {
    super.initState();
    // The query lives in a provider that outlives this page: show it, so
    // the list is never filtered by text the user cannot see.
    _searchController.text = ref.read(searchQueryProvider);
    _searchController.addListener(() {
      // Debounce so each keystroke doesn't trigger a full refilter + list
      // rebuild; only the settled query is pushed to the provider.
      _searchDebounce?.cancel();
      _searchDebounce = Timer(const Duration(milliseconds: 250), () {
        if (!mounted) return;
        ref.read(searchQueryProvider.notifier).state = _searchController.text;
      });
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  List<Product> _sortProducts(List<Product> products) {
    if (identical(products, _sortInput) &&
        _sortBy == _sortInputMode &&
        _sortResult != null) {
      return _sortResult!;
    }
    final sorted = List<Product>.from(products);
    if (_sortBy == 'name') {
      sorted.sort((a, b) => a.name.compareTo(b.name));
    } else if (_sortBy == 'stock') {
      sorted.sort((a, b) => a.stock.compareTo(b.stock));
    } else if (_sortBy == 'price') {
      sorted.sort((a, b) => a.price.compareTo(b.price));
    }
    _sortInput = products;
    _sortInputMode = _sortBy;
    _sortResult = sorted;
    return sorted;
  }

  @override
  Widget build(BuildContext context) {
    final filteredProductsAsync = ref.watch(filteredProductsProvider);
    final categoriesAsync = ref.watch(categoriesProvider);
    final selectedCategory = ref.watch(selectedCategoryProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Inventory',
            style: TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
        actions: [
          // Straight to the day-by-day stock counts (it used to be two
          // screens deep: Restock Inventory → Daily Stock Sheet).
          IconButton(
            icon: const Icon(Icons.table_chart_outlined),
            tooltip: 'Daily Stock Sheet',
            onPressed: () => context.push('/inventory/stock-sheet'),
          ),
          IconButton(
            icon: const Icon(Icons.add_box_outlined),
            tooltip: 'Restock & Variance',
            onPressed: () async {
              final allowed = await PinProtection.requirePinIfNeeded(
                context,
                isRequired: () => PinService().isPinRequired(PinKeys.adjustStock),
                title: 'Adjust Stock',
                subtitle: 'Enter PIN to adjust stock levels',
              );
              if (!allowed) {
                return;
              }
              if (!context.mounted) {
                return;
              }
              context.push('/inventory');
            },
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
        child: const Icon(Icons.add, color: Colors.white),
      ),
      body: Column(
        children: [
          // Search & Filter
          Padding(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              children: [
                TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: 'Search inventory...',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    contentPadding:
                        const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(color: Colors.grey[300]!),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(color: Colors.grey[300]!),
                    ),
                    filled: true,
                    fillColor: Colors.grey[50],
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 32,
                  child: categoriesAsync.when(
                    data: (categories) {
                      final allCategories = ['All', ...categories];
                      return ListView.builder(
                        scrollDirection: Axis.horizontal,
                        itemCount: allCategories.length,
                        itemBuilder: (context, index) {
                          final category = allCategories[index];
                          final isSelected = category == 'All'
                              ? selectedCategory == null ||
                                  selectedCategory.isEmpty
                              : selectedCategory == category;

                          return Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: InkWell(
                              onTap: () {
                                if (category == 'All') {
                                  ref
                                      .read(selectedCategoryProvider.notifier)
                                      .state = null;
                                } else {
                                  ref
                                      .read(selectedCategoryProvider.notifier)
                                      .state = category;
                                }
                              },
                              borderRadius: BorderRadius.circular(16),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 6),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? Theme.of(context).colorScheme.primary
                                      : Colors.white,
                                  border: Border.all(
                                      color: isSelected
                                          ? Theme.of(context)
                                              .colorScheme
                                              .primary
                                          : Colors.grey[300]!),
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                child: Text(
                                  category,
                                  style: TextStyle(
                                    color: isSelected
                                        ? Colors.white
                                        : Colors.black,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      );
                    },
                    loading: () => const SizedBox(),
                    error: (_, __) => const SizedBox(),
                    skipLoadingOnReload: true,
                    skipLoadingOnRefresh: true,
                  ),
                ),
              ],
            ),
          ),

          // Product List
          Expanded(
            child: filteredProductsAsync.when(
              data: (products) {
                final sortedProducts = _sortProducts(products);
                if (sortedProducts.isEmpty) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.inventory_2_outlined,
                            size: 48, color: Colors.grey[300]),
                        const SizedBox(height: 16),
                        Text('No products found',
                            style: TextStyle(color: Colors.grey[500])),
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
                        child: const Icon(Icons.delete, color: Colors.white),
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
                            color: Colors.grey[100],
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Icon(Icons.inventory_2_outlined,
                              size: 20, color: Colors.grey),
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
                                  color: Colors.grey[500], fontSize: 12),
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
                                        color: Colors.blue[50],
                                        borderRadius:
                                            BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        '${p.name} (${p.unitsPerPackage}u) \$${sell.toStringAsFixed(2)}',
                                        style: TextStyle(
                                            color: Colors.blue[800],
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
                                  ? '\$${product.price.toStringAsFixed(2)}'
                                  : '—',
                              style:
                                  const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            if (product.costPrice != null &&
                                product.price > 0)
                              Text(
                                '+\$${(product.price - product.costPrice!).toStringAsFixed(2)}',
                                style: TextStyle(
                                  color:
                                      (product.price - product.costPrice!) > 0
                                          ? Colors.green[700]
                                          : Colors.red[700],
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
