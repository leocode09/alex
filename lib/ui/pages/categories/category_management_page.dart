import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../../models/category.dart';
import '../../../providers/category_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../models/license_policy.dart';
import '../../../helpers/pin_protection.dart';
import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';

class CategoryManagementPage extends ConsumerStatefulWidget {
  const CategoryManagementPage({super.key});

  @override
  ConsumerState<CategoryManagementPage> createState() =>
      _CategoryManagementPageState();
}

class _CategoryManagementPageState
    extends ConsumerState<CategoryManagementPage> {
  @override
  Widget build(BuildContext context) {
    final categoriesAsync = ref.watch(categoriesListProvider);
    // Counts follow the live product list (local edits and sync alike).
    // Null until the products have loaded (or when they cannot be read).
    final counts = ref.watch(categoryProductCountsProvider).asData?.value;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Categories',
            style: TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () async {
          if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit)) {
            return;
          }
          if (!context.mounted) return;
          if (await PinProtection.requirePinIfNeeded(
            context,
            isRequired: () => PinService().isPinRequired(PinKeys.addCategory),
            title: 'Add Category',
            subtitle: 'Enter PIN to add a category',
          )) {
            if (mounted) {
              _showAddEditDialog();
            }
          }
        },
        child: const Icon(Icons.add),
      ),
      body: categoriesAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        data: (categories) {
          if (categories.isEmpty) {
            return const Center(child: Text('No categories found'));
          }

          return ListView.separated(
            padding: const EdgeInsets.all(AppTokens.space3),
            itemCount: categories.length,
            separatorBuilder: (_, __) =>
                const Divider(height: 1, indent: 16, endIndent: 16),
            itemBuilder: (context, index) {
              final category = categories[index];
              final productCount =
                  counts == null ? null : (counts[category.name] ?? 0);
              return ListTile(
                leading: Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: context.appExtras.panelAlt,
                    borderRadius: BorderRadius.circular(AppTokens.radiusS),
                  ),
                  child: Icon(_getIconData(category.icon),
                      color: Theme.of(context).colorScheme.onSurface, size: 20),
                ),
                title: Text(category.name,
                    style: const TextStyle(fontWeight: FontWeight.w500)),
                subtitle: Text(
                  productCount == null
                      ? '…'
                      : productCount == 1
                          ? '1 product'
                          : '$productCount products',
                  style:
                      TextStyle(color: context.appExtras.muted, fontSize: 12),
                ),
                trailing: PopupMenuButton(
                  icon: const Icon(Icons.more_vert),
                  itemBuilder: (context) => [
                    const PopupMenuItem(value: 'edit', child: Text('Edit')),
                    PopupMenuItem(
                        value: 'delete',
                        child: Text('Delete',
                            style: TextStyle(color: context.appExtras.danger))),
                  ],
                  onSelected: (value) async {
                    if (!await LicenseGate.ensure(
                        context, FeatureKey.inventoryEdit)) {
                      return;
                    }
                    if (!context.mounted) return;
                    if (value == 'edit') {
                      final allowed = await PinProtection.requirePinIfNeeded(
                        context,
                        isRequired: () =>
                            PinService().isPinRequired(PinKeys.editCategory),
                        title: 'Edit Category',
                        subtitle: 'Enter PIN to edit a category',
                      );
                      if (allowed && mounted) {
                        _showAddEditDialog(category: category);
                      }
                    } else if (value == 'delete') {
                      final allowed = await PinProtection.requirePinIfNeeded(
                        context,
                        isRequired: () =>
                            PinService().isPinRequired(PinKeys.deleteCategory),
                        title: 'Delete Category',
                        subtitle: 'Enter PIN to delete a category',
                      );
                      if (allowed && mounted) {
                        await _confirmDelete(category);
                      }
                    }
                  },
                ),
              );
            },
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, stack) => Center(child: Text('Error: $error')),
      ),
    );
  }

  IconData _getIconData(String? iconName) {
    switch (iconName) {
      case 'local_cafe':
        return Icons.local_cafe;
      case 'restaurant':
        return Icons.restaurant;
      case 'home':
        return Icons.home;
      case 'sports':
        return Icons.sports;
      case 'devices':
        return Icons.devices;
      case 'checkroom':
        return Icons.checkroom;
      case 'local_grocery_store':
        return Icons.local_grocery_store;
      case 'shopping_bag':
        return Icons.shopping_bag;
      default:
        return Icons.category;
    }
  }

  void _showAddEditDialog({Category? category}) {
    final isEditing = category != null;
    final nameController = TextEditingController(text: category?.name ?? '');
    final descController =
        TextEditingController(text: category?.description ?? '');
    String selectedIcon = category?.icon ?? 'category';

    showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text(isEditing ? 'Edit Category' : 'Add Category',
              style: const TextStyle(fontWeight: FontWeight.bold)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameController,
                  decoration: const InputDecoration(labelText: 'Name'),
                  textCapitalization: TextCapitalization.words,
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: descController,
                  decoration: const InputDecoration(
                      labelText: 'Description (Optional)'),
                  maxLines: 2,
                ),
                const SizedBox(height: 16),
                DropdownButtonFormField<String>(
                  initialValue: selectedIcon,
                  decoration: const InputDecoration(labelText: 'Icon'),
                  items: [
                    _buildIconItem('category', 'Category', Icons.category),
                    _buildIconItem('local_cafe', 'Beverages', Icons.local_cafe),
                    _buildIconItem('restaurant', 'Food', Icons.restaurant),
                    _buildIconItem('home', 'Household', Icons.home),
                    _buildIconItem('checkroom', 'Clothing', Icons.checkroom),
                    _buildIconItem('devices', 'Electronics', Icons.devices),
                    _buildIconItem('sports', 'Sports', Icons.sports),
                    _buildIconItem('local_grocery_store', 'Groceries',
                        Icons.local_grocery_store),
                    _buildIconItem(
                        'shopping_bag', 'Shopping', Icons.shopping_bag),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => selectedIcon = value);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () async {
                final name = nameController.text.trim();
                if (name.isEmpty) return;

                final exists = await ref
                    .read(categoriesListProvider.notifier)
                    .categoryNameExists(
                      name,
                      excludeId: category?.id,
                    );
                if (exists) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                          content: Text('Category name already exists')),
                    );
                  }
                  return;
                }

                final newCategory = Category(
                  id: category?.id ?? 'cat_${const Uuid().v4()}',
                  name: name,
                  description: descController.text.trim().isEmpty
                      ? null
                      : descController.text.trim(),
                  icon: selectedIcon,
                  // Legacy synced field, kept as stored for older phones.
                  productCount: category?.productCount ?? 0,
                  createdAt: category?.createdAt,
                  updatedAt: DateTime.now(),
                );

                final success = isEditing
                    ? await ref
                        .read(categoriesListProvider.notifier)
                        .updateCategory(newCategory)
                    : await ref
                        .read(categoriesListProvider.notifier)
                        .addCategory(newCategory);

                if (!context.mounted) return;
                Navigator.pop(context);
                _showResult(
                  success,
                  success
                      ? (isEditing ? 'Category updated' : 'Category added')
                      : 'The category could not be saved',
                );
              },
              child: Text('Save',
                  style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Theme.of(context).colorScheme.primary)),
            ),
          ],
        ),
      ),
    );
  }

  DropdownMenuItem<String> _buildIconItem(
      String value, String label, IconData icon) {
    return DropdownMenuItem(
      value: value,
      child: Row(
        children: [
          Icon(icon, size: 18, color: context.appExtras.muted),
          const SizedBox(width: 8),
          Text(label),
        ],
      ),
    );
  }

  void _showResult(bool success, String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor:
            success ? context.appExtras.success : context.appExtras.danger,
      ),
    );
  }

  /// Reads the product count fresh from the live product list after the
  /// licence and PIN prompts, so the guard never acts on a stale count or on
  /// products that have not loaded; it refuses when they cannot be read.
  Future<void> _confirmDelete(Category category) async {
    int productCount;
    try {
      final counts = await ref.read(categoryProductCountsProvider.future);
      productCount = counts[category.name] ?? 0;
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Products could not be read, so the category was '
              'not deleted. Try again.')));
      return;
    }
    if (!mounted) return;
    if (productCount > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(productCount == 1
                ? 'Cannot delete a category that has 1 product.'
                : 'Cannot delete a category that has $productCount products.')),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Category'),
        content: Text('Delete "${category.name}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              final success = await ref
                  .read(categoriesListProvider.notifier)
                  .deleteCategory(category.id);
              if (!context.mounted) return;
              Navigator.pop(context);
              _showResult(
                success,
                success
                    ? 'Category deleted'
                    : 'The category could not be deleted',
              );
            },
            style:
                TextButton.styleFrom(foregroundColor: context.appExtras.danger),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }
}
