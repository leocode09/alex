import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/category.dart';
import '../models/sync_data.dart';
import '../repositories/category_repository.dart';
import '../services/data_sync_triggers.dart';
import 'product_provider.dart';
import 'sync_events_provider.dart';

// Category repository provider
final categoryRepositoryProvider = Provider<CategoryRepository>((ref) {
  return CategoryRepository();
});

// Categories list provider
final categoriesListProvider =
    StateNotifierProvider<CategoriesNotifier, AsyncValue<List<Category>>>(
        (ref) {
  return CategoriesNotifier(ref);
});

class CategoriesNotifier extends StateNotifier<AsyncValue<List<Category>>> {
  final Ref _ref;

  CategoriesNotifier(this._ref) : super(const AsyncValue.loading()) {
    // Product counts depend on the catalog too.
    for (final scope in const [
      SyncCollections.categories,
      SyncCollections.products,
    ]) {
      _ref.listen(syncChangesProvider(scope), (previous, next) {
        if (next.hasValue) loadCategories();
      });
    }
    loadCategories();
  }

  Future<void> loadCategories() async {
    // Keep showing the current list while a sync refresh reloads it.
    if (!state.hasValue) state = const AsyncValue.loading();
    try {
      final repository = _ref.read(categoryRepositoryProvider);
      final productRepository = _ref.read(productRepositoryProvider);

      final categories = await repository.getAllCategories();
      final products = await productRepository.getAllProducts();

      // Update product count for each category
      final updatedCategories = categories.map((category) {
        final count = products.where((p) => p.category == category.name).length;
        return category.copyWith(productCount: count);
      }).toList();

      state = AsyncValue.data(updatedCategories);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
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

// Category names provider (for dropdowns)
final categoryNamesProvider = FutureProvider<List<String>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.categories));
  final repository = ref.watch(categoryRepositoryProvider);
  return await repository.getCategoryNames();
});

// Single category provider
final categoryProvider =
    FutureProvider.family<Category?, String>((ref, id) async {
  ref.watch(syncChangesProvider(SyncCollections.categories));
  final repository = ref.watch(categoryRepositoryProvider);
  return await repository.getCategoryById(id);
});
