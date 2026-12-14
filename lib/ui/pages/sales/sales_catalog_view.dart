import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../helpers/pin_protection.dart';
import '../../../models/product.dart';
import '../../../providers/category_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../services/pin_service.dart';
import '../../../services/product_popularity.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_search_field.dart';
import 'catalog_entry.dart';
import 'sales_cart.dart';

/// Products tab of the Sales page: search (name, barcode, SKU), category
/// chips and a grid of cards; tap adds one, long-press removes the line.
class SalesCatalogView extends ConsumerStatefulWidget {
  const SalesCatalogView({super.key, required this.cart});

  final SalesCart cart;

  @override
  ConsumerState<SalesCatalogView> createState() => _SalesCatalogViewState();
}

class _SalesCatalogViewState extends ConsumerState<SalesCatalogView>
    with AutomaticKeepAliveClientMixin {
  final _searchController = TextEditingController();
  String _query = '';
  String _selectedCategory = 'All';

  // Filtering + package expansion only reruns when the products list
  // instance, the query or the category changes.
  List<Product>? _cacheProducts;
  ProductPopularity? _cachePopularity;
  String? _cacheQuery;
  String? _cacheCategory;
  List<CatalogEntry>? _cache;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// 'All' plus the shop's categories (from the Categories page and from
  /// products). Falls back to 'All' when the selected one disappears.
  List<String> _categories() {
    final names = ref.watch(categoryChoicesProvider);
    if (_selectedCategory != 'All' && !names.contains(_selectedCategory)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _selectedCategory = 'All');
      });
    }
    return ['All', ...names];
  }

  /// Matching products, best sellers first (also in search results), each
  /// expanded into its cards.
  List<CatalogEntry> _entries(
    List<Product> products,
    ProductPopularity popularity,
  ) {
    final cached = _cache;
    if (cached != null &&
        identical(_cacheProducts, products) &&
        identical(_cachePopularity, popularity) &&
        _cacheQuery == _query &&
        _cacheCategory == _selectedCategory) {
      return cached;
    }
    final entries = buildCatalogEntries(popularity.sort(
      products.where((p) =>
          (_selectedCategory == 'All' || p.category == _selectedCategory) &&
          productMatchesQuery(p, _query)),
      _query,
    ));
    _cacheProducts = products;
    _cachePopularity = popularity;
    _cacheQuery = _query;
    _cacheCategory = _selectedCategory;
    _cache = entries;
    return entries;
  }

  void _add(CatalogEntry entry) {
    if (widget.cart.add(entry.product, package: entry.package)) {
      HapticFeedback.lightImpact();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Not enough stock for ${entry.product.name}')),
      );
    }
  }

  void _remove(CatalogEntry entry) {
    widget.cart.removeEntry(entry.product.id, entry.package?.id);
    HapticFeedback.mediumImpact();
  }

  Future<void> _createProduct() async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.addProduct),
      title: 'Add Product',
      subtitle: 'Enter PIN to add a product',
    );
    if (!allowed || !mounted) return;
    final name = _searchController.text.trim();
    context.push(name.isEmpty
        ? '/products/add'
        : '/products/add?name=${Uri.encodeComponent(name)}');
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final productsAsync = ref.watch(productsProvider);
    ref.watch(moneyFormatProvider);
    final extras = context.appExtras;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(AppTokens.space3),
          child: AppSearchField(
            controller: _searchController,
            hintText: 'Search name, barcode or SKU',
            onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
          ),
        ),
        SizedBox(
          height: 40,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: AppTokens.space3),
            children: [
              for (final category in _categories())
                Padding(
                  padding: const EdgeInsets.only(right: AppTokens.space2),
                  child: ChoiceChip(
                    label: Text(category),
                    selected: _selectedCategory == category,
                    onSelected: (selected) {
                      if (selected) {
                        setState(() => _selectedCategory = category);
                      }
                    },
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: AppTokens.space2),
        Expanded(
          child: productsAsync.when(
            skipLoadingOnReload: true,
            skipLoadingOnRefresh: true,
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (err, _) => Center(child: Text('Error: $err')),
            data: (products) {
              final entries = _entries(
                products,
                ref.watch(productPopularityProvider).valueOrNull ??
                    ProductPopularity.empty,
              );
              if (entries.isEmpty) {
                return Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.inventory_2_outlined,
                          size: 48, color: extras.borderStrong),
                      const SizedBox(height: AppTokens.space3),
                      Text('No products found',
                          style: TextStyle(color: extras.muted)),
                      const SizedBox(height: AppTokens.space4),
                      FilledButton.icon(
                        onPressed: _createProduct,
                        icon: const Icon(Icons.add),
                        label: const Text('Create Product'),
                      ),
                    ],
                  ),
                );
              }
              return ListenableBuilder(
                listenable: widget.cart,
                builder: (context, _) => GridView.builder(
                  padding: const EdgeInsets.all(AppTokens.space3),
                  gridDelegate:
                      const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    childAspectRatio: 0.75,
                    crossAxisSpacing: AppTokens.space3,
                    mainAxisSpacing: AppTokens.space3,
                  ),
                  itemCount: entries.length,
                  itemBuilder: (context, index) {
                    final entry = entries[index];
                    return _CatalogCard(
                      entry: entry,
                      inCart: widget.cart
                          .quantityOf(entry.product.id, entry.package?.id),
                      onTap: () => _add(entry),
                      onLongPress: () => _remove(entry),
                    );
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _CatalogCard extends StatelessWidget {
  const _CatalogCard({
    required this.entry,
    required this.inCart,
    required this.onTap,
    required this.onLongPress,
  });

  final CatalogEntry entry;
  final int inCart;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final extras = context.appExtras;
    final selected = inCart > 0;
    final pkg = entry.package;
    final stockLow = entry.sellableCount <= 0;

    return Material(
      color: extras.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        side: BorderSide(
          color: selected ? colors.primary : extras.border,
          width: selected ? 2 : AppTokens.border,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: ColoredBox(
                    color: selected ? extras.accentSoft : extras.panelAlt,
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.inventory_2_outlined,
                            size: 32,
                            color: selected ? colors.primary : extras.borderStrong,
                          ),
                          if (entry.isPackage)
                            Text(
                              '×${pkg!.unitsPerPackage}',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: colors.primary,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(AppTokens.space2),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.product.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontWeight: FontWeight.w500, fontSize: 12),
                      ),
                      if (pkg != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          pkg.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: entry.isSingle ? extras.muted : colors.primary,
                          ),
                        ),
                      ],
                      const SizedBox(height: 2),
                      Text(
                        formatMoney(entry.price),
                        style: const TextStyle(
                            fontWeight: FontWeight.w700, fontSize: 11),
                      ),
                      Text(
                        entry.stockLabel,
                        style: TextStyle(
                          color: stockLow ? extras.danger : extras.muted,
                          fontSize: 10,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (selected)
              Positioned(
                top: AppTokens.space2,
                right: AppTokens.space2,
                child: Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: colors.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '$inCart',
                    style: TextStyle(
                      color: colors.onPrimary,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
