import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../models/inventory_movement.dart';
import '../models/product.dart';
import '../models/sale.dart';
import '../models/sync_data.dart';
import '../services/admin/usage_recorder.dart';
import 'inventory_movement_repository.dart';
import 'json_blob_store.dart';

class StockOperationException implements Exception {
  final String message;

  const StockOperationException(this.message);

  @override
  String toString() => message;
}

class ProductRepository {
  final InventoryMovementRepository _inventoryMovementRepo =
      InventoryMovementRepository();
  static const Uuid _uuid = Uuid();

  // Static: repositories are instantiated in many places.
  // Read through [withConsistentBuckets]: older app versions stored package
  // counts that add up to more (or less) than the stock.
  static final JsonBlobStore<Product> _store = JsonBlobStore.records<Product>(
    key: 'products',
    fromMap: (map) => withConsistentBuckets(Product.fromMap(map)),
    toMap: (p) => p.toMap(),
    compare: (a, b) => compareNames(a.name, b.name),
  );
  static final TombstoneStore _deleted = TombstoneStore('deleted_product_ids');

  // Serializes every read-modify-write of the catalog (local edits, stock
  // changes and sync imports) so an import can never overwrite a checkout's
  // stock change with a stale copy, and vice versa. Re-entrant per zone.
  static Future<void> _writeTail = Future<void>.value();
  static final Object _lockZoneKey = Object();

  static Future<T> _locked<T>(Future<T> Function() body) {
    if (Zone.current[_lockZoneKey] == true) return body();
    final result = _writeTail.then(
      (_) => runZoned(_unreadableAsStockError(body),
          zoneValues: {_lockZoneKey: true}),
    );
    _writeTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Runs [body] holding the catalog write lock, so several stock steps
  /// (a stock change and its package-bucket refit) happen without any other
  /// catalog writer, such as a sync import, running in between. The
  /// repository's own writes called inside [body] re-enter the lock.
  Future<T> runLocked<T>(Future<T> Function() body) => _locked(body);

  /// An unreadable catalog surfaces as a [StockOperationException] (which
  /// callers already report) and nothing is written.
  static Future<T> Function() _unreadableAsStockError<T>(
    Future<T> Function() body,
  ) {
    return () async {
      try {
        return await body();
      } on BlobReadException catch (e) {
        throw StockOperationException('Products could not be read: $e');
      }
    };
  }

  /// Sync import: upsert [incoming] products by id, newest `updatedAt`
  /// wins, tombstoned ids are never resurrected. Runs under the catalog
  /// write lock, so concurrent local edits are neither lost nor clobber the
  /// import. Returns the ids that were inserted or replaced; throws
  /// [SyncSaveException] (carrying them) when the catalog could not be saved.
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
        if (!outcome.changed) {
          // Nothing new, but an earlier import may still be unsaved.
          if (!await _store.persistPending()) {
            throw const SyncSaveException('products', <String>[]);
          }
          return const <String>[];
        }
        // Stock converges through inventory movements (StockReconciler), not
        // through product records: a product this phone already has keeps its
        // own stock, with the winner's package buckets refitted to it. Buckets
        // that do not add up to the stock (written by an older app version)
        // are refitted too, so the product form never turns them into stock.
        final merged = [
          for (final p in outcome.merged)
            _fitted(p, localStock[p.id] ?? p.stock),
        ];
        final applied = outcome.applied.map((p) => p.id).toList();
        if (!await _saveProducts(merged)) {
          throw SyncSaveException('products', applied);
        }
        return applied;
      });

  /// Applies reconciled stock after a sync import (see StockReconciler).
  /// [compute] gets the current stock by product id and returns the new
  /// values; it runs inside the stock lock so a checkout can't slip in
  /// between reading and writing. No movement is recorded (the movements
  /// are the source) and `updatedAt` is kept, so this is not echoed back to
  /// peers as a product edit. Returns the ids whose stock changed; throws
  /// [SyncSaveException] (carrying them) when the catalog could not be
  /// saved (the new stock is already what every read sees).
  Future<List<String>> reconcileStock(
    Future<Map<String, int>> Function(Map<String, int> currentStock) compute,
  ) =>
      _locked(() async {
        final products = await getAllProducts();
        final updates =
            await compute({for (final p in products) p.id: p.stock});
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
          throw SyncSaveException('products', changed);
        }
        return changed;
      });

  /// [product] with `stock` = [stock], keeping the invariant
  /// `looseStock + Σ packageCount × unitsPerPackage = stock`: the difference
  /// goes to loose units; when packages alone exceed [stock], whole packages
  /// are opened (smallest first) and the remainder kept loose.
  ///
  /// The packages to open are counted in one step per package, never one
  /// at a time: shops type stocks like 11111111 or 999999999 and packages
  /// like 1073741824 cases, and opening those one by one (1.0.27 and
  /// before) ran for minutes on the UI isolate, so the first cloud sync of
  /// such a shop froze the phone ("ALEX isn't responding").
  static Product withStock(Product product, int stock) {
    final target = stock < 0 ? 0 : stock;
    if (product.packages.isEmpty) {
      return product.copyWith(stock: target, looseStock: target);
    }
    final packages = [for (final pkg in product.packages) pkg.copyWith()];
    var inPackages = baseUnitsInPackages(packages);
    if (inPackages > target) {
      final order = List<int>.generate(packages.length, (i) => i)
        ..sort((a, b) =>
            packages[a].unitsPerPackage.compareTo(packages[b].unitsPerPackage));
      for (final i in order) {
        final pkg = packages[i];
        if (pkg.packageCount > 0) {
          final units = pkg.unitsPerPackage;
          final excess = inPackages - target;
          // A package holding no units frees nothing: it is emptied, as
          // opening it one at a time used to do.
          var open =
              units > 0 ? (excess + units - 1) ~/ units : pkg.packageCount;
          if (open > pkg.packageCount) open = pkg.packageCount;
          packages[i] = pkg.copyWith(packageCount: pkg.packageCount - open);
          inPackages -= open * units;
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

  /// [product] with [received] whole packages (package id → count) moved
  /// from its loose units into those packages' sealed counts, as far as
  /// the loose units cover them. Stock does not change.
  static Product withSealedPackages(
    Product product,
    Map<String, int>? received,
  ) {
    if (received == null || received.isEmpty) return product;
    var loose = product.looseStock;
    final packages = [
      for (final pkg in product.packages)
        () {
          final count = received[pkg.id] ?? 0;
          final units = count * pkg.unitsPerPackage;
          if (count <= 0 || units <= 0 || units > loose) return pkg;
          loose -= units;
          return pkg.copyWith(packageCount: pkg.packageCount + count);
        }(),
    ];
    return product.copyWith(looseStock: loose, packages: packages);
  }

  /// [product] unchanged when its buckets add up to its stock, otherwise
  /// refitted to it ([withStock]). The app before the 2026-12 rework saved
  /// `total ~/ unitsPerPackage` in every package and no loose units, so a
  /// 6-pack and a 12-pack holding 24 units claimed 48; older phones still
  /// send such records. Negative stock (never written now) is left alone.
  static Product withConsistentBuckets(Product product) =>
      _fitted(product, product.stock);

  static Product _fitted(Product product, int stock) {
    if (stock == product.stock &&
        (stock < 0 || totalBaseUnitsStock(product) == stock)) {
      return product;
    }
    return withStock(product, stock);
  }

  /// Every product, sorted by name. Throws [BlobReadException] when the
  /// stored catalog cannot be read.
  Future<List<Product>> getAllProducts() => _store.readAll();

  // Updates the in-memory cache first so reads are instantly consistent,
  // then persists. Callers hold [_locked].
  Future<bool> _saveProducts(List<Product> products) =>
      _store.replaceAll(products);

  /// 0 instead of an exception when the catalog could not be read.
  static Future<int> _orZero(Future<int> Function() write) async {
    try {
      return await write();
    } on StockOperationException catch (e) {
      debugPrint('Product write refused: $e');
      return 0;
    }
  }

  Future<Product?> getProductById(String id) async {
    for (final p in await getAllProducts()) {
      if (p.id == id) return p;
    }
    return null;
  }

  // Insert product
  Future<int> insertProduct(Product product) => _orZero(() => _locked(() async {
        if (product.stock < 0) {
          return 0;
        }

        final products = await getAllProducts();
        if (products.any((p) => p.id == product.id)) {
          return 0;
        }

        products.add(withStock(product, product.stock));
        final success = await _saveProducts(products);
        if (success) {
          unawaited(UsageRecorder().recordProductEdited());
        }
        return success ? 1 : 0;
      }));

  /// Saves an edited product. With [keepStock] the stock is the one
  /// stored now (read inside the lock), not the form's possibly stale
  /// copy, and no stock movement is logged. Package buckets are always
  /// refitted so `looseStock + Σ packages = stock` holds.
  Future<int> updateProduct(Product product, {bool keepStock = false}) =>
      _orZero(() => _locked(() async {
            if (product.stock < 0) {
              return 0;
            }

            final products = await getAllProducts();
            final index = products.indexWhere((p) => p.id == product.id);

            if (index == -1) return 0;

            final previous = products[index];
            final now = DateTime.now();
            final updatedProduct = withStock(
              product.copyWith(updatedAt: now),
              keepStock ? previous.stock : product.stock,
            );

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
          }));

  // Delete product and record its ID as a tombstone for sync propagation
  Future<int> deleteProduct(String id) => _orZero(() => _locked(() async {
        final products = await getAllProducts();
        final initialLength = products.length;
        products.removeWhere((p) => p.id == id);

        if (products.length == initialLength) return 0;

        final success = await _saveProducts(products);
        if (success) {
          await _deleted.addAll([id]);
          unawaited(UsageRecorder().recordProductEdited());
        }
        return success ? 1 : 0;
      }));

  Future<List<String>> getDeletedProductIds() => _deleted.readAll();

  /// Returns whether any local product was actually removed.
  Future<bool> applyDeletedProductIds(List<String> ids) => _locked(() async {
        if (ids.isEmpty) return false;
        final deletedSet = ids.toSet();
        final products = await getAllProducts();
        final filtered =
            products.where((p) => !deletedSet.contains(p.id)).toList();
        final removed = filtered.length < products.length;
        if (removed && !await _saveProducts(filtered)) {
          throw const StockOperationException(
              'Failed to save deleted products.');
        }
        if (!await _deleted.addAll(ids)) {
          throw const StockOperationException(
              'Failed to save deleted products.');
        }
        return removed;
      });

  /// Sets the stock to [newStock]. The current stock is read inside the
  /// write lock, so the logged change is anchored at the real value.
  Future<int> updateStock(
    String id,
    int newStock, {
    String reason = 'stock_set',
    String? note,
  }) =>
      _locked(() async {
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
          debugPrint('Error updating stock for $id: $e');
          return 0;
        }
      });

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

    /// For additions: whole packages received, by product id then package
    /// id. Their units are part of the product's delta; they land in the
    /// package's sealed count instead of loose units.
    Map<String, Map<String, int>> sealedPackages = const {},

    /// For a change recorded for an earlier day: where the stock sheet
    /// places it (see [InventoryMovement.effectiveAt]).
    DateTime? effectiveAt,
  }) =>
      _locked(() async {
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
        final productsById = {
          for (final product in products) product.id: product
        };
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

          // Refit the buckets: a decrease takes loose units first, then
          // opens the smallest packages; an increase lands in loose units.
          final refitted = absorbInventoryDrift
              ? withStock(existing.copyWith(updatedAt: now), newStock)
              : existing.copyWith(stock: newStock, updatedAt: now);
          updatedProducts[productId] = absorbInventoryDrift && delta > 0
              ? withSealedPackages(refitted, sealedPackages[productId])
              : refitted;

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
                effectiveAt: effectiveAt,
              ),
            );
          }
        }

        final productList = updatedProducts.values.toList();
        final success = await _saveProducts(productList);
        if (!success) {
          throw const StockOperationException('Failed to save stock changes.');
        }

        if (recordMovement && movements.isNotEmpty) {
          final movementSaved =
              await _inventoryMovementRepo.addMovements(movements);
          if (!movementSaved) {
            debugPrint(
                'Warning: stock changes were applied but movement logging failed.');
          }
        }
      });

  /// Records a physical count. The expected stock is read inside the
  /// write lock, so the variance is anchored at the real value.
  Future<void> recordProductVariance(
    String productId, {
    required int countedStock,
    String reasonCode = 'count',
    String? referenceId,
    String? note,

    /// Whole packages counted on the shelf, by package id (packages left
    /// out had none): they become the sealed counts, the rest loose.
    Map<String, int>? countedPackages,

    /// A count for an earlier day: [countedStock] is what was on the shelf
    /// then and [expectedStock] what the sheet showed for it. The
    /// difference is applied to today's stock (never below zero), and the
    /// stock sheet places the count on [effectiveAt].
    int? expectedStock,
    DateTime? effectiveAt,
  }) =>
      _locked(() async {
        if (countedStock < 0) {
          throw const StockOperationException(
              'Counted stock cannot be negative.');
        }

        final product = await getProductById(productId);
        if (product == null) {
          throw StockOperationException('Product not found: $productId');
        }

        final normalizedReason = _normalizeVarianceReason(reasonCode);
        final reason =
            '${InventoryMovement.varianceReasonPrefix}$normalizedReason';
        final expected = expectedStock ?? product.stock;
        // Today's stock after the count: the count itself, or for an
        // earlier day today's stock moved by that day's difference.
        var stockAfter = expectedStock == null
            ? countedStock
            : product.stock + countedStock - expectedStock;
        if (stockAfter < 0) stockAfter = 0;
        final delta = stockAfter - product.stock;
        final varianceNoteParts = <String>[
          'Expected: $expected',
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
              stockAfter: stockAfter,
              reason: reason,
              referenceId: referenceId,
              note: varianceNote,
              unitPrice: product.price,
              unitCost: product.costPrice,
              effectiveAt: effectiveAt,
            ),
          );

          if (!movementSaved) {
            throw const StockOperationException(
              'Failed to save variance log.',
            );
          }
        } else {
          await applyStockChanges(
            {productId: delta},
            reason: reason,
            referenceId: referenceId,
            note: varianceNote,
            recordMovement: true,
            effectiveAt: effectiveAt,
          );
        }
        if (countedPackages != null) {
          await _setPackageCounts(productId, countedPackages);
        }
      });

  /// Records a count of several products at once (an in-store stock
  /// invoice): each one's stock becomes the counted units, whole packages
  /// in their sealed counts and the rest loose, with one count movement
  /// per product, in one write. Returns the stock change per product.
  Future<Map<String, int>> recordStockCounts(
    Map<String, ({int units, Map<String, int> packages})> counts, {
    required String referenceId,
    String? note,
  }) =>
      _locked(() async {
        final products = [...await getAllProducts()];
        final indexById = {
          for (final (i, p) in products.indexed) p.id: i,
        };
        final now = DateTime.now();
        final changes = <String, int>{};
        final movements = <InventoryMovement>[];
        for (final MapEntry(key: id, value: count) in counts.entries) {
          final index = indexById[id];
          if (index == null) {
            throw const StockOperationException(
                'A product on the list no longer exists.');
          }
          if (count.units < 0) {
            throw const StockOperationException(
                'Counted stock cannot be negative.');
          }
          final before = products[index];
          var after = withStock(before.copyWith(updatedAt: now), count.units);
          var sealed = 0;
          final packages = [
            for (final pkg in after.packages)
              if (pkg.id == productPackageSingleItemId ||
                  pkg.unitsPerPackage <= 0)
                pkg
              else
                pkg.copyWith(packageCount: count.packages[pkg.id] ?? 0),
          ];
          for (final MapEntry(key: pkgId, value: n) in count.packages.entries) {
            for (final pkg in after.packages) {
              if (pkg.id == pkgId) sealed += n * pkg.unitsPerPackage;
            }
          }
          if (sealed <= count.units) {
            after = after.copyWith(
                packages: packages, looseStock: count.units - sealed);
          }
          products[index] = after;
          final delta = count.units - before.stock;
          changes[id] = delta;
          movements.add(InventoryMovement(
            id: _uuid.v4(),
            productId: before.id,
            productName: before.name,
            delta: delta,
            stockBefore: before.stock,
            stockAfter: count.units,
            reason: '${InventoryMovement.varianceReasonPrefix}count',
            referenceId: referenceId,
            note: note,
            unitPrice: before.price,
            unitCost: before.costPrice,
            createdAt: now,
          ));
        }
        if (movements.isEmpty) return changes;
        if (!await _saveProducts(products)) {
          throw const StockOperationException('Failed to save the count.');
        }
        if (!await _inventoryMovementRepo.addMovements(movements)) {
          debugPrint('Warning: counts were saved but not their movements.');
        }
        return changes;
      });

  /// Puts [counted] whole packages in each package of the product and the
  /// rest of its stock in loose units. Left alone when the packages hold
  /// more than the stock. Stock does not change. Call inside the lock.
  Future<void> _setPackageCounts(
    String productId,
    Map<String, int> counted,
  ) async {
    final products = await getAllProducts();
    final index = products.indexWhere((p) => p.id == productId);
    if (index < 0) return;
    final product = products[index];
    var inPackages = 0;
    final packages = [
      for (final pkg in product.packages)
        if (pkg.id == productPackageSingleItemId || pkg.unitsPerPackage <= 0)
          pkg
        else
          () {
            final count = counted[pkg.id] ?? 0;
            inPackages += (count < 0 ? 0 : count) * pkg.unitsPerPackage;
            return pkg.copyWith(packageCount: count < 0 ? 0 : count);
          }(),
    ];
    if (inPackages > product.stock) return;
    products[index] = product.copyWith(
      packages: packages,
      looseStock: product.stock - inPackages,
      updatedAt: DateTime.now(),
    );
    if (!await _saveProducts(products)) {
      throw const StockOperationException('Failed to save package counts.');
    }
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

  /// After [applyStockChanges], keeps [Product.looseStock] and [ProductPackage.packageCount]
  /// consistent with each sale line. [reverseFirst] undoes a prior receipt; [deduct] applies the new sale.
  Future<void> reconcilePackageBucketsAfterSale({
    required List<SaleItem> deduct,
    List<SaleItem> reverseFirst = const [],
  }) =>
      _locked(() async {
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
                pkgs[idx] = pkgs[idx]
                    .copyWith(packageCount: pkgs[idx].packageCount + q);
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

          for (final item
              in reverseFirst.where((e) => e.productId == productId)) {
            addBack(item);
          }
          for (final item in deduct.where((e) => e.productId == productId)) {
            remove(item);
          }

          // Singles sold beyond the loose units open packages (smallest
          // first); the buckets always add up to the stock.
          byId[productId] = withStock(
            p.copyWith(
              looseStock: loose < 0 ? 0 : loose,
              packages: pkgs,
              updatedAt: now,
            ),
            p.stock,
          );
          changed = true;
        }

        if (!changed) {
          return;
        }

        final list = byId.values.toList();
        final success = await _saveProducts(list);
        if (!success) {
          throw const StockOperationException(
            'Failed to save package bucket reconciliation.',
          );
        }
      });

  /// Moves every product in category [from] to [to] (a category rename).
  /// Returns how many products changed.
  Future<int> renameCategory(String from, String to) => _locked(() async {
        if (from == to) return 0;
        final products = await getAllProducts();
        final now = DateTime.now();
        var changed = 0;
        for (var i = 0; i < products.length; i++) {
          if (products[i].category == from) {
            products[i] = products[i].copyWith(category: to, updatedAt: now);
            changed++;
          }
        }
        if (changed > 0 && !await _saveProducts(products)) {
          throw const StockOperationException('Failed to rename the category.');
        }
        return changed;
      });

  // Check if barcode exists (for validation)
  Future<bool> barcodeExists(String barcode, {String? excludeId}) async {
    final products = await getAllProducts();
    return products.any((p) =>
        p.barcode == barcode && (excludeId == null || p.id != excludeId));
  }

  // Replace all products (for sync)
  Future<bool> replaceAllProducts(List<Product> products) =>
      _locked(() => _saveProducts(products));

  /// Tests: forgets the in-memory catalog so the next read loads storage
  /// (an app restart).
  @visibleForTesting
  static void debugResetCache() => _store.resetCache();

  /// Drops the whole catalog (tombstones are kept).
  Future<void> clearLocal() => _locked(() => _store.clear());
}
