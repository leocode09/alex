import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/inventory_movement.dart';
import '../models/product.dart';
import '../models/sale.dart';
import '../repositories/product_repository.dart';
import '../services/data_sync_triggers.dart';
import '../services/product_popularity.dart';
import 'inventory_movement_provider.dart';
import 'sale_provider.dart';
import '../models/sync_data.dart';
import 'sync_events_provider.dart';

// Repository provider
final productRepositoryProvider = Provider<ProductRepository>((ref) {
  return ProductRepository();
});

// Products list provider — the single source of truth for the product list.
// Every derived provider below computes from this one shared list instead of
// issuing its own repository read (which decodes the whole collection).
final productsProvider = FutureProvider<List<Product>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.products));
  final repository = ref.watch(productRepositoryProvider);
  return repository.getAllProducts();
});

// Single product provider
final productProvider =
    FutureProvider.family<Product?, String>((ref, id) async {
  final products = await ref.watch(productsProvider.future);
  for (final p in products) {
    if (p.id == id) return p;
  }
  return null;
});

// Category names that appear on products (legacy values and categories
// typed before the Categories page existed).
final categoriesProvider = FutureProvider<List<String>>((ref) async {
  final products = await ref.watch(productsProvider.future);
  final categories = products
      .where((p) => p.category != null && p.category!.isNotEmpty)
      .map((p) => p.category!)
      .toSet()
      .toList()
    ..sort();
  return categories;
});

/// Best sellers from the stock movement log (see [ProductPopularity]): the
/// order of the Sales grid, the Inventory catalog and product searches.
/// Recomputed when the log changes (after a checkout or a sync).
final productPopularityProvider =
    FutureProvider<ProductPopularity>((ref) async {
  final movements = await ref.watch(inventoryMovementsProvider.future);
  return ProductPopularity.fromMovements(movements, now: DateTime.now());
});

// Selected category state provider
final selectedCategoryProvider = StateProvider<String?>((ref) => null);

// Search query state provider
final searchQueryProvider = StateProvider<String>((ref) => '');

// Filtered products provider (combines search and category filter). Search
// uses the shared [productMatchesQuery]: name, barcode, SKU or category.
final filteredProductsProvider = FutureProvider<List<Product>>((ref) async {
  final selectedCategory = ref.watch(selectedCategoryProvider);
  final searchQuery = ref.watch(searchQueryProvider);
  final products = await ref.watch(productsProvider.future);
  final hasCategory = selectedCategory != null && selectedCategory.isNotEmpty;
  if (searchQuery.trim().isEmpty && !hasCategory) return products;
  return products
      .where((p) =>
          (!hasCategory || p.category == selectedCategory) &&
          productMatchesQuery(p, searchQuery))
      .toList();
});

/// One line of a sale that sold a given product.
class ProductSaleLine {
  final Sale sale;
  final SaleItem item;

  const ProductSaleLine({required this.sale, required this.item});
}

/// Every sale line of a product, newest first. Computed once per sales-list
/// change (not in build), and dropped when the details page closes.
final productSaleLinesProvider = FutureProvider.autoDispose
    .family<List<ProductSaleLine>, String>((ref, productId) async {
  final sales = await ref.watch(salesProvider.future);
  return productSaleLines(sales, productId);
});

/// Pure helper behind [productSaleLinesProvider].
List<ProductSaleLine> productSaleLines(List<Sale> sales, String productId) {
  final lines = <ProductSaleLine>[];
  for (final sale in sales) {
    for (final item in sale.items) {
      if (item.productId == productId) {
        lines.add(ProductSaleLine(sale: sale, item: item));
      }
    }
  }
  lines.sort((a, b) => b.sale.createdAt.compareTo(a.sale.createdAt));
  return lines;
}

// ---------------------------------------------------------------------------
// Inventory page derived providers — keep the fold/sort work out of build().
// ---------------------------------------------------------------------------

/// Sum of stock across every product.
final inventoryTotalUnitsProvider = FutureProvider<int>((ref) async {
  final products = await ref.watch(productsProvider.future);
  return products.fold<int>(0, (sum, p) => sum + p.stock);
});

/// Products with 0 < stock <= 20, sorted by stock ascending.
final inventoryLowStockItemsProvider =
    FutureProvider<List<Product>>((ref) async {
  final products = await ref.watch(productsProvider.future);
  final lowStock = products.where((p) => StockLevels.isLow(p.stock)).toList()
    ..sort((a, b) => a.stock.compareTo(b.stock));
  return lowStock;
});

/// Products with no stock (zero or negative), sorted by name.
final inventoryOutOfStockItemsProvider =
    FutureProvider<List<Product>>((ref) async {
  final products = await ref.watch(productsProvider.future);
  final outOfStock = products.where((p) => StockLevels.isOut(p.stock)).toList()
    ..sort((a, b) => a.name.compareTo(b.name));
  return outOfStock;
});

/// Variance stats over every variance of the last 7 days (not just the
/// newest 200: a shop counting its whole shelf daily logs far more).
final recentInventoryVarianceStatsProvider =
    FutureProvider<InventoryVarianceStats>((ref) async {
  final movements = await ref.watch(allInventoryVariancesProvider.future);
  final sevenDaysAgo = DateTime.now().subtract(const Duration(days: 7));
  final recent = movements
      .where((movement) => !movement.createdAt.isBefore(sevenDaysAgo))
      .toList();
  return InventoryVarianceStats.fromMovements(recent);
});

/// The most recent variance movements (for the "Recent Variances" list).
final recentInventoryVarianceLogsProvider =
    FutureProvider<List<InventoryMovement>>((ref) async {
  final movements = await ref.watch(inventoryVariancesProvider.future);
  return movements.take(8).toList();
});

// Product operations notifier
class ProductNotifier extends StateNotifier<AsyncValue<void>> {
  final ProductRepository repository;
  final Ref ref;

  ProductNotifier(this.repository, this.ref)
      : super(const AsyncValue.data(null));

  /// Everything product-related derives from these two lists (and the
  /// single-product view from the first), so refreshing them is enough.
  void _invalidateProductCaches({String? productId}) {
    ref.invalidate(productsProvider);
    ref.invalidate(inventoryMovementsProvider);
    if (productId != null) {
      ref.invalidate(productProvider(productId));
    }
  }

  Future<bool> addProduct(Product product) async {
    state = const AsyncValue.loading();
    try {
      final inserted = await repository.insertProduct(product);
      if (inserted <= 0) {
        throw Exception('Failed to add product');
      }
      state = const AsyncValue.data(null);
      _invalidateProductCaches(productId: product.id);
      // Sync fan-out runs in the background so mutations never stall on
      // sync socket binding (mirrors the checkout path in sales_page.dart).
      DataSyncTriggers.trigger(reason: 'product_added');
      return true;
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      return false;
    }
  }

  Future<bool> updateProduct(Product product, {bool keepStock = false}) async {
    state = const AsyncValue.loading();
    try {
      final updated =
          await repository.updateProduct(product, keepStock: keepStock);
      if (updated <= 0) {
        throw Exception('Failed to update product');
      }
      state = const AsyncValue.data(null);
      _invalidateProductCaches(productId: product.id);
      DataSyncTriggers.trigger(reason: 'product_updated');
      return true;
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      return false;
    }
  }

  Future<bool> deleteProduct(String id) async {
    state = const AsyncValue.loading();
    try {
      final deleted = await repository.deleteProduct(id);
      if (deleted <= 0) {
        throw Exception('Failed to delete product');
      }
      state = const AsyncValue.data(null);
      _invalidateProductCaches(productId: id);
      DataSyncTriggers.trigger(reason: 'product_deleted');
      return true;
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      return false;
    }
  }

  Future<bool> updateStock(
    String id,
    int newStock, {
    String reason = 'stock_set',
    String? note,
  }) async {
    state = const AsyncValue.loading();
    try {
      final updated = await repository.updateStock(
        id,
        newStock,
        reason: reason,
        note: note,
      );
      if (updated <= 0) {
        throw Exception('Failed to update stock');
      }
      state = const AsyncValue.data(null);
      _invalidateProductCaches(productId: id);
      DataSyncTriggers.trigger(reason: 'product_stock_updated');
      return true;
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      return false;
    }
  }

  Future<bool> applyStockChanges(
    Map<String, int> stockChanges, {
    String syncReason = 'product_stock_updated',
    String movementReason = 'stock_adjustment',
    String? referenceId,
    String? note,
    bool recordMovement = true,
    bool absorbInventoryDrift = true,
    Map<String, Map<String, int>> sealedPackages = const {},
    DateTime? effectiveAt,
  }) async {
    state = const AsyncValue.loading();
    try {
      await repository.applyStockChanges(
        stockChanges,
        reason: movementReason,
        referenceId: referenceId,
        note: note,
        recordMovement: recordMovement,
        absorbInventoryDrift: absorbInventoryDrift,
        sealedPackages: sealedPackages,
        effectiveAt: effectiveAt,
      );
      state = const AsyncValue.data(null);
      _invalidateProductCaches();
      DataSyncTriggers.trigger(reason: syncReason);
      return true;
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      return false;
    }
  }

  Future<bool> recordProductVariance(
    String productId, {
    required int countedStock,
    String reasonCode = 'count',
    String? referenceId,
    String? note,
    Map<String, int>? countedPackages,
    int? expectedStock,
    DateTime? effectiveAt,
  }) async {
    state = const AsyncValue.loading();
    try {
      await repository.recordProductVariance(
        productId,
        countedStock: countedStock,
        reasonCode: reasonCode,
        referenceId: referenceId,
        note: note,
        countedPackages: countedPackages,
        expectedStock: expectedStock,
        effectiveAt: effectiveAt,
      );
      state = const AsyncValue.data(null);
      _invalidateProductCaches(productId: productId);
      DataSyncTriggers.trigger(reason: 'product_variance_recorded');
      return true;
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      return false;
    }
  }

  Future<bool> recordStockCorrection(
    String productId, {
    required int delta,
    required String reason,
    required String referenceId,
    String? note,
    DateTime? effectiveAt,
  }) async {
    state = const AsyncValue.loading();
    try {
      await repository.recordStockCorrection(
        productId,
        delta: delta,
        reason: reason,
        referenceId: referenceId,
        note: note,
        effectiveAt: effectiveAt,
      );
      state = const AsyncValue.data(null);
      _invalidateProductCaches(productId: productId);
      DataSyncTriggers.trigger(reason: 'product_stock_corrected');
      return true;
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      return false;
    }
  }

  Future<bool> barcodeExists(String barcode, {String? excludeId}) async {
    try {
      return await repository.barcodeExists(barcode, excludeId: excludeId);
    } catch (e) {
      return false;
    }
  }
}

// Product notifier provider
final productNotifierProvider =
    StateNotifierProvider<ProductNotifier, AsyncValue<void>>((ref) {
  final repository = ref.watch(productRepositoryProvider);
  return ProductNotifier(repository, ref);
});
