import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../models/inventory_movement.dart';
import '../../../models/product.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_panel.dart';
import '../../design_system/widgets/app_stat_tile.dart';
import 'widgets/package_quantity.dart';
import 'widgets/stock_adjust_dialogs.dart';
import 'widgets/stock_invoice_access.dart';

/// Restock & Variance: stock alerts, bulk restock and physical counts.
/// Opened from the Inventory (catalog) tab; every change asks the
/// adjust-stock PIN itself, so opening the page does not.
class InventoryPage extends ConsumerWidget {
  const InventoryPage({super.key});

  static const _emptyStats = InventoryVarianceStats(
    totalLogs: 0,
    matchedLogs: 0,
    adjustedLogs: 0,
    unitsAdded: 0,
    unitsRemoved: 0,
    netUnits: 0,
    retailImpact: 0.0,
    costImpact: 0.0,
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(moneyFormatProvider);
    final productsAsync = ref.watch(productsProvider);
    // Derived providers keep the fold/sort/filter work out of build(): they
    // recompute once per underlying list change instead of on every frame.
    final varianceStats =
        ref.watch(inventoryVarianceStatsProvider).asData?.value ?? _emptyStats;
    final totalUnits =
        ref.watch(inventoryTotalUnitsProvider).asData?.value ?? 0;
    final lowStockItems =
        ref.watch(inventoryLowStockItemsProvider).asData?.value ??
            const <Product>[];
    final outOfStockItems =
        ref.watch(inventoryOutOfStockItemsProvider).asData?.value ??
            const <Product>[];
    final recentStats =
        ref.watch(recentInventoryVarianceStatsProvider).asData?.value ??
            _emptyStats;
    final recentLogs =
        ref.watch(recentInventoryVarianceLogsProvider).asData?.value ??
            const <InventoryMovement>[];

    return Scaffold(
      // Not "Inventory": that is the catalog tab this page is opened from
      // (which also carries the stock receipts shortcut).
      appBar: AppBar(
        title: const Text('Restock & Variance',
            style: TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
      ),
      body: productsAsync.when(
        data: (products) => _Content(
          products: products,
          totalUnits: totalUnits,
          lowStockItems: lowStockItems,
          outOfStockItems: outOfStockItems,
          recentStats: recentStats,
          recentLogs: recentLogs,
          varianceStats: varianceStats,
        ),
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (err, _) => Center(child: Text('Error: $err')),
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
      ),
    );
  }
}

class _Content extends ConsumerWidget {
  const _Content({
    required this.products,
    required this.totalUnits,
    required this.lowStockItems,
    required this.outOfStockItems,
    required this.recentStats,
    required this.recentLogs,
    required this.varianceStats,
  });

  final List<Product> products;
  final int totalUnits;
  final List<Product> lowStockItems;
  final List<Product> outOfStockItems;
  final InventoryVarianceStats recentStats;
  final List<InventoryMovement> recentLogs;
  final InventoryVarianceStats varianceStats;

  static String _signed(int value) => value > 0 ? '+$value' : '$value';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final extras = context.appExtras;
    final alertItems = [...outOfStockItems, ...lowStockItems].take(12).toList();
    final dateFormatter = DateFormat('MMM d, h:mm a');

    Widget pair(Widget a, Widget b) => Row(
          children: [
            Expanded(child: a),
            const SizedBox(width: AppTokens.space2),
            Expanded(child: b),
          ],
        );

    return ListView(
      padding: const EdgeInsets.all(AppTokens.space3),
      children: [
        pair(
          AppStatTile(
            label: 'Products',
            value: '${products.length}',
            icon: Icons.inventory_2_outlined,
          ),
          AppStatTile(
            label: 'Units',
            value: '$totalUnits',
            icon: Icons.layers_outlined,
          ),
        ),
        const SizedBox(height: AppTokens.space2),
        pair(
          AppStatTile(
            label: 'Low Stock',
            value: '${lowStockItems.length}',
            icon: Icons.warning_amber_rounded,
            tone: lowStockItems.isNotEmpty ? extras.warning : null,
          ),
          AppStatTile(
            label: 'Out of Stock',
            value: '${outOfStockItems.length}',
            icon: Icons.remove_shopping_cart_outlined,
            tone: outOfStockItems.isNotEmpty ? extras.danger : null,
          ),
        ),
        const SizedBox(height: AppTokens.space2),
        pair(
          AppStatTile(
            label: 'Variance (7d)',
            value: '${recentStats.totalLogs}',
            icon: Icons.fact_check_outlined,
            tone: recentStats.adjustedLogs > 0 ? extras.warning : null,
          ),
          AppStatTile(
            label: 'Net Units (7d)',
            value: _signed(recentStats.netUnits),
            icon: Icons.balance_outlined,
            tone: recentStats.netUnits < 0 ? extras.danger : null,
          ),
        ),
        const SizedBox(height: AppTokens.space4),
        const _SectionTitle('Stock Alerts'),
        if (alertItems.isEmpty)
          const AppPanel(
            child: Text('All products are sufficiently stocked.'),
          )
        else
          AppPanel(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (var i = 0; i < alertItems.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  _AlertRow(product: alertItems[i]),
                ],
              ],
            ),
          ),
        const SizedBox(height: AppTokens.space4),
        const _SectionTitle('Actions'),
        StockReceiptsEntry(
          child: Padding(
            padding: const EdgeInsets.only(bottom: AppTokens.space1),
            child: _ActionTile(
              title: 'Stock receipts',
              icon: Icons.receipt_long_outlined,
              onTap: () => StockInvoiceAccess.open(context),
            ),
          ),
        ),
        _ActionTile(
          title: 'Restock Low Stock',
          icon: Icons.add_shopping_cart_outlined,
          onTap: () => _showBulkRestockDialog(
            context,
            ref,
            [...lowStockItems, ...outOfStockItems],
          ),
        ),
        const SizedBox(height: AppTokens.space1),
        _ActionTile(
          title: 'Record Variance',
          icon: Icons.fact_check_outlined,
          onTap: () =>
              showRecordVarianceDialog(context, ref, products: products),
        ),
        const SizedBox(height: AppTokens.space4),
        const _SectionTitle('Variance Overview'),
        _VarianceOverview(stats: varianceStats),
        const SizedBox(height: AppTokens.space4),
        const _SectionTitle('Recent Variances'),
        if (recentLogs.isEmpty)
          const AppPanel(
            child: Text(
              'No variance records yet. Use "Record Variance" to start '
              'tracking inventory discrepancies.',
            ),
          )
        else
          AppPanel(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (var i = 0; i < recentLogs.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  _VarianceRow(
                    movement: recentLogs[i],
                    dateFormatter: dateFormatter,
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Future<void> _showBulkRestockDialog(
    BuildContext context,
    WidgetRef ref,
    List<Product> items,
  ) async {
    if (items.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No low-stock products to restock')),
      );
      return;
    }
    if (!await ensureCanAdjustStock(
      context,
      title: 'Bulk Restock',
      subtitle: 'Enter PIN to restock low-stock products',
    )) {
      return;
    }
    if (!context.mounted) return;
    final received = await showDialog<Map<String, PackageQuantity>>(
      context: context,
      builder: (_) => _BulkRestockDialog(products: items),
    );
    if (received == null || received.isEmpty || !context.mounted) return;

    final success =
        await ref.read(productNotifierProvider.notifier).applyStockChanges(
              {for (final e in received.entries) e.key: e.value.units},
              syncReason: 'product_bulk_restocked',
              movementReason: 'bulk_restock',
              note: 'Bulk restock from inventory page',
              sealedPackages: {
                for (final e in received.entries)
                  if (e.value.packages.isNotEmpty) e.key: e.value.packages,
              },
            );
    if (!context.mounted) return;
    final units = received.values.fold<int>(0, (sum, q) => sum + q.units);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(success
            ? 'Restocked ${received.length} products, $units units in all'
            : 'Bulk restock failed'),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppTokens.space2),
      child: Text(
        text,
        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
      ),
    );
  }
}

class _AlertRow extends ConsumerWidget {
  const _AlertRow({required this.product});

  final Product product;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final extras = context.appExtras;
    final isOut = StockLevels.isOut(product.stock);
    final tone = isOut ? extras.danger : extras.warning;
    return ListTile(
      leading: Icon(
        isOut ? Icons.error_outline : Icons.warning_amber_rounded,
        color: tone,
      ),
      title: Text(product.name,
          style: const TextStyle(fontWeight: FontWeight.w500)),
      subtitle: Text(
        isOut
            ? 'Out of stock'
            : '${product.stock} left (reorder <= ${StockLevels.lowThreshold})',
        style: TextStyle(color: extras.muted, fontSize: 12),
      ),
      trailing: TextButton(
        onPressed: () => showStockAdjustDialog(
          context,
          ref,
          product,
          source: 'inventory page',
        ),
        child: const Text('Adjust'),
      ),
    );
  }
}

class _VarianceRow extends StatelessWidget {
  const _VarianceRow({required this.movement, required this.dateFormatter});

  final InventoryMovement movement;
  final DateFormat dateFormatter;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final delta = movement.delta;
    final tone = delta > 0
        ? extras.success
        : delta < 0
            ? extras.danger
            : extras.muted;
    return ListTile(
      dense: true,
      leading: Icon(
        delta > 0
            ? Icons.arrow_upward
            : delta < 0
                ? Icons.arrow_downward
                : Icons.horizontal_rule,
        size: 18,
        color: tone,
      ),
      title: Text(
        movement.productName,
        style: const TextStyle(fontWeight: FontWeight.w500),
      ),
      subtitle: Text(
        '${movement.reasonText} - '
        '${dateFormatter.format(movement.createdAt.toLocal())}\n'
        'Stock: ${movement.stockBefore} -> ${movement.stockAfter}',
        style: TextStyle(color: extras.muted, fontSize: 12),
      ),
      trailing: Text(
        delta == 0 ? 'OK' : _Content._signed(delta),
        style: TextStyle(fontWeight: FontWeight.w700, color: tone),
      ),
    );
  }
}

class _VarianceOverview extends StatelessWidget {
  const _VarianceOverview({required this.stats});

  final InventoryVarianceStats stats;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final netTone = stats.netUnits > 0
        ? extras.success
        : stats.netUnits < 0
            ? extras.danger
            : extras.muted;
    final small = TextStyle(color: extras.muted, fontSize: 12);
    return AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Logs: ${stats.totalLogs} (${stats.adjustedLogs} adjusted, '
            '${stats.matchedLogs} matched)',
            style: small,
          ),
          const SizedBox(height: AppTokens.space1),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Added: +${stats.unitsAdded}',
                  style: TextStyle(
                      fontWeight: FontWeight.w600, color: extras.success),
                ),
              ),
              Expanded(
                child: Text(
                  'Removed: -${stats.unitsRemoved}',
                  style: TextStyle(
                      fontWeight: FontWeight.w600, color: extras.danger),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.space1),
          Text(
            'Net units: ${_Content._signed(stats.netUnits)}',
            style: TextStyle(fontWeight: FontWeight.w700, color: netTone),
          ),
          const SizedBox(height: 4),
          Text('Cost impact: ${formatMoney(stats.costImpact)}', style: small),
          Text('Retail impact: ${formatMoney(stats.retailImpact)}',
              style: small),
        ],
      ),
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.title,
    required this.icon,
    required this.onTap,
  });

  final String title;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return AppPanel(
      padding: EdgeInsets.zero,
      onTap: onTap,
      child: ListTile(
        leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w500)),
        trailing: Icon(Icons.chevron_right, color: context.appExtras.muted),
      ),
    );
  }
}

/// Restock several products at once: one number for all of them, and
/// for each product its own packages and units (which win over the one
/// number). Resolves to what each product received.
class _BulkRestockDialog extends StatefulWidget {
  const _BulkRestockDialog({required this.products});

  final List<Product> products;

  @override
  State<_BulkRestockDialog> createState() => _BulkRestockDialogState();
}

class _BulkRestockDialogState extends State<_BulkRestockDialog> {
  final _all = TextEditingController();
  late final Map<String, PackageQuantityController> _each = {
    for (final p in widget.products) p.id: PackageQuantityController(p),
  };
  String? _error;

  @override
  void dispose() {
    _all.dispose();
    for (final c in _each.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _save() {
    final all = int.tryParse(_all.text.trim()) ?? 0;
    final received = <String, PackageQuantity>{};
    for (final p in widget.products) {
      final own = _each[p.id]!;
      final quantity = own.typedAnything
          ? own.value
          : PackageQuantity(units: all, singles: all);
      if (quantity.units > 0) received[p.id] = quantity;
    }
    if (received.isEmpty) {
      setState(() => _error = 'Enter a quantity');
      return;
    }
    Navigator.of(context).pop(received);
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final size = MediaQuery.sizeOf(context);
    return AlertDialog(
      title: const Text('Restock Low Stock'),
      content: SizedBox(
        width: 480,
        height: size.height * 0.6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Products affected: ${widget.products.length}'),
            const SizedBox(height: AppTokens.space2),
            TextField(
              key: const ValueKey('bulk-restock-all'),
              controller: _all,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                labelText: 'Same units for every product',
                helperText: 'Or type each product below',
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: AppTokens.space1),
              Text(_error!, style: TextStyle(color: extras.danger)),
            ],
            const SizedBox(height: AppTokens.space2),
            Divider(height: 1, color: extras.border),
            Expanded(
              child: ListView.separated(
                itemCount: widget.products.length,
                separatorBuilder: (_, __) =>
                    Divider(height: 1, color: extras.border),
                itemBuilder: (context, i) {
                  final p = widget.products[i];
                  return Padding(
                    padding:
                        const EdgeInsets.symmetric(vertical: AppTokens.space2),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '${p.name}  ·  ${p.stock} left',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: AppTokens.space1),
                        PackageQuantityFields(
                          controller: _each[p.id]!,
                          keyPrefix: 'bulk-${p.id}',
                          autofocus: false,
                          dense: true,
                          unitsLabel: 'Units',
                          totalText: (total) => 'Adds $total units',
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Restock')),
      ],
    );
  }
}
