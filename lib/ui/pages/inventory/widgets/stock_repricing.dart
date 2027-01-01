import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../../models/product.dart';
import '../../../../models/stock_invoice.dart';
import '../../../../providers/stock_invoice_provider.dart';
import '../../../../services/pin_service.dart';
import '../../../../services/stock_invoice_service.dart';
import '../../../../utils/money_format.dart';
import '../../../design_system/app_tokens.dart';
import 'stock_invoice_access.dart';

/// Asks whether the newest sold invoice should take today's prices, then
/// changes it. Returns the new invoice; null when it stays as it is. Only
/// for prices that did not get there by themselves ([repriceAfterEdit]):
/// edited on an older version, or while this failed.
Future<StockInvoice?> offerStockRepricing(
  BuildContext context,
  WidgetRef ref,
  StockRepricing found,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Use the new prices?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final c in found.changes)
              Text('${c.name}: ${formatMoney(c.from)} → ${formatMoney(c.to)}'),
            const SizedBox(height: AppTokens.space2),
            Text(
              'Sold ${DateFormat('d MMM HH:mm').format(found.invoice.createdAt)}'
              ': ${formatMoney(found.invoice.total)} → '
              '${formatMoney(found.total)}',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: AppTokens.space2),
            const Text('The sale and the reports change with it. '
                'The stock stays the same.'),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('stock-reprice-keep'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Keep old price'),
        ),
        FilledButton(
          key: const ValueKey('stock-reprice-confirm'),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Change receipt'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return null;
  if (!await StockInvoiceAccess.ensureLicensed(context, sales: true) ||
      !context.mounted ||
      !await StockInvoiceAccess.askPin(context, PinKeys.editStockReceipt) ||
      !context.mounted) {
    return null;
  }
  final messenger = ScaffoldMessenger.of(context);
  try {
    return await ref.read(stockInvoiceServiceProvider).repriceSold();
  } catch (e) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(stockErrorText(e))));
    return null;
  } finally {
    if (context.mounted) refreshStock(ref);
  }
}

/// After [before] was saved as [after]: a new price goes on the newest sold
/// invoice and its sale by itself, like it does on what is in store and
/// what came in. Returns whether it did. Never fails: the product is saved,
/// and the invoice then offers the new prices itself.
Future<bool> repriceAfterEdit(
    WidgetRef ref, Product before, Product after) async {
  final edited = (before: before, after: after);
  try {
    final service = ref.read(stockInvoiceServiceProvider);
    if (await service.findRepricing(edited: edited) == null) return false;
    await service.repriceSold(edited: edited);
    return true;
  } catch (e) {
    debugPrint('Sold invoice not repriced: $e');
    return false;
  }
}
