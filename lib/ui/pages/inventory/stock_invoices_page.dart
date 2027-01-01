import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../models/stock_invoice.dart';
import '../../../providers/receipt_provider.dart';
import '../../../providers/stock_invoice_provider.dart';
import '../../../services/pin_service.dart';
import '../../../services/stock_invoice_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_panel.dart';
import '../../widgets/receipt_actions_bar.dart';
import '../../widgets/receipt_paper.dart';
import 'day_receipt_page.dart';
import 'stock_invoice_editor_page.dart';
import 'widgets/stock_invoice_access.dart';
import 'widgets/stock_repricing.dart';

IconData _iconOf(StockInvoiceKind kind) => switch (kind) {
      StockInvoiceKind.inStore => Icons.storefront_outlined,
      StockInvoiceKind.cameIn => Icons.local_shipping_outlined,
      StockInvoiceKind.sold => Icons.payments_outlined,
    };

/// Stock as a list of invoices: what is in the store, what came in, and
/// what sold between two counts (made by the app).
class StockInvoicesPage extends ConsumerWidget {
  const StockInvoicesPage({super.key});

  static String _dayLabel(DateTime day) {
    final now = DateTime.now();
    final days = DateTime.utc(now.year, now.month, now.day)
        .difference(DateTime.utc(day.year, day.month, day.day))
        .inDays;
    return switch (days) {
      0 => 'Today',
      1 => 'Yesterday',
      _ => DateFormat('EEE d MMM y').format(day),
    };
  }

  /// Opens the editor, then the invoice it made (the sold one after a
  /// count).
  static Future<void> _create(
      BuildContext context, StockInvoiceKind kind) async {
    final key = kind == StockInvoiceKind.inStore
        ? PinKeys.countStock
        : PinKeys.receiveStock;
    if (!await StockInvoiceAccess.start(context, key) || !context.mounted) {
      return;
    }
    final navigator = Navigator.of(context);
    final made = await navigator.push<StockInvoice>(MaterialPageRoute(
        builder: (_) => StockInvoiceEditorPage(kind: kind)));
    if (made == null || made.kind != StockInvoiceKind.sold) return;
    await navigator.push<void>(MaterialPageRoute(
        builder: (_) => StockInvoicePage(invoiceId: made.id)));
  }

  static Future<void> _daySales(BuildContext context) async {
    if (!await StockInvoiceAccess.askPin(context, PinKeys.viewDaySales) ||
        !context.mounted) {
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => DayReceiptPage(day: DateTime.now())));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(moneyFormatProvider);
    final invoicesAsync = ref.watch(pricedStockInvoicesProvider);
    final extras = context.appExtras;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Stock',
            style: TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
        actions: [
          IconButton(
            key: const ValueKey('stock-day-receipt'),
            tooltip: "Today's sales",
            icon: const Icon(Icons.receipt_long_outlined),
            onPressed: () => _daySales(context),
          ),
        ],
      ),
      body: invoicesAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Error: $error')),
        data: (invoices) {
          final counted =
              invoices.any((i) => i.kind == StockInvoiceKind.inStore);
          return ListView.builder(
            padding: const EdgeInsets.all(AppTokens.space3),
            itemCount: invoices.length + 1,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            key: const ValueKey('stock-new-in-store'),
                            onPressed: () =>
                                _create(context, StockInvoiceKind.inStore),
                            icon: Icon(_iconOf(StockInvoiceKind.inStore)),
                            label: const Text('In store'),
                          ),
                        ),
                        const SizedBox(width: AppTokens.space2),
                        Expanded(
                          child: OutlinedButton.icon(
                            key: const ValueKey('stock-new-came-in'),
                            onPressed: () =>
                                _create(context, StockInvoiceKind.cameIn),
                            icon: Icon(_iconOf(StockInvoiceKind.cameIn)),
                            label: const Text('Came in'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: AppTokens.space2),
                    Text(
                      counted
                          ? 'Tap In store to count what is left. '
                              'The Sold invoice is made for you.'
                          : 'Start with In store: write what you have now.',
                      key: const ValueKey('stock-hint'),
                      style: TextStyle(color: extras.muted, fontSize: 13),
                    ),
                  ],
                );
              }
              final invoice = invoices[index - 1];
              final day = _dayLabel(invoice.createdAt);
              final newDay = index == 1 ||
                  day != _dayLabel(invoices[index - 2].createdAt);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (newDay)
                    Padding(
                      padding: const EdgeInsets.only(top: AppTokens.space4),
                      child: Text(day,
                          style: const TextStyle(fontWeight: FontWeight.w600)),
                    ),
                  const SizedBox(height: AppTokens.space2),
                  _InvoiceTile(invoice: invoice),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

class _InvoiceTile extends StatelessWidget {
  const _InvoiceTile({required this.invoice});

  final StockInvoice invoice;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final sold = invoice.kind == StockInvoiceKind.sold;
    final count = invoice.lines.length;
    return AppPanel(
      padding: EdgeInsets.zero,
      child: ListTile(
        key: ValueKey('stock-invoice-${invoice.id}'),
        leading: Icon(_iconOf(invoice.kind),
            color: sold ? extras.success : extras.muted),
        title: Text(invoice.kind.label,
            style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text('$count product${count == 1 ? '' : 's'} · '
            '${DateFormat('HH:mm').format(invoice.createdAt)}'),
        trailing: Text(
          formatMoney(invoice.total),
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: sold ? extras.success : null,
          ),
        ),
        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => StockInvoicePage(invoiceId: invoice.id))),
      ),
    );
  }
}

/// One stock invoice on paper, to share or print. The newest one can be
/// edited or deleted.
class StockInvoicePage extends ConsumerStatefulWidget {
  const StockInvoicePage({super.key, required this.invoiceId});

  final String invoiceId;

  @override
  ConsumerState<StockInvoicePage> createState() => _StockInvoicePageState();
}

class _StockInvoicePageState extends ConsumerState<StockInvoicePage> {
  bool _busy = false;

  /// Edits [invoice]; [sold]: what sold since it, when that is what is open.
  Future<void> _edit(StockInvoice invoice, {StockInvoice? sold}) async {
    if (!await StockInvoiceAccess.start(context, PinKeys.editStockReceipt) ||
        !mounted) {
      return;
    }
    final navigator = Navigator.of(context);
    final made = await navigator.push<StockInvoice>(MaterialPageRoute(
        builder: (_) =>
            StockInvoiceEditorPage(
                kind: invoice.kind, editing: invoice, sold: sold)));
    if (made == null || !mounted) return;
    // A changed invoice is a new one.
    await navigator.pushReplacement<void, void>(MaterialPageRoute(
        builder: (_) => StockInvoicePage(invoiceId: made.id)));
  }

  Future<void> _reprice(StockRepricing found) async {
    setState(() => _busy = true);
    final navigator = Navigator.of(context);
    final made = await offerStockRepricing(context, ref, found);
    if (!mounted) return;
    setState(() => _busy = false);
    if (made == null) return;
    // A changed invoice is a new one.
    await navigator.pushReplacement<void, void>(MaterialPageRoute(
        builder: (_) => StockInvoicePage(invoiceId: made.id)));
  }

  Future<void> _delete(StockInvoice invoice, {required bool hasSold}) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${invoice.kind.label}?'),
        content: Text(invoice.isListOnly
            ? 'It is only a record: the stock and the sales do not change.'
                '${hasSold ? ' Its Sold invoice is deleted too.' : ''}'
            : hasSold
            ? 'Its Sold invoice and that sale are deleted too. '
                'The stock goes back to what it was.'
            : 'The stock goes back to what it was.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('stock-invoice-delete-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (!await StockInvoiceAccess.ensureLicensed(context,
            sales: hasSold && !invoice.isListOnly) ||
        !mounted ||
        !await StockInvoiceAccess.askPin(
            context, PinKeys.deleteStockReceipt) ||
        !mounted) {
      return;
    }
    setState(() => _busy = true);
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(stockInvoiceServiceProvider).delete(invoice);
      if (mounted) refreshStock(ref);
      navigator.pop();
    } catch (e) {
      if (mounted) {
        refreshStock(ref);
        setState(() => _busy = false);
      }
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(stockErrorText(e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(moneyFormatProvider);
    final settings = ref.watch(receiptSettingsProvider);
    final invoices =
        ref.watch(pricedStockInvoicesProvider).valueOrNull ??
            const <StockInvoice>[];
    StockInvoice? invoice;
    for (final i in invoices) {
      if (i.id == widget.invoiceId) invoice = i;
    }
    if (invoice == null) {
      return Scaffold(
        appBar: AppBar(),
        body: const Center(child: Text('This invoice was deleted.')),
      );
    }
    final shown = invoice;
    // Changing a sold invoice means changing the count that made it.
    final source = shown.kind == StockInvoiceKind.sold
        ? StockInvoiceService.countOf(shown, invoices)
        : shown;
    final canChange =
        source != null && StockInvoiceService.canChange(source, invoices);
    final hasSold =
        source != null && StockInvoiceService.soldOf(source, invoices) != null;
    final profit = shown.kind == StockInvoiceKind.sold ? shown.profit : null;
    final extras = context.appExtras;
    final repricing = shown.kind == StockInvoiceKind.sold
        ? ref.watch(stockRepricingProvider).valueOrNull
        : null;

    return Scaffold(
      appBar: AppBar(
        title: Text(shown.kind.label,
            style: const TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
        actions: [
          if (canChange) ...[
            IconButton(
              key: const ValueKey('stock-invoice-edit'),
              tooltip: 'Edit',
              icon: const Icon(Icons.edit_outlined),
              onPressed: _busy
                  ? null
                  : () => _edit(source,
                      sold: shown.kind == StockInvoiceKind.sold
                          ? shown
                          : null),
            ),
            IconButton(
              key: const ValueKey('stock-invoice-delete'),
              tooltip: 'Delete',
              icon: const Icon(Icons.delete_outline),
              onPressed:
                  _busy ? null : () => _delete(source, hasSold: hasSold),
            ),
          ],
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Staff only: profit never goes on the paper itself.
          if (profit != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  AppTokens.space3, AppTokens.space2, AppTokens.space3, 0),
              child: Text(
                'Profit ${formatMoney(profit)}',
                key: const ValueKey('stock-invoice-profit'),
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: profit < 0 ? extras.danger : extras.success,
                ),
              ),
            ),
          if (repricing != null && repricing.invoice.id == shown.id)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  AppTokens.space3, AppTokens.space2, AppTokens.space3, 0),
              child: AppPanel(
                child: Row(
                  children: [
                    Expanded(
                      child: Text("At today's prices: "
                          '${formatMoney(repricing.total)}'),
                    ),
                    TextButton(
                      key: const ValueKey('stock-invoice-reprice'),
                      onPressed: _busy ? null : () => _reprice(repricing),
                      child: const Text('Use new prices'),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(AppTokens.space3),
              child: Center(
                child: ReceiptPaper(
                  document: StockInvoiceService.document(shown, settings,
                      fallbackShopName: accountShopName()),
                ),
              ),
            ),
          ),
          ReceiptActionsBar(
            keyPrefix: 'stock-invoice',
            subject: '${shown.kind.label} '
                '${DateFormat('d MMM y').format(shown.createdAt)}',
            document: (money) => StockInvoiceService.document(shown, settings,
                money: money, fallbackShopName: accountShopName()),
          ),
        ],
      ),
    );
  }
}
