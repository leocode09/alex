import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../models/expense.dart';
import '../../../providers/receipt_provider.dart';
import '../../../services/report_metrics.dart';
import '../../../services/report_period.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import 'report_providers.dart';
import 'report_widgets.dart';
import 'widgets/expense_editor_sheet.dart';

/// Sales tab: what was sold, what was collected and what is still due,
/// cost and profit, expenses, the revenue trend, payment methods and top
/// products. All figures come from [salesReportProvider].
class SalesReportTab extends ConsumerWidget {
  const SalesReportTab({super.key});

  static const int topLimit = 10;
  static const int expenseLimit = 5;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(moneyFormatProvider);
    final report = ref.watch(salesReportProvider);
    final period = ref.watch(reportFiltersProvider.select((f) => f.period));
    final category =
        ref.watch(reportFiltersProvider.select((f) => f.salesCategory));
    return report.when(
      skipLoadingOnReload: true,
      skipLoadingOnRefresh: true,
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('Error: $e')),
      data: (r) => _SalesBody(report: r, period: period, category: category),
    );
  }
}

class _SalesBody extends ConsumerWidget {
  const _SalesBody({
    required this.report,
    required this.period,
    required this.category,
  });

  final SalesReport report;
  final ReportPeriod period;
  final String? category;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final m = report.metrics;
    final hasCost = m.costedItems > 0;

    var costNote = '';
    var costTone = ReportTone.muted;
    if (report.costError) {
      costNote = 'Cost data unavailable';
      costTone = ReportTone.danger;
    } else if (report.costLoading && !hasCost) {
      costNote = 'Cost data loading';
      costTone = ReportTone.warning;
    } else if (m.missingCostItems > 0) {
      costNote = 'Missing cost: ${formatCount(m.missingCostItems)} items';
      costTone = ReportTone.warning;
    } else if (m.estimatedCostItems > 0) {
      costNote = 'Some costs estimated';
      costTone = ReportTone.warning;
    }

    var expenseNote = '';
    var expenseTone = ReportTone.muted;
    if (report.expenseError) {
      expenseNote = 'Expense data unavailable';
      expenseTone = ReportTone.danger;
    } else if (report.expenseLoading && report.expenses.isEmpty) {
      expenseNote = 'Expense data loading';
      expenseTone = ReportTone.warning;
    } else if (report.expenses.isNotEmpty) {
      expenseNote = '${formatCount(report.expenses.length)} entries';
    }

    final products = report.topByRevenue.length;
    return ListView(
      padding: const EdgeInsets.all(AppTokens.space3),
      children: [
        if (category != null)
          ReportNote(
            'Showing invoices that contain $category. Gross and net sales, '
            'discounts, cost, profit, the trend and top products count only '
            '$category lines; orders, collected, outstanding and payment '
            'methods are whole invoices.',
            icon: Icons.filter_list,
          ),
        ReportSummaryGrid(items: [
          SummaryItem('Gross sales', formatReportMoney(m.grossSales),
              subtitle: 'Before discounts'),
          SummaryItem('Discounts', formatReportMoney(m.discounts)),
          SummaryItem(
            'Net sales',
            formatReportMoney(m.netSales),
            subtitle: m.creditUsed > 0.005
                ? 'Store credit used: ${formatReportMoney(m.creditUsed)}'
                : '',
          ),
          SummaryItem(
            'Collected',
            formatReportMoney(m.collected),
            subtitle: m.recordedSales > 0
                ? '${formatPercent(m.collected / m.recordedSales)} of billed'
                : '',
          ),
          SummaryItem(
            'Outstanding',
            formatReportMoney(m.outstanding),
            subtitle: m.outstanding > 0.005 ? 'Pay Later and part-paid' : '',
            tone: m.outstanding > 0.005 ? ReportTone.danger : ReportTone.muted,
          ),
          SummaryItem(
            'Repayments',
            formatReportMoney(report.repaid),
            subtitle: report.repaymentCount > 0
                ? '${formatCount(report.repaymentCount)} received in this period'
                : 'Received in this period',
          ),
          SummaryItem(
            'Orders',
            formatCount(m.orders),
            subtitle:
                m.orders > 0 ? 'Avg ${formatReportMoney(m.avgOrder)}' : '',
          ),
          SummaryItem('COGS', hasCost ? formatReportMoney(m.cogs) : 'N/A',
              subtitle: costNote, tone: costTone),
          SummaryItem(
              'Profit', hasCost ? formatReportMoney(m.grossProfit) : 'N/A',
              subtitle: costNote, tone: costTone),
          SummaryItem(
            'Margin',
            hasCost && m.netSales > 0 ? formatPercent(m.grossMargin) : 'N/A',
          ),
          SummaryItem('Expenses', formatReportMoney(report.totalExpenses),
              subtitle: expenseNote, tone: expenseTone),
          SummaryItem(
            'Balance',
            hasCost ? formatReportMoney(report.balance) : 'N/A',
            subtitle: category != null
                ? 'Profit - all expenses'
                : 'Profit - Expenses',
            tone: hasCost && report.balance < 0
                ? ReportTone.danger
                : ReportTone.muted,
          ),
          SummaryItem(
            'Items sold',
            formatCount(m.itemsSold),
            subtitle: products > 0
                ? '${formatCount(products)} products'
                    '${m.packagesSold > 0 ? ' | packages as units' : ''}'
                : '',
          ),
          if (m.packagesSold > 0)
            SummaryItem(
              'Packages sold',
              formatCount(m.packagesSold),
              subtitle: '+ ${formatCount(m.singlesSold)} sold single',
            ),
        ]),
        const SizedBox(height: AppTokens.space2),
        Text(
          category != null
              ? 'Net sales - Cost = Profit ($category lines). Expenses and '
                  'balance are not filtered by category.'
              : 'Net sales - Cost = Profit. Profit - Expenses = Balance. '
                  'Collected + Outstanding = Net sales'
                  '${m.creditUsed > 0.005 ? ' - store credit used' : ''}.',
          style: TextStyle(fontSize: 12, color: context.appExtras.muted),
        ),
        _ExpensesSection(report: report, period: period),
        if (report.sales.isEmpty) ...[
          const SizedBox(height: AppTokens.space4),
          const ReportEmptyText('No sales in this period.'),
        ] else ...[
          ReportSectionTitle('Net sales trend (${period.label})'),
          SizedBox(height: 220, child: RevenueChart(series: report.series)),
          const ReportSectionTitle('Payment methods',
              caption: 'Billed per method (Pay Later counts as due)'),
          for (final entry in report.payments)
            ReportListRow(
              title: entry.key,
              value: formatReportMoney(entry.value.total),
              subtitle: '${formatCount(entry.value.count)} sales | '
                  '${formatPercent(m.recordedSales > 0 ? entry.value.total / m.recordedSales : 0)}',
            ),
          _TopProducts(
            title: 'Top products by net sales',
            entries: report.topByRevenue,
            value: (p) => formatReportMoney(p.revenue),
            subtitle: (p) => p.breakdown.isEmpty
                ? '${formatCount(p.units)} units'
                : '${formatCount(p.units)} units: ${p.breakdown}',
          ),
          _TopProducts(
            title: 'Top products by units',
            entries: report.topByUnits,
            value: (p) => formatCount(p.units),
            subtitle: (p) => p.breakdown.isEmpty
                ? 'Net sales: ${formatReportMoney(p.revenue)}'
                : '${p.breakdown} | '
                    'Net sales: ${formatReportMoney(p.revenue)}',
          ),
          if (report.packagesSold.isNotEmpty)
            _PackagesSold(entries: report.packagesSold),
        ],
        const SizedBox(height: AppTokens.space4),
      ],
    );
  }
}

/// Packages sold in the period: one row per product and package kind
/// ("Red Bull, Carton (24)": 3 packages = 72 units).
class _PackagesSold extends StatelessWidget {
  const _PackagesSold({required this.entries});

  final List<({ProductPerformance product, PackageSold package})> entries;

  @override
  Widget build(BuildContext context) {
    Widget row(({ProductPerformance product, PackageSold package}) e) {
      final count = e.package.count;
      return ReportListRow(
        title: '${e.product.name}, ${e.package.label}',
        value: '${formatCount(count)} pkg${count == 1 ? '' : 's'}',
        subtitle: '${formatCount(count * e.package.unitsPerPackage)} units'
            '${e.product.singles > 0 ? ' | ${formatCount(e.product.singles)} '
                'sold single' : ''}',
      );
    }

    const title = 'Packages sold';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const ReportSectionTitle(title,
            caption: 'Per product and package (size in brackets)'),
        ...entries.take(SalesReportTab.topLimit).map(row),
        if (entries.length > SalesReportTab.topLimit)
          ReportViewAllButton(
            count: entries.length,
            onPressed: () => showReportListSheet(
              context,
              title: title,
              itemCount: entries.length,
              itemBuilder: (_, i) => row(entries[i]),
            ),
          ),
      ],
    );
  }
}

class _TopProducts extends StatelessWidget {
  const _TopProducts({
    required this.title,
    required this.entries,
    required this.value,
    required this.subtitle,
  });

  final String title;
  final List<ProductPerformance> entries;
  final String Function(ProductPerformance) value;
  final String Function(ProductPerformance) subtitle;

  @override
  Widget build(BuildContext context) {
    Widget row(ProductPerformance p) => ReportListRow(
          title: p.name,
          value: value(p),
          subtitle: subtitle(p),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ReportSectionTitle(title),
        if (entries.isEmpty)
          const ReportEmptyText('No products sold.')
        else
          ...entries.take(SalesReportTab.topLimit).map(row),
        if (entries.length > SalesReportTab.topLimit)
          ReportViewAllButton(
            count: entries.length,
            onPressed: () => showReportListSheet(
              context,
              title: title,
              itemCount: entries.length,
              itemBuilder: (_, i) => row(entries[i]),
            ),
          ),
      ],
    );
  }
}

class _ExpensesSection extends ConsumerWidget {
  const _ExpensesSection({required this.report, required this.period});

  final SalesReport report;
  final ReportPeriod period;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final expenses = report.expenses;
    Widget row(Expense e) => _ExpenseRow(expense: e);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ReportSectionTitle(
          'Expenses',
          action: TextButton.icon(
            onPressed: () => showExpenseEditorSheet(context),
            icon: const Icon(Icons.add),
            label: const Text('Add expense'),
          ),
        ),
        if (report.expenseError)
          const ReportEmptyText('Failed to load expenses.')
        else if (expenses.isEmpty)
          ReportEmptyText(report.hasAnyExpense
              ? 'No expenses for ${period.label.toLowerCase()}.'
              : 'No expenses added yet.')
        else
          ...expenses.take(SalesReportTab.expenseLimit).map(row),
        if (expenses.length > SalesReportTab.expenseLimit)
          ReportViewAllButton(
            count: expenses.length,
            onPressed: () => showReportListSheet(
              context,
              title: 'Expenses (${period.label})',
              itemCount: expenses.length,
              // Rows read the live report, so edits and deletes made from
              // the sheet show at once (deleted ones leave the list).
              itemBuilder: (_, i) => Consumer(builder: (context, ref, _) {
                final live =
                    ref.watch(salesReportProvider).valueOrNull?.expenses ??
                        expenses;
                return i < live.length ? row(live[i]) : const SizedBox.shrink();
              }),
            ),
          ),
      ],
    );
  }
}

class _ExpenseRow extends ConsumerWidget {
  const _ExpenseRow({required this.expense});

  final Expense expense;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final extras = context.appExtras;
    final note = expense.note;
    final when = DateFormat('d MMM y').format(expense.createdAt);
    return ReportListRow(
      title: expense.title,
      subtitle: note != null && note.isNotEmpty ? '$when · $note' : when,
      value: formatReportMoney(expense.amount),
      valueColor: extras.danger,
      onTap: () => showExpenseEditorSheet(context, existing: expense),
      trailing: IconButton(
        tooltip: 'Delete expense',
        visualDensity: VisualDensity.compact,
        onPressed: () => confirmDeleteExpense(context, ref, expense),
        icon: Icon(Icons.delete_outline, color: extras.danger),
      ),
    );
  }
}

/// Net sales per hour, day or month with money and time axes.
class RevenueChart extends StatelessWidget {
  const RevenueChart({super.key, required this.series});

  final RevenueSeries series;

  String _bottomLabel(DateTime t) {
    switch (series.unit) {
      case RevenueBucket.hour:
        return DateFormat('HH').format(t);
      case RevenueBucket.day:
        return DateFormat('d MMM').format(t);
      case RevenueBucket.month:
        return DateFormat('MMM yy').format(t);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (series.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final labelStyle = TextStyle(fontSize: 10, color: extras.muted);
    final count = series.starts.length;
    final interval = (count / 6).ceil().clamp(1, count).toDouble();
    final maxY = series.maxValue > 0 ? series.maxValue * 1.15 : 1.0;
    return LineChart(
      LineChartData(
        minX: 0,
        maxX: (count - 1).toDouble().clamp(1, double.infinity),
        minY: 0,
        maxY: maxY,
        gridData: FlGridData(
          drawVerticalLine: false,
          horizontalInterval: maxY / 4,
          getDrawingHorizontalLine: (_) =>
              FlLine(color: extras.border, strokeWidth: AppTokens.border),
        ),
        borderData: FlBorderData(show: false),
        lineTouchData: LineTouchData(
          touchTooltipData: LineTouchTooltipData(
            getTooltipColor: (_) => theme.colorScheme.inverseSurface,
            getTooltipItems: (spots) => [
              for (final s in spots)
                LineTooltipItem(
                  '${_bottomLabel(series.starts[s.x.toInt()])}\n'
                  '${formatMoney(s.y, grouped: true)}',
                  TextStyle(
                    color: theme.colorScheme.onInverseSurface,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
        ),
        titlesData: FlTitlesData(
          topTitles:
              const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles:
              const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 48,
              interval: maxY / 4,
              getTitlesWidget: (value, meta) {
                if (value == meta.max) return const SizedBox.shrink();
                return Text(formatMoneyCompact(value), style: labelStyle);
              },
            ),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 22,
              interval: interval,
              getTitlesWidget: (value, meta) {
                final i = value.round();
                if (i < 0 || i >= count || value != i.toDouble()) {
                  return const SizedBox.shrink();
                }
                return Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child:
                      Text(_bottomLabel(series.starts[i]), style: labelStyle),
                );
              },
            ),
          ),
        ),
        lineBarsData: [
          LineChartBarData(
            spots: [
              for (var i = 0; i < count; i++)
                FlSpot(i.toDouble(), series.values[i]),
            ],
            isCurved: true,
            preventCurveOverShooting: true,
            color: theme.colorScheme.primary,
            barWidth: 2.5,
            dotData: FlDotData(show: count == 1),
            belowBarData: BarAreaData(
              show: true,
              color: theme.colorScheme.primary.withValues(alpha: 0.08),
            ),
          ),
        ],
      ),
    );
  }
}
