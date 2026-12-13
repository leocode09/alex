import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/category.dart';
import '../models/product.dart';
import '../models/sync_data.dart';
import '../repositories/category_repository.dart';
import '../services/data_sync_triggers.dart';
import 'product_provider.dart';
import 'sync_events_provider.dart';

// Category repository provider
final categoryRepositoryProvider = Provider<CategoryRepository>((ref) {
  return CategoryRepository();
});

/// The shop's categories (the entities managed on the Categories page),
/// sorted by name. Product counts are not part of it: they come from
/// [categoryProductCountsProvider], which follows the live product list.
final categoriesListProvider =
    StateNotifierProvider<CategoriesNotifier, AsyncValue<List<Category>>>(
        (ref) {
  return CategoriesNotifier(ref);
});

class CategoriesNotifier extends StateNotifier<AsyncValue<List<Category>>> {
  final Ref _ref;

  CategoriesNotifier(this._ref) : super(const AsyncValue.loading()) {
    _ref.listen(syncChangesProvider(SyncCollections.categories),
        (previous, next) {
      if (next.hasValue) loadCategories();
    });
    loadCategories();
  }

  Future<void> loadCategories() async {
    // Keep showing the current list while a sync refresh reloads it.
    if (!state.hasValue) state = const AsyncValue.loading();
    try {
      final categories =
          await _ref.read(categoryRepositoryProvider).getAllCategories();
      if (mounted) state = AsyncValue.data(categories);
    } catch (e, stack) {
      if (mounted) state = AsyncValue.error(e, stack);
    }
  }

  Future<bool> addCategory(Category category) async {
    try {
      final repository = _ref.read(categoryRepositoryProvider);
      final success = await repository.insertCategory(category);
      if (success) {
        await loadCategories();
        DataSyncTriggers.trigger(reason: 'category_added');
      }
      return success;
    } catch (e) {
      debugPrint('Error adding category: $e');
      return false;
    }
  }

  Future<bool> updateCategory(Category category) async {
    try {
      final repository = _ref.read(categoryRepositoryProvider);
      final previous = await repository.getCategoryById(category.id);
      final success = await repository.updateCategory(category);
      if (success) {
        // Products name their category, so a rename moves them along.
        if (previous != null && previous.name != category.name) {
          final moved = await _ref
              .read(productRepositoryProvider)
              .renameCategory(previous.name, category.name);
          if (moved > 0) {
            _ref.invalidate(productsProvider);
            DataSyncTriggers.trigger(reason: 'product_updated');
          }
        }
        await loadCategories();
        DataSyncTriggers.trigger(reason: 'category_updated');
      }
      return success;
    } catch (e) {
      debugPrint('Error updating category: $e');
      return false;
    }
  }

  Future<bool> deleteCategory(String id) async {
    try {
      final repository = _ref.read(categoryRepositoryProvider);
      final success = await repository.deleteCategory(id);
      if (success) {
        await loadCategories();
        DataSyncTriggers.trigger(reason: 'category_deleted');
      }
      return success;
    } catch (e) {
      debugPrint('Error deleting category: $e');
      return false;
    }
  }

  Future<bool> categoryNameExists(String name, {String? excludeId}) async {
    final repository = _ref.read(categoryRepositoryProvider);
    return await repository.categoryNameExists(name, excludeId: excludeId);
  }
}

/// Products per category name, from the shared product list, so counts
/// follow every local add, edit, delete and sync import.
final categoryProductCountsProvider =
    FutureProvider<Map<String, int>>((ref) async {
  final products = await ref.watch(productsProvider.future);
  return countProductsByCategory(products);
});

/// Pure helper behind [categoryProductCountsProvider].
Map<String, int> countProductsByCategory(Iterable<Product> products) {
  final counts = <String, int>{};
  for (final product in products) {
    final name = product.category;
    if (name == null || name.isEmpty) continue;
    counts[name] = (counts[name] ?? 0) + 1;
  }
  return counts;
}

/// Names of the Categories-page categories (for dropdowns). Derived from
/// [categoriesListProvider], so a category added, renamed or deleted there
/// shows up at once.
final categoryNamesProvider = Provider<AsyncValue<List<String>>>((ref) {
  return ref
      .watch(categoriesListProvider)
      .whenData((categories) => [for (final c in categories) c.name]);
});

/// Every category a product can be filed under: the Categories-page ones
/// plus names still only found on products (older data), sorted
/// case-insensitively. Used by the product form and the catalog chips.
final categoryChoicesProvider = Provider<List<String>>((ref) {
  final entityNames =
      ref.watch(categoryNamesProvider).asData?.value ?? const <String>[];
  final productNames =
      ref.watch(categoriesProvider).asData?.value ?? const <String>[];
  return mergeCategoryNames(entityNames, productNames);
});

/// Union of [a] and [b] without blanks, sorted case-insensitively.
List<String> mergeCategoryNames(Iterable<String> a, Iterable<String> b) {
  final names = <String>{
    for (final n in a)
      if (n.trim().isNotEmpty) n,
    for (final n in b)
      if (n.trim().isNotEmpty) n,
  }.toList()
    ..sort((x, y) => x.toLowerCase().compareTo(y.toLowerCase()));
  return names;
}
