import 'dart:async';
import 'package:uuid/uuid.dart';
import '../models/inventory_movement.dart';
import '../models/product.dart';
import '../models/sale.dart';
import '../models/sync_data.dart';
import '../services/admin/usage_recorder.dart';
import '../services/database_helper.dart';
import 'inventory_movement_repository.dart';

class StockOperationException implements Exception {
  final String message;

  const StockOperationException(this.message);

  @override
  String toString() => message;
}

class ProductRepository {
  final StorageHelper _storage = StorageHelper();
  final InventoryMovementRepository _inventoryMovementRepo =
      InventoryMovementRepository();
  static const String _productsKey = 'products';
  static const String _deletedProductIdsKey = 'deleted_product_ids';
  static const Uuid _uuid = Uuid();

  // In-memory caches (static: repositories are instantiated in many places).
  static List<Product>? _cache;
  static List<String>? _deletedIdsCache;

  // Serializes every read-modify-write of the catalog (local edits, stock
  // changes and sync imports) so an import can never overwrite a checkout's
  // stock change with a stale copy, and vice versa. Re-entrant per zone.
  static Future<void> _writeTail = Future<void>.value();
  static final Object _lockZoneKey = Object();

  static Future<T> _locked<T>(Future<T> Function() body) {
    if (Zone.current[_lockZoneKey] == true) return body();
    final result = _writeTail.then(
      (_) => runZoned(body, zoneValues: {_lockZoneKey: true}),
    );
    _writeTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Sync import: upsert [incoming] products by id, newest `updatedAt`
  /// wins, tombstoned ids are never resurrected. Runs under the catalog
  /// write lock, so concurrent local edits are neither lost nor clobber the
  /// import. Returns the ids that were inserted or replaced.
  Future<List<String>> upsertFromSync(List<Product> incoming) =>
      _locked(() async {
        if (incoming.isEmpty) return const <String>[];
        final deleted = (await getDeletedProductIds()).toSet();
        final existing = await getAllProducts();
        final localStock = {for (final p in existing) p.id: p.stock};
        final outcome = SyncMerge.newerWins<Product>(
          existing: existing,
          incoming: incoming,
          idOf: (p) => p.id,
          versionOf: (p) => p.updatedAt,
          deletedIds: deleted,
        );
        if (!outcome.changed) return const <String>[];
        // Stock converges through inventory movements (StockReconciler), not
        // through product records: a product this phone already has keeps its
        // own stock, with the winner's package buckets refitted to it.
        final merged = [
          for (final p in outcome.merged)
            localStock.containsKey(p.id) && localStock[p.id] != p.stock
                ? withStock(p, localStock[p.id]!)
                : p,
        ];
        if (!await _saveProducts(merged)) {
          throw const StockOperationException('Failed to save synced products.');
        }
        return outcome.applied.map((p) => p.id).toList();
      });

  /// Applies reconciled stock after a sync import (see StockReconciler).
  /// [compute] gets the current stock by product id and returns the new
  /// values; it runs inside the stock lock so a checkout can't slip in
  /// between reading and writing. No movement is recorded (the movements
  /// are the source) and `updatedAt` is kept, so this is not echoed back to
  /// peers as a product edit. Returns the ids whose stock changed.
  Future<List<String>> reconcileStock(
    Future<Map<String, int>> Function(Map<String, int> currentStock) compute,
  ) =>
      _locked(() async {
        final products = await getAllProducts();
        final updates = await compute({for (final p in products) p.id: p.stock});
        if (updates.isEmpty) return const <String>[];
        final changed = <String>[];
        final updated = <Product>[];
        for (final p in products) {
          final next = updates[p.id];
          if (next != null && next != p.stock) {
            changed.add(p.id);
            updated.add(withStock(p, next));
          } else {
            updated.add(p);
          }
        }
        if (changed.isNotEmpty && !await _saveProducts(updated)) {
          throw const StockOperationException('Failed to save synced stock.');
        }
        return changed;
      });

  /// [product] with `stock` = [stock], keeping the invariant
  /// `looseStock + Σ packageCount × unitsPerPackage = stock`: the difference
  /// goes to loose units; when packages alone exceed [stock], whole packages
  /// are opened (smallest first) and the remainder kept loose.
  static Product withStock(Product product, int stock) {
    final target = stock < 0 ? 0 : stock;
    if (product.packages.isEmpty) {
      return product.copyWith(stock: target, looseStock: target);
    }
    final packages = [for (final pkg in product.packages) pkg.copyWith()];
    var inPackages = baseUnitsInPackages(packages);
    if (inPackages > target) {
      final order = List<int>.generate(packages.length, (i) => i)
        ..sort((a, b) => packages[a]
            .unitsPerPackage
            .compareTo(packages[b].unitsPerPackage));
      for (final i in order) {
        while (inPackages > target && packages[i].packageCount > 0) {
          packages[i] =
              packages[i].copyWith(packageCount: packages[i].packageCount - 1);
          inPackages -= packages[i].unitsPerPackage;
        }
        if (inPackages <= target) break;
      }
    }
    return product.copyWith(
      stock: target,
      looseStock: target - inPackages,
      packages: packages,
    );
  }

  // Get all products
  Future<List<Product>> getAllProducts() async {
    final cached = _cache;
    if (cached != null) return List<Product>.of(cached);
    try {
      final jsonData = await _storage.getData(_productsKey);
      if (jsonData == null) {
        _cache = <Product>[];
        return [];
      }

      final List<dynamic> decoded = await decodeJson(jsonData);
      final products = decoded.map((json) => Product.fromMap(json)).toList();

      // Sort by name
      products.sort((a, b) => a.name.compareTo(b.name));
      _cache = products;
      return List<Product>.of(products);
    } catch (e, stackTrace) {
      print('Error getting all products: $e');
      print('Stack trace: $stackTrace');
      return [];
    }
  }

  // Save all products (updates the in-memory cache first so reads are
  // instantly consistent, then persists).
  Future<bool> _saveProducts(List<Product> products) async {
    final snapshot = List<Product>.of(products)
      ..sort((a, b) => a.name.compareTo(b.name));
    _cache = snapshot;
    try {
      final jsonList = snapshot.map((p) => p.toMap()).toList();
      final jsonData = await encodeJson(jsonList);
      final success = await _storage.saveData(_productsKey, jsonData);
      if (!success) {
        // Persist failed: refresh from storage on next read.
        _cache = null;
      }
      return success;
    } catch (e) {
      print('Error saving products: $e');
      _cache = null;
      return false;
    }
  }

  // Get product by ID
  Future<Product?> getProductById(String id) async {
    final products = await getAllProducts();
    try {
      return products.firstWhere((p) => p.id == id);
    } catch (e) {
      return null;
    }
  }

  // Get product by barcode
  Future<Product?> getProductByBarcode(String barcode) async {
    final products = await getAllProducts();
    try {
      return products.firstWhere((p) => p.barcode == barcode);
    } catch (e) {
      return null;
    }
  }

  // Get products by category
  Future<List<Product>> getProductsByCategory(String category) async {
    final products = await getAllProducts();
    return products.where((p) => p.category == category).toList();
  }

  // Search products by name or barcode
  Future<List<Product>> searchProducts(String query) async {
    final products = await getAllProducts();
    final lowerQuery = query.toLowerCase();
    return products.where((p) {
      final nameMatch = p.name.toLowerCase().contains(lowerQuery);
      final barcodeMatch =
          p.barcode?.toLowerCase().contains(lowerQuery) ?? false;
      return nameMatch || barcodeMatch;
    }).toList();
  }

  // Get low stock products
  Future<List<Product>> getLowStockProducts({int threshold = 10}) async {
    final products = await getAllProducts();
    final lowStock = products.where((p) => p.stock <= threshold).toList();
    lowStock.sort((a, b) => a.stock.compareTo(b.stock));
    return lowStock;
  }

  // Get all categories
  Future<List<String>> getAllCategories() async {
    final products = await getAllProducts();
    final categories = products
        .where((p) => p.category != null)
        .map((p) => p.category!)
        .toSet()
        .toList();
    categories.sort();
    return categories;
  }

  // Insert product
  Future<int> insertProduct(Product product) => _locked(() async {
    if (product.stock < 0) {
      return 0;
    }

    final products = await getAllProducts();
    if (products.any((p) => p.id == product.id)) {
      return 0;
    }

    products.add(product);
    final success = await _saveProducts(products);
    if (success) {
      unawaited(UsageRecorder().recordProductEdited());
    }
    return success ? 1 : 0;
  });

  // Update product
  Future<int> updateProduct(Product product) => _locked(() async {
    if (product.stock < 0) {
      return 0;
    }

    final products = await getAllProducts();
    final index = products.indexWhere((p) => p.id == product.id);

    if (index == -1) return 0;

    final previous = products[index];
    final now = DateTime.now();
    final updatedProduct = product.copyWith(updatedAt: now);

    products[index] = updatedProduct;
    final success = await _saveProducts(products);
    if (success) {
      unawaited(UsageRecorder().recordProductEdited());
      // Other phones take stock only from movements (StockReconciler), so a
      // stock typed into the product form is logged as an absolute set.
      if (previous.stock != updatedProduct.stock) {
        await _inventoryMovementRepo.addMovement(InventoryMovement(
          id: _uuid.v4(),
          productId: updatedProduct.id,
          productName: updatedProduct.name,
          delta: updatedProduct.stock - previous.stock,
          stockBefore: previous.stock,
          stockAfter: updatedProduct.stock,
          reason: 'stock_set',
          note: 'Edited on the product form',
          unitPrice: updatedProduct.price,
          unitCost: updatedProduct.costPrice,
          createdAt: now,
        ));
      }
    }
    return success ? 1 : 0;
  });

  // Delete product and record its ID as a tombstone for sync propagation
  Future<int> deleteProduct(String id) => _locked(() async {
    final products = await getAllProducts();
    final initialLength = products.length;
    products.removeWhere((p) => p.id == id);

    if (products.length == initialLength) return 0;

    final success = await _saveProducts(products);
    if (success) {
      await addDeletedProductIds([id]);
      unawaited(UsageRecorder().recordProductEdited());
    }
    return success ? 1 : 0;
  });

  Future<List<String>> getDeletedProductIds() async {
    final cached = _deletedIdsCache;
    if (cached != null) return List<String>.of(cached);
    final jsonData = await _storage.getData(_deletedProductIdsKey);
    if (jsonData == null) {
      _deletedIdsCache = <String>[];
      return [];
    }
    try {
      final List<dynamic> decoded = await decodeJson(jsonData);
      final ids = List<String>.of(decoded.cast<String>());
      _deletedIdsCache = ids;
      return List<String>.of(ids);
    } catch (e) {
      return [];
    }
  }

  Future<void> addDeletedProductIds(List<String> ids) async {
    if (ids.isEmpty) return;
    final existing = (await getDeletedProductIds()).toSet();
    final before = existing.length;
    existing.addAll(ids);
    if (existing.length == before) return;
    final updated = existing.toList();
    _deletedIdsCache = updated;
    final saved = await _storage.saveData(
        _deletedProductIdsKey, await encodeJson(updated));
    if (!saved) _deletedIdsCache = null;
  }

  /// Returns whether any local product was actually removed.
  Future<bool> applyDeletedProductIds(List<String> ids) => _locked(() async {
    if (ids.isEmpty) return false;
    final deletedSet = ids.toSet();
    final products = await getAllProducts();
    final filtered = products.where((p) => !deletedSet.contains(p.id)).toList();
    final removed = filtered.length < products.length;
    if (removed) {
      await _saveProducts(filtered);
    }
    await addDeletedProductIds(ids);
    return removed;
  });

  // Update stock
  Future<int> updateStock(
    String id,
    int newStock, {
    String reason = 'stock_set',
    String? note,
  }) async {
    if (newStock < 0) {
      return 0;
    }

    final product = await getProductById(id);
    if (product == null) {
      return 0;
    }

    final delta = newStock - product.stock;
    if (delta == 0) {
      return 1;
    }

    try {
      await applyStockChanges(
        {id: delta},
        reason: reason,
        note: note ?? 'Stock changed from ${product.stock} to $newStock',
      );
      return 1;
    } catch (e) {
      print('Error updating stock for $id: $e');
      return 0;
    }
  }

  // Apply multiple stock changes in one validated write.
  // Positive value increases stock, negative value decreases stock.
  Future<void> applyStockChanges(
    Map<String, int> stockChanges, {
    String reason = 'stock_adjustment',
    String? referenceId,
    String? note,
    bool recordMovement = true,
    /// When true (default), adjusts [Product.looseStock] so bucket sum matches [Product.stock]
    /// after the delta. Set false for sales, then call [reconcilePackageBucketsAfterSale].
    bool absorbInventoryDrift = true,
  }) => _locked(() async {
    final changes = <String, int>{};
    stockChanges.forEach((productId, delta) {
      if (delta == 0) {
        return;
      }
      changes[productId] = (changes[productId] ?? 0) + delta;
    });

    changes.removeWhere((_, delta) => delta == 0);
    if (changes.isEmpty) {
      return;
    }

    final products = await getAllProducts();
    final productsById = {for (final product in products) product.id: product};
    final updatedProducts = Map<String, Product>.from(productsById);
    final now = DateTime.now();
    final movements = <InventoryMovement>[];

    for (final entry in changes.entries) {
      final productId = entry.key;
      final delta = entry.value;
      final existing = updatedProducts[productId];

      if (existing == null) {
        throw StockOperationException('Product not found: $productId');
      }

      final newStock = existing.stock + delta;
      if (newStock < 0) {
        throw StockOperationException(
          'Insufficient stock for ${existing.name}. Available: ${existing.stock}, requested: ${-delta}.',
        );
      }

      var newLoose = existing.looseStock;
      if (absorbInventoryDrift) {
        if (existing.packages.isEmpty) {
          newLoose = newStock;
        } else {
          final sumBefore =
              existing.looseStock + baseUnitsInPackages(existing.packages);
          final drift = newStock - sumBefore;
          newLoose = (existing.looseStock + drift).clamp(0, 1 << 30);
        }
      }

      updatedProducts[productId] = existing.copyWith(
        stock: newStock,
        looseStock: newLoose,
        updatedAt: now,
      );

      if (recordMovement) {
        movements.add(
          InventoryMovement(
            id: _uuid.v4(),
            productId: existing.id,
            productName: existing.name,
            delta: delta,
            stockBefore: existing.stock,
            stockAfter: newStock,
            reason: reason,
            referenceId: referenceId,
            note: note,
            unitPrice: existing.price,
            unitCost: existing.costPrice,
            createdAt: now,
          ),
        );
      }
    }

    final productList = updatedProducts.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    final success = await _saveProducts(productList);
    if (!success) {
      throw const StockOperationException('Failed to save stock changes.');
    }

    if (recordMovement && movements.isNotEmpty) {
      final movementSaved =
          await _inventoryMovementRepo.addMovements(movements);
      if (!movementSaved) {
        print(
            'Warning: stock changes were applied but movement logging failed.');
      }
    }
  });

  Future<void> recordProductVariance(
    String productId, {
    required int countedStock,
    String reasonCode = 'count',
    String? referenceId,
    String? note,
  }) async {
    if (countedStock < 0) {
      throw const StockOperationException('Counted stock cannot be negative.');
    }

    final product = await getProductById(productId);
    if (product == null) {
      throw StockOperationException('Product not found: $productId');
    }

    final normalizedReason = _normalizeVarianceReason(reasonCode);
    final reason = '${InventoryMovement.varianceReasonPrefix}$normalizedReason';
    final delta = countedStock - product.stock;
    final varianceNoteParts = <String>[
      'Expected: ${product.stock}',
      'Counted: $countedStock',
      if (note != null && note.trim().isNotEmpty) note.trim(),
    ];
    final varianceNote = varianceNoteParts.join(' | ');

    if (delta == 0) {
      final movementSaved = await _inventoryMovementRepo.addMovement(
        InventoryMovement(
          id: _uuid.v4(),
          productId: product.id,
          productName: product.name,
          delta: 0,
          stockBefore: product.stock,
          stockAfter: countedStock,
          reason: reason,
          referenceId: referenceId,
          note: varianceNote,
          unitPrice: product.price,
          unitCost: product.costPrice,
        ),
      );

      if (!movementSaved) {
        throw const StockOperationException(
          'Failed to save variance log.',
        );
      }
      return;
    }

    await applyStockChanges(
      {productId: delta},
      reason: reason,
      referenceId: referenceId,
      note: varianceNote,
      recordMovement: true,
    );
  }

  String _normalizeVarianceReason(String reasonCode) {
    var normalized = reasonCode.trim().toLowerCase();
    if (normalized.isEmpty) {
      return 'count';
    }

    normalized = normalized.replaceAll('-', '_').replaceAll(' ', '_');
    if (normalized.startsWith(InventoryMovement.varianceReasonPrefix)) {
      normalized =
          normalized.substring(InventoryMovement.varianceReasonPrefix.length);
    }

    normalized = normalized.replaceAll(RegExp(r'[^a-z0-9_]'), '');
    return normalized.isEmpty ? 'count' : normalized;
  }

  // Decrease stock (for sales)
  Future<bool> decreaseStock(String id, int quantity) async {
    if (quantity <= 0) {
      return false;
    }

    try {
      await applyStockChanges(
        {id: -quantity},
        reason: 'sale',
      );
      return true;
    } catch (e) {
      print('Error decreasing stock for $id: $e');
      return false;
    }
  }

  // Increase stock (for restocking)
  Future<bool> increaseStock(String id, int quantity) async {
    if (quantity <= 0) {
      return false;
    }

    try {
      await applyStockChanges(
        {id: quantity},
        reason: 'restock',
      );
      return true;
    } catch (e) {
      print('Error increasing stock for $id: $e');
      return false;
    }
  }

  // Get total products count
  Future<int> getTotalProductsCount() async {
    final products = await getAllProducts();
    return products.length;
  }

  // Get total inventory value
  Future<double> getTotalInventoryValue() async {
    final products = await getAllProducts();
    double total = 0;
    for (var product in products) {
      total += product.price * product.stock;
    }
    return total;
  }

  // Get products count by category
  Future<Map<String, int>> getProductsCountByCategory() async {
    final products = await getAllProducts();
    final Map<String, int> counts = {};

    for (var product in products) {
      if (product.category != null) {
        counts[product.category!] = (counts[product.category!] ?? 0) + 1;
      }
    }

    return counts;
  }

  // Batch insert products (useful for import)
  Future<void> batchInsertProducts(List<Product> products) => _locked(() async {
    final existingProducts = await getAllProducts();
    existingProducts.addAll(products);
    await _saveProducts(existingProducts);
  });

  /// After [applyStockChanges], keeps [Product.looseStock] and [ProductPackage.packageCount]
  /// consistent with each sale line. [reverseFirst] undoes a prior receipt; [deduct] applies the new sale.
  Future<void> reconcilePackageBucketsAfterSale({
    required List<SaleItem> deduct,
    List<SaleItem> reverseFirst = const [],
  }) => _locked(() async {
    if (reverseFirst.isEmpty && deduct.isEmpty) {
      return;
    }

    final productIds = <String>{};
    for (final i in reverseFirst) {
      productIds.add(i.productId);
    }
    for (final i in deduct) {
      productIds.add(i.productId);
    }

    final products = await getAllProducts();
    final byId = {for (final p in products) p.id: p};
    final now = DateTime.now();
    var changed = false;

    for (final productId in productIds) {
      final p = byId[productId];
      if (p == null) {
        continue;
      }

      var loose = p.looseStock;
      final pkgs = p.packages.map((x) => x.copyWith()).toList();

      void addBack(SaleItem item) {
        final q = item.quantity;
        if (item.packageId != null) {
          final idx = pkgs.indexWhere((x) => x.id == item.packageId);
          if (idx >= 0) {
            pkgs[idx] =
                pkgs[idx].copyWith(packageCount: pkgs[idx].packageCount + q);
          } else {
            loose += item.baseUnitsSold;
          }
        } else {
          loose += q;
        }
      }

      void remove(SaleItem item) {
        final q = item.quantity;
        if (item.packageId != null) {
          final idx = pkgs.indexWhere((x) => x.id == item.packageId);
          if (idx >= 0) {
            pkgs[idx] = pkgs[idx].copyWith(
              packageCount: (pkgs[idx].packageCount - q).clamp(0, 1 << 30),
            );
          } else {
            loose -= item.baseUnitsSold;
          }
        } else {
          loose -= q;
        }
      }

      for (final item in reverseFirst.where((e) => e.productId == productId)) {
        addBack(item);
      }
      for (final item in deduct.where((e) => e.productId == productId)) {
        remove(item);
      }

      loose = loose.clamp(0, 1 << 30);
      final sumBuckets = loose + baseUnitsInPackages(pkgs);
      final drift = p.stock - sumBuckets;
      loose = (loose + drift).clamp(0, 1 << 30);

      byId[productId] = p.copyWith(
        looseStock: loose,
        packages: pkgs,
        updatedAt: now,
      );
      changed = true;
    }

    if (!changed) {
      return;
    }

    final list = byId.values.toList()..sort((a, b) => a.name.compareTo(b.name));
    final success = await _saveProducts(list);
    if (!success) {
      throw const StockOperationException(
        'Failed to save package bucket reconciliation.',
      );
    }
  });

  // Check if barcode exists (for validation)
  Future<bool> barcodeExists(String barcode, {String? excludeId}) async {
    final products = await getAllProducts();
    return products.any((p) =>
        p.barcode == barcode && (excludeId == null || p.id != excludeId));
  }

  // Replace all products (for sync)
  Future<bool> replaceAllProducts(List<Product> products) => _locked(() async {
    return await _saveProducts(products);
  });
}
