import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/inventory_movement.dart';
import '../../../models/product.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../services/report_query.dart';
import '../../design_system/app_tokens.dart';
import 'report_providers.dart';
import 'report_widgets.dart';

/// Stock on hand and its value, category split, variances in the period
/// and stock alerts. Figures come from [inventoryReportProvider].
class InventoryReportTab extends ConsumerWidget {
  const InventoryReportTab({super.key});

  static const int listLimit = 5;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(moneyFormatProvider);
    final report = ref.watch(inventoryReportProvider);
    final period = ref.watch(reportFiltersProvider.select((f) => f.period));
    return report.when(
      skipLoadingOnReload: true,
      skipLoadingOnRefresh: true,
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('Error: $e')),
      data: (r) {
        final value = r.stockValue;
        final stats = InventoryVarianceStats.fromMovements(r.variances);
        Widget varianceRow(InventoryMovement m) {
          final sign = m.delta > 0 ? '+' : '';
          return ReportListRow(
            title: m.productName,
            value: '$sign${formatCount(m.delta)} units',
            subtitle: '${varianceReasonLabel(m.reason)} | '
                'Stock ${m.stockBefore} -> ${m.stockAfter}',
          );
        }

        return ListView(
          padding: const EdgeInsets.all(AppTokens.space3),
          children: [
            ReportSummaryGrid(items: [
              SummaryItem('Products', formatCount(r.products.length)),
              SummaryItem(
                'Units on hand',
                formatCount(r.totalUnits),
                subtitle: r.negativeStockItems > 0
                    ? '${formatCount(r.negativeStockItems)} below zero'
                    : '',
                tone: ReportTone.danger,
              ),
              SummaryItem(
                'Low stock',
                formatCount(r.lowStock.length),
                subtitle: r.lowStock.isNotEmpty ? 'Reorder soon' : '',
                tone: ReportTone.warning,
              ),
              SummaryItem(
                'Out of stock',
                formatCount(r.outOfStock.length),
                subtitle: r.outOfStock.isNotEmpty ? 'Restock' : '',
                tone: ReportTone.danger,
              ),
              SummaryItem('Retail value', formatReportMoney(value.retail)),
              SummaryItem(
                'Cost value',
                value.costedUnits > 0 ? formatReportMoney(value.cost) : 'N/A',
                subtitle: value.missingCostUnits > 0
                    ? 'Missing cost: ${formatCount(value.missingCostUnits)} units'
                    : '',
                tone: ReportTone.warning,
              ),
              SummaryItem(
                'Variances',
                formatCount(stats.totalLogs),
                subtitle: period.label,
              ),
              SummaryItem(
                'Variance net',
                '${stats.netUnits > 0 ? '+' : ''}${formatCount(stats.netUnits)}',
                subtitle: 'In: +${formatCount(stats.unitsAdded)} | '
                    'Out: -${formatCount(stats.unitsRemoved)}',
                tone: stats.netUnits < 0 ? ReportTone.danger : ReportTone.muted,
              ),
              SummaryItem(
                'Variance cost',
                formatReportMoney(stats.costImpact),
                subtitle: 'Retail: ${formatReportMoney(stats.retailImpact)}',
              ),
            ]),
            if (r.variancesTruncated) ...[
              const SizedBox(height: AppTokens.space2),
              const ReportNote(
                'The stock movement log only keeps the newest entries, so '
                'variances from the start of this period may be missing.',
              ),
            ],
            const ReportSectionTitle('Stock by category',
                caption: 'Units on hand (stock below zero counts as none)'),
            SizedBox(
              height: 200,
              child: r.categoryUnits.isEmpty
                  ? const Center(child: ReportEmptyText('No stock on hand.'))
                  : _CategoryPie(entries: r.categoryUnits),
            ),
            const ReportSectionTitle('Top stock value'),
            if (r.topValue.isEmpty)
              const ReportEmptyText('No inventory data.')
            else
              for (final t in r.topValue)
                ReportListRow(
                  title: t.product.name,
                  value: formatReportMoney(t.value),
                  subtitle: '${formatCount(t.product.stock)} units',
                ),
            ReportSectionTitle('Variances (${period.label})'),
            if (r.variances.isEmpty)
              const ReportEmptyText('No variance records for this period.')
            else
              ...r.variances.take(listLimit).map(varianceRow),
            if (r.variances.length > listLimit)
              ReportViewAllButton(
                count: r.variances.length,
                onPressed: () => showReportListSheet(
                  context,
                  title: 'Variances (${period.label})',
                  itemCount: r.variances.length,
                  itemBuilder: (_, i) => varianceRow(r.variances[i]),
                ),
              ),
            if (r.topVarianceProducts.isNotEmpty) ...[
              const ReportSectionTitle('Top variance products',
                  caption: 'Units moved by variances'),
              for (final e in r.topVarianceProducts.take(listLimit))
                ReportListRow(
                  title: e.key,
                  value: '${formatCount(e.value)} units',
                ),
            ],
            const ReportSectionTitle('Low stock'),
            if (r.lowStock.isEmpty)
              const ReportEmptyText('No low stock items.')
            else
              for (final p in r.lowStock.take(listLimit))
                ReportListRow(
                  title: p.name,
                  value: '${formatCount(p.stock)} left',
                  subtitle: p.stock <= StockLevels.lowThreshold ~/ 2
                      ? 'Reorder'
                      : 'Low',
                ),
            if (r.outOfStock.isNotEmpty) ...[
              const ReportSectionTitle('Out of stock'),
              for (final p in r.outOfStock.take(listLimit))
                ReportListRow(
                  title: p.name,
                  value: '${formatCount(p.stock)} units',
                  subtitle: p.stock < 0
                      ? 'Below zero: count and restock'
                      : 'Restock',
                ),
            ],
            const SizedBox(height: AppTokens.space4),
          ],
        );
      },
    );
  }
}

class _CategoryPie extends StatelessWidget {
  const _CategoryPie({required this.entries});

  final List<MapEntry<String, int>> entries;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final total = entries.fold<int>(0, (sum, e) => sum + e.value);
    // One hue at stepped strengths instead of a rainbow.
    const strengths = [1.0, 0.8, 0.62, 0.46, 0.34, 0.24, 0.16];
    Color colorAt(int i) =>
        scheme.primary.withValues(alpha: strengths[i % strengths.length]);
    final pie = PieChart(
      PieChartData(
        sectionsSpace: 0,
        centerSpaceRadius: 40,
        sections: [
          for (var i = 0; i < entries.length; i++)
            PieChartSectionData(
              color: colorAt(i),
              value: entries[i].value.toDouble(),
              title: total > 0
                  ? '${(entries[i].value / total * 100).toStringAsFixed(0)}%'
                  : '',
              radius: 50,
              titleStyle: TextStyle(
                color: i < 2 ? scheme.onPrimary : scheme.onSurface,
                fontSize: 12,
              ),
            ),
        ],
      ),
    );
    return Row(
      children: [
        Expanded(child: pie),
        const SizedBox(width: AppTokens.space2),
        SizedBox(
          width: 140,
          child: ListView(
            children: [
              for (var i = 0; i < entries.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: colorAt(i),
                          borderRadius:
                              BorderRadius.circular(AppTokens.radiusS / 4),
                        ),
                      ),
                      const SizedBox(width: AppTokens.space1),
                      Expanded(
                        child: Text(
                          '${entries[i].key} (${formatCount(entries[i].value)})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
