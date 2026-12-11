import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../helpers/pin_protection.dart';
import '../../../models/sale.dart';
import '../../../providers/receipt_provider.dart';
import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../sales/receipt_preview_page.dart';
import 'report_providers.dart';
import 'report_widgets.dart';

/// Every sale in the period as an invoice: number, customer, total and
/// what is paid or still due. Uses the Sales chips and search.
class InvoicesReportTab extends ConsumerWidget {
  const InvoicesReportTab({super.key});

  static String invoiceNumber(Sale sale) {
    final compact = sale.id.replaceAll('-', '');
    return (compact.length > 8 ? compact.substring(0, 8) : compact)
        .toUpperCase();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(moneyFormatProvider);
    final report = ref.watch(invoicesReportProvider);
    final unpaidOnly =
        ref.watch(reportFiltersProvider.select((f) => f.invoicesUnpaidOnly));
    final category =
        ref.watch(reportFiltersProvider.select((f) => f.salesCategory));
    final extras = context.appExtras;
    return report.when(
      skipLoadingOnReload: true,
      skipLoadingOnRefresh: true,
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('Error: $e')),
      data: (r) => ListView.separated(
        padding: const EdgeInsets.only(bottom: AppTokens.space4),
        itemCount: r.invoices.length + 1,
        separatorBuilder: (_, index) => index == 0
            ? const SizedBox.shrink()
            : Divider(height: 1, color: extras.border),
        itemBuilder: (context, index) {
          if (index > 0) {
            final sale = r.invoices[index - 1];
            return _InvoiceTile(
              sale: sale,
              archived: r.archivedIds.contains(sale.id),
            );
          }
          return Padding(
            padding: const EdgeInsets.all(AppTokens.space3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (category != null)
                  ReportNote(
                    'Invoices containing $category. Totals are whole '
                    'invoices.',
                    icon: Icons.filter_list,
                  ),
                Row(
                  children: [
                    _InvoiceStat('Invoices', formatCount(r.invoices.length)),
                    const SizedBox(width: AppTokens.space2),
                    _InvoiceStat('Total', formatReportMoney(r.total)),
                    const SizedBox(width: AppTokens.space2),
                    _InvoiceStat('Paid', formatReportMoney(r.paid)),
                    const SizedBox(width: AppTokens.space2),
                    _InvoiceStat('Due', formatReportMoney(r.due),
                        color: r.due > 0 ? extras.danger : null),
                  ],
                ),
                const SizedBox(height: AppTokens.space2),
                FilterChip(
                  label: const Text('Unpaid only'),
                  selected: unpaidOnly,
                  onSelected: (value) => ref
                      .read(reportFiltersProvider.notifier)
                      .update((f) => f.copyWith(invoicesUnpaidOnly: value)),
                ),
                if (r.invoices.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: AppTokens.space4),
                    child: Center(
                        child: ReportEmptyText('No invoices in this period.')),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _InvoiceStat extends StatelessWidget {
  const _InvoiceStat(this.label, this.value, {this.color});

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(AppTokens.space2),
        decoration: BoxDecoration(
          color: extras.panel,
          borderRadius: BorderRadius.circular(AppTokens.radiusM),
          border: Border.all(color: extras.border, width: AppTokens.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(color: extras.muted, fontSize: 11)),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                value,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InvoiceTile extends StatelessWidget {
  const _InvoiceTile({required this.sale, required this.archived});

  final Sale sale;

  /// Read back from the cloud archive (not on this device): read-only.
  final bool archived;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final customer = sale.customerNameSnapshot?.trim();
    final lines = sale.items.length;
    final when = DateFormat('d MMM, HH:mm').format(sale.createdAt);
    return ListTile(
      title: Text(
        'Invoice #${InvoicesReportTab.invoiceNumber(sale)}'
        '${customer != null && customer.isNotEmpty ? ' · $customer' : ''}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        '$when · $lines item${lines == 1 ? '' : 's'} · ${sale.paymentMethod}'
        '${archived ? ' · archived' : ''}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: extras.muted, fontSize: 12),
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(formatReportMoney(sale.total),
              style: const TextStyle(fontWeight: FontWeight.w600)),
          Text(
            sale.isPaidInFull
                ? 'Paid'
                : 'Due ${formatReportMoney(sale.amountDue)}',
            style: TextStyle(
              fontSize: 12,
              color: sale.isPaidInFull ? extras.success : extras.danger,
            ),
          ),
        ],
      ),
      onTap: () async {
        final allowed = await PinProtection.requirePinIfNeeded(
          context,
          isRequired: () =>
              PinService().isPinRequired(PinKeys.viewSalesHistory),
          title: 'Sales History',
          subtitle: 'Enter PIN to view invoice',
        );
        if (!allowed || !context.mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => ReceiptPreviewPage(sale: sale, readOnly: archived),
        ));
      },
    );
  }
}
