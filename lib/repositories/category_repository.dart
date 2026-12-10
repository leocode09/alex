import '../models/category.dart';
import 'json_blob_store.dart';

/// Product categories, sorted by name.
///
/// A fresh install is seeded once with a few defaults (skipping any the
/// shop already deleted); after that the stored list is authoritative, so
/// deleting the last category leaves none instead of bringing the defaults
/// back.
class CategoryRepository {
  static final BlobCollection<Category> _categories = BlobCollection<Category>(
    key: 'categories',
    deletedKey: 'deleted_category_ids',
    fromMap: Category.fromMap,
    toMap: (c) => c.toMap(),
    idOf: (c) => c.id,
    versionOf: (c) => c.updatedAt,
    compare: (a, b) => compareNames(a.name, b.name),
    seed: (deletedIds) async => [
      for (final c in defaultCategories())
        if (!deletedIds.contains(c.id)) c,
    ],
  );

  /// Version of the seeded default categories. Fixed (never "now"), so the
  /// seed is identical on every read and every phone: it never looks like a
  /// fresh edit to sync (no endless re-push / echo), and any real edit — an
  /// owner's rename on another phone — always wins over it.
  static final DateTime defaultsVersion =
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /// The categories a fresh install starts with.
  static List<Category> defaultCategories() {
    final at = defaultsVersion;
    return [
      Category(
        id: 'cat_beverages',
        name: 'Beverages',
        description: 'Drinks and beverages',
        icon: 'local_cafe',
        createdAt: at,
        updatedAt: at,
      ),
      Category(
        id: 'cat_food',
        name: 'Food',
        description: 'Food items and groceries',
        icon: 'restaurant',
        createdAt: at,
        updatedAt: at,
      ),
      Category(
        id: 'cat_household',
        name: 'Household',
        description: 'Household items and supplies',
        icon: 'home',
        createdAt: at,
        updatedAt: at,
      ),
    ];
  }

  Future<List<Category>> getAllCategories() => _categories.getAll();

  Future<Category?> getCategoryById(String id) => _categories.getById(id);

  /// Whether another category already uses [name] (case-insensitive).
  Future<bool> categoryNameExists(String name, {String? excludeId}) async {
    final lower = name.toLowerCase();
    final categories = await getAllCategories();
    return categories
        .any((c) => c.name.toLowerCase() == lower && c.id != excludeId);
  }

  Future<bool> insertCategory(Category category) =>
      guardBlobWrite('Category insert', () => _categories.save(category));

  Future<bool> updateCategory(Category category) =>
      guardBlobWrite('Category update', () => _categories.update(category));

  /// Deletes the category and records a tombstone for other devices.
  Future<bool> deleteCategory(String id) =>
      guardBlobWrite('Category delete', () => _categories.delete(id));

  Future<List<String>> getDeletedCategoryIds() => _categories.getDeletedIds();

  /// Returns whether any local category was actually removed.
  Future<bool> applyDeletedCategoryIds(List<String> ids) =>
      _categories.applyDeletedIds(ids);

  /// Sync import (newest `updatedAt` wins). Returns the applied ids.
  Future<List<String>> upsertFromSync(List<Category> incoming) =>
      _categories.upsertFromSync(incoming);

  /// Category names, for dropdowns.
  Future<List<String>> getCategoryNames() async {
    final categories = await getAllCategories();
    return categories.map((c) => c.name).toList();
  }

  Future<bool> replaceAllCategories(List<Category> categories) =>
      _categories.replaceAll(categories);

  /// Forgets every category, so the next read seeds the defaults again
  /// (tombstones are kept, so defaults the shop deleted stay deleted).
  Future<void> clearLocal() => _categories.clearRecords();
}
