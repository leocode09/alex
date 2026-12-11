import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/receipt_provider.dart';
import '../../design_system/app_tokens.dart';
import 'report_providers.dart';
import 'report_widgets.dart';

/// Orders and net sales per person who made the sales.
class StaffReportTab extends ConsumerWidget {
  const StaffReportTab({super.key});

  static const int listLimit = 10;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(moneyFormatProvider);
    final report = ref.watch(staffReportProvider);
    return report.when(
      skipLoadingOnReload: true,
      skipLoadingOnRefresh: true,
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('Error: $e')),
      data: (r) {
        final top = r.rows.isEmpty ? null : r.rows.first;
        final mostOrders = r.rows.isEmpty
            ? null
            : r.rows.reduce((a, b) => b.orders > a.orders ? b : a);
        String name(String id) => id.trim().isEmpty ? 'Unknown' : id;
        Widget row(({String employeeId, int orders, double netSales}) e) =>
            ReportListRow(
              title: name(e.employeeId),
              value: formatReportMoney(e.netSales),
              subtitle: '${formatCount(e.orders)} orders | '
                  '${formatPercent(r.netSales > 0 ? e.netSales / r.netSales : 0)}',
            );
        return ListView(
          padding: const EdgeInsets.all(AppTokens.space3),
          children: [
            ReportSummaryGrid(items: [
              SummaryItem('Active staff', formatCount(r.rows.length)),
              SummaryItem('Orders', formatCount(r.orders)),
              SummaryItem('Net sales', formatReportMoney(r.netSales)),
              SummaryItem(
                'Avg. order',
                r.orders > 0 ? formatReportMoney(r.netSales / r.orders) : 'N/A',
              ),
              SummaryItem(
                'Top seller',
                top == null ? 'N/A' : name(top.employeeId),
                subtitle: top == null ? '' : formatReportMoney(top.netSales),
              ),
              SummaryItem(
                'Most orders',
                mostOrders == null ? 'N/A' : name(mostOrders.employeeId),
                subtitle: mostOrders == null
                    ? ''
                    : '${formatCount(mostOrders.orders)} orders',
              ),
            ]),
            const ReportSectionTitle('Performance',
                caption: 'Net sales per person'),
            if (r.rows.isEmpty)
              const ReportEmptyText('No sales in this period.')
            else
              ...r.rows.take(listLimit).map(row),
            if (r.rows.length > listLimit)
              ReportViewAllButton(
                count: r.rows.length,
                onPressed: () => showReportListSheet(
                  context,
                  title: 'Performance',
                  itemCount: r.rows.length,
                  itemBuilder: (_, i) => row(r.rows[i]),
                ),
              ),
          ],
        );
      },
    );
  }
}
