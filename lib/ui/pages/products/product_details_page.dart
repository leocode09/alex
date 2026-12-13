import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import '../../../models/inventory_movement.dart';
import '../../../models/license_policy.dart';
import '../../../models/product.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../providers/receipt_provider.dart';
import '../../../services/pin_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../inventory/widgets/stock_adjust_dialogs.dart';

class ProductDetailsPage extends ConsumerWidget {
  final String productId;

  const ProductDetailsPage({
    super.key,
    required this.productId,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final productAsync = ref.watch(productProvider(productId));
    // Computed once per sales change, shared by the metrics and the list.
    final saleLinesAsync = ref.watch(productSaleLinesProvider(productId));
    ref.watch(moneyFormatProvider);
    final movementsAsync =
        ref.watch(productInventoryMovementsProvider(productId));
    final dateFormatter = DateFormat('MMM d, yyyy - h:mm a');

    return Scaffold(
      appBar: AppBar(
        title: const Text('Product Details',
            style: TextStyle(fontWeight: FontWeight.w600)),
        actions: [
          IconButton(
            icon: const Icon(Icons.edit_outlined),
            onPressed: () async {
              final allowed = await PinProtection.requirePinIfNeeded(
                context,
                isRequired: () =>
                    PinService().isPinRequired(PinKeys.editProduct),
                title: 'Edit Product',
                subtitle: 'Enter PIN to edit this product',
              );
              if (allowed && context.mounted) {
                context.push('/products/edit/$productId');
              }
            },
          ),
          PopupMenuButton(
            icon: const Icon(Icons.more_vert),
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'delete',
                child: Row(
                  children: [
                    Icon(Icons.delete_outline,
                        size: 20, color: context.appExtras.danger),
                    const SizedBox(width: 8),
                    Text('Delete',
                        style: TextStyle(color: context.appExtras.danger)),
                  ],
                ),
              ),
            ],
            onSelected: (value) async {
              if (value == 'delete') {
                final verified = await PinProtection.requirePinIfNeeded(
                  context,
                  isRequired: () =>
                      PinService().isPinRequired(PinKeys.deleteProduct),
                  title: 'Delete Product',
                  subtitle: 'Enter PIN to delete a product',
                );
                if (verified && context.mounted) {
                  _confirmDelete(context, ref);
                }
              }
            },
          ),
        ],
      ),
      body: productAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        data: (product) {
          if (product == null) {
            return const Center(child: Text('Product not found'));
          }

          final salesEntries =
              saleLinesAsync.asData?.value ?? const <ProductSaleLine>[];
          final totalSoldUnits = salesEntries.fold<int>(
              0, (sum, entry) => sum + entry.item.baseUnitsSold);
          final totalSalesCount = salesEntries.length;
          final totalSoldRevenue = salesEntries.fold<double>(
            0.0,
            (sum, entry) => sum + entry.item.subtotal,
          );
          final lastSoldAt = salesEntries.isNotEmpty
              ? salesEntries.first.sale.createdAt
              : null;

          return SingleChildScrollView(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header
                Center(
                  child: Column(
                    children: [
                      Container(
                        width: 80,
                        height: 80,
                        decoration: BoxDecoration(
                          color: context.appExtras.panelAlt,
                          borderRadius: BorderRadius.circular(AppTokens.radiusM),
                        ),
                        child: Icon(Icons.inventory_2_outlined,
                            size: 40, color: context.appExtras.muted),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        product.name,
                        style: const TextStyle(
                            fontSize: 20, fontWeight: FontWeight.bold),
                        textAlign: TextAlign.center,
                      ),
                      if (product.category != null &&
                          product.category!.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 4),
                          decoration: BoxDecoration(
                            color: context.appExtras.panelAlt,
                            borderRadius: BorderRadius.circular(AppTokens.radiusM),
                          ),
                          child: Text(
                            product.category!,
                            style: TextStyle(
                                color: context.appExtras.muted,
                                fontSize: 12,
                                fontWeight: FontWeight.w500),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 32),

                // Stats
                Row(
                  children: [
                    Expanded(
                      child: _buildStatItem(
                        context,
                        'Stock',
                        '${product.stock}',
                        StockLevels.needsReorder(product.stock)
                            ? context.appExtras.danger
                            : Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    Container(width: 1, height: 40, color: context.appExtras.border),
                    Expanded(
                      child: _buildStatItem(
                        context,
                        'Price',
                        product.price > 0
                            ? formatMoney(product.price)
                            : '—',
                        Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    Container(width: 1, height: 40, color: context.appExtras.border),
                    Expanded(
                      child: _buildStatItem(
                        context,
                        'Value',
                        product.price > 0
                            ? formatMoney(product.price * product.stock)
                            : '—',
                        context.appExtras.success,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => showStockAdjustDialog(
                          context,
                          ref,
                          product,
                          source: 'product details',
                        ),
                        icon: const Icon(Icons.add_box_outlined, size: 18),
                        label: const Text('Add Stock'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => showStockAdjustDialog(
                          context,
                          ref,
                          product,
                          initialMode: StockAdjustMode.set,
                          source: 'product details',
                        ),
                        icon: const Icon(Icons.tune_outlined, size: 18),
                        label: const Text('Set Stock'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () => showRecordVarianceDialog(
                      context,
                      ref,
                      products: [product],
                      initialProduct: product,
                    ),
                    icon: const Icon(Icons.fact_check_outlined, size: 18),
                    label: const Text('Record Variance'),
                  ),
                ),
                const SizedBox(height: 32),

                // Details
                const Text('Information',
                    style:
                        TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(height: 16),
                _buildDetailRow(context, 'Barcode', product.barcode ?? '-'),
                _buildDetailRow(context, 'Supplier', product.supplier ?? '-'),
                _buildDetailRow(
                    context,
                    'Cost Price',
                    product.costPrice != null
                        ? formatMoney(product.costPrice!)
                        : '-'),
                if (product.costPrice != null && product.price > 0)
                  _buildDetailRow(context, 'Margin',
                      '${((product.price - product.costPrice!) / product.price * 100).toStringAsFixed(1)}%'),
                _buildDetailRow(context, 'Description', product.description ?? '-'),
                if (product.packages.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  const Text('Packages',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  const SizedBox(height: 8),
                  ...product.packages.map((p) {
                    final sell = sellingPriceForPackage(
                      unitPrice: product.price,
                      pkg: p,
                    );
                    return Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: context.appExtras.panelAlt,
                        borderRadius: BorderRadius.circular(AppTokens.radiusS),
                        border: Border.all(color: context.appExtras.border),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: context.appExtras.accentSoft,
                              borderRadius: BorderRadius.circular(AppTokens.radiusS),
                            ),
                            child: Center(
                              child: Text(
                                '${p.unitsPerPackage}',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color:
                                      Theme.of(context).colorScheme.primary,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  p.name,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 14),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _packStockLabel(product, p),
                                  style: TextStyle(
                                      color: context.appExtras.muted, fontSize: 12),
                                ),
                              ],
                            ),
                          ),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              formatMoney(sell),
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 14),
                            ),
                            if (p.packageCostPrice != null)
                              Text(
                                'Cost: ${formatMoney(p.packageCostPrice!)}',
                                style: TextStyle(
                                    color: context.appExtras.muted, fontSize: 11),
                              ),
                            if (p.packageCostPrice != null)
                              Text(
                                'Profit: ${formatMoney((sell - p.packageCostPrice!))}',
                                style: TextStyle(
                                  color: (sell - p.packageCostPrice!) >= 0
                                      ? context.appExtras.success
                                      : context.appExtras.danger,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500,
                                ),
                              )
                            else
                              Text(
                                p.packagePrice != null ? 'fixed' : 'auto',
                                style: TextStyle(
                                    color: context.appExtras.muted, fontSize: 11),
                              ),
                          ],
                        ),
                        ],
                      ),
                    );
                  }),
                  if (product.looseStock > 0)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          Icon(Icons.grain, size: 16, color: context.appExtras.muted),
                          const SizedBox(width: 6),
                          Text(
                            '${product.looseStock} loose units',
                            style: TextStyle(
                                color: context.appExtras.muted, fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 8),
                ],
                _buildDetailRow(context, 'Created',
                    dateFormatter.format(product.createdAt.toLocal())),
                _buildDetailRow(context, 'Updated',
                    dateFormatter.format(product.updatedAt.toLocal())),
                const SizedBox(height: 32),

                const Text('Performance',
                    style:
                        TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(height: 12),
                GridView.count(
                  crossAxisCount: 2,
                  childAspectRatio: 1.9,
                  crossAxisSpacing: 12,
                  mainAxisSpacing: 12,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  children: [
                    _buildMetricCard(
                      context,
                      title: 'Sold Units',
                      value: '$totalSoldUnits',
                      icon: Icons.sell_outlined,
                      color: context.appExtras.muted,
                    ),
                    _buildMetricCard(
                      context,
                      title: 'Sales Count',
                      value: '$totalSalesCount',
                      icon: Icons.receipt_long_outlined,
                      color: context.appExtras.muted,
                    ),
                    _buildMetricCard(
                      context,
                      title: 'Revenue',
                      value: formatMoney(totalSoldRevenue),
                      icon: Icons.attach_money_outlined,
                      color: context.appExtras.success,
                    ),
                    _buildMetricCard(
                      context,
                      title: 'Last Sold',
                      value: lastSoldAt == null
                          ? 'Never'
                          : DateFormat('MMM d').format(lastSoldAt.toLocal()),
                      icon: Icons.schedule_outlined,
                      color: context.appExtras.muted,
                    ),
                  ],
                ),
                const SizedBox(height: 32),

                const Text('Sales History',
                    style:
                        TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(height: 12),
                saleLinesAsync.when(
                  skipLoadingOnReload: true,
                  skipLoadingOnRefresh: true,
                  data: (productSales) {
                    if (productSales.isEmpty) {
                      return _buildEmptyStateCard(
                        context,
                        icon: Icons.receipt_long_outlined,
                        text: 'No sales recorded for this product yet.',
                      );
                    }
                    return _buildSalesHistoryList(context, productSales, dateFormatter);
                  },
                  loading: () => const Center(
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  error: (err, _) => _buildEmptyStateCard(
                        context,
                    icon: Icons.error_outline,
                    text: 'Failed to load sales history: $err',
                  ),
                ),
                const SizedBox(height: 32),

                const Text('Inventory Movements',
                    style:
                        TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                const SizedBox(height: 12),
                movementsAsync.when(
                  skipLoadingOnReload: true,
                  skipLoadingOnRefresh: true,
                  data: (movements) {
                    if (movements.isEmpty) {
                      return _buildEmptyStateCard(
                        context,
                        icon: Icons.swap_vert_outlined,
                        text:
                            'No inventory movement logs yet. New stock changes will appear here.',
                      );
                    }
                    return _buildInventoryMovementsList(
                      context,
                      movements: movements,
                      dateFormatter: dateFormatter,
                    );
                  },
                  loading: () => const Center(
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  error: (err, _) => _buildEmptyStateCard(
                        context,
                    icon: Icons.error_outline,
                    text: 'Failed to load inventory history: $err',
                  ),
                ),
              ],
            ),
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (err, stack) => Center(child: Text('Error: $err')),
      ),
    );
  }

  Widget _buildStatItem(
      BuildContext context, String label, String value, Color valueColor) {
    return Column(
      children: [
        Text(label, style: TextStyle(color: context.appExtras.muted, fontSize: 12)),
        const SizedBox(height: 4),
        Text(
          value,
          style: TextStyle(
              fontSize: 18, fontWeight: FontWeight.bold, color: valueColor),
        ),
      ],
    );
  }

  Widget _buildDetailRow(BuildContext context, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 100,
            child: Text(label,
                style: TextStyle(color: context.appExtras.muted, fontSize: 14)),
          ),
          Expanded(
            child: Text(value,
                style:
                    const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
          ),
        ],
      ),
    );
  }

  Widget _buildMetricCard(
    BuildContext context, {
    required String title,
    required String value,
    required IconData icon,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTokens.radiusM),
        border: Border.all(color: context.appExtras.border),
        color: context.appExtras.panelAlt,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: color),
          const Spacer(),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 2),
          Text(
            title,
            style: TextStyle(color: context.appExtras.muted, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyStateCard(
    BuildContext context, {
    required IconData icon,
    required String text,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        border: Border.all(color: context.appExtras.border),
        color: context.appExtras.panelAlt,
      ),
      child: Row(
        children: [
          Icon(icon, color: context.appExtras.muted),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: context.appExtras.muted, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSalesHistoryList(
    BuildContext context,
    List<ProductSaleLine> entries,
    DateFormat dateFormatter,
  ) {
    final visibleEntries = entries.take(20).toList();
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        border: Border.all(color: context.appExtras.border),
      ),
      child: Column(
        children: visibleEntries.asMap().entries.map((entry) {
          final index = entry.key;
          final saleEntry = entry.value;
          final sale = saleEntry.sale;
          final item = saleEntry.item;
          final qtyLabel = item.packageName != null
              ? '${item.quantity} x ${item.packageName} (${item.baseUnitsSold} units)'
              : '${item.quantity} units';
          final subtitle =
              '$qtyLabel - ${formatMoney(item.price)} each\n${dateFormatter.format(sale.createdAt.toLocal())} - Receipt #${_shortId(sale.id)}';

          return Column(
            children: [
              ListTile(
                dense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                leading: CircleAvatar(
                  radius: 16,
                  backgroundColor: context.appExtras.accentSoft,
                  child: Icon(Icons.sell_outlined,
                      size: 16, color: Theme.of(context).colorScheme.primary),
                ),
                title: Text(
                  item.productName,
                  style: const TextStyle(
                      fontWeight: FontWeight.w600, fontSize: 14),
                ),
                subtitle:
                    Text(subtitle, style: TextStyle(color: context.appExtras.muted)),
                trailing: Text(
                  formatMoney(item.subtotal),
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: context.appExtras.success,
                  ),
                ),
              ),
              if (index != visibleEntries.length - 1)
                const Divider(height: 1, indent: 12, endIndent: 12),
            ],
          );
        }).toList(),
      ),
    );
  }

  Widget _buildInventoryMovementsList(
    BuildContext context, {
    required List<InventoryMovement> movements,
    required DateFormat dateFormatter,
  }) {
    final visibleMovements = movements.take(30).toList();
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        border: Border.all(color: context.appExtras.border),
      ),
      child: Column(
        children: visibleMovements.asMap().entries.map((entry) {
          final index = entry.key;
          final movement = entry.value;
          final isIn = movement.delta > 0;
          final isOut = movement.delta < 0;
          final arrowIcon = isIn
              ? Icons.arrow_upward
              : isOut
                  ? Icons.arrow_downward
                  : Icons.horizontal_rule;
          final arrowColor = isIn
              ? context.appExtras.success
              : isOut
                  ? context.appExtras.danger
                  : context.appExtras.muted;
          final deltaText =
              movement.delta > 0 ? '+${movement.delta}' : '${movement.delta}';
          final reasonText = movement.reasonText;
          final subtitle =
              '$reasonText - ${dateFormatter.format(movement.createdAt.toLocal())}\nStock: ${movement.stockBefore} -> ${movement.stockAfter}';

          return Column(
            children: [
              ListTile(
                dense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                leading: CircleAvatar(
                  radius: 16,
                  backgroundColor: arrowColor.withValues(alpha: 0.12),
                  child: Icon(arrowIcon, size: 16, color: arrowColor),
                ),
                title: Text(
                  movement.delta == 0 ? 'No stock change' : '$deltaText units',
                  style: const TextStyle(
                      fontWeight: FontWeight.w600, fontSize: 14),
                ),
                subtitle:
                    Text(subtitle, style: TextStyle(color: context.appExtras.muted)),
                trailing: movement.referenceId == null
                    ? null
                    : Text(
                        '#${_shortId(movement.referenceId!)}',
                        style: TextStyle(color: context.appExtras.muted, fontSize: 12),
                      ),
              ),
              if (index != visibleMovements.length - 1)
                const Divider(height: 1, indent: 12, endIndent: 12),
            ],
          );
        }).toList(),
      ),
    );
  }

  /// "12 per pack · 3 sealed · could make 5": what the total stock could
  /// make is what can be sold (selling a pack opens others or uses loose
  /// units as needed).
  static String _packStockLabel(Product product, ProductPackage pkg) {
    final parts = <String>[
      '${pkg.unitsPerPackage} units per pack',
      if (pkg.packageCount > 0) '${pkg.packageCount} sealed',
      'could make ${packsAvailable(product, pkg)}',
    ];
    return parts.join(' · ');
  }

  String _shortId(String id) {
    return id.length <= 6 ? id : id.substring(0, 6);
  }

  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit)) {
      return;
    }
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete product?'),
        content: const Text(
            'The product is removed from the catalog on every device. '
            'Past receipts keep their lines.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: dialogContext.appExtras.danger),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final deleted =
        await ref.read(productNotifierProvider.notifier).deleteProduct(productId);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(deleted ? 'Product deleted' : 'The product could not be deleted'),
      ),
    );
    if (deleted) context.pop();
  }
}
