import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../helpers/license_gate.dart';
import '../../../../helpers/pin_protection.dart';
import '../../../../models/license_policy.dart';
import '../../../../providers/inventory_movement_provider.dart';
import '../../../../providers/product_provider.dart';
import '../../../../providers/sale_provider.dart';
import '../../../../providers/stock_invoice_provider.dart';
import '../../../../repositories/product_repository.dart';
import '../../../../routing/gate.dart';
import '../../../../services/admin/license_service.dart';
import '../../../../services/pin_service.dart';
import '../../../../services/sale_ledger_service.dart';
import '../../../../services/stock_invoice_service.dart';

/// Licenses and PIN of the stock receipts. Each action has its own PIN
/// preference (the "Stock receipts" group of [PinFeatures]), asked when the
/// action starts: nobody types a whole count to be refused at the end.
class StockInvoiceAccess {
  const StockInvoiceAccess._();

  /// Opens the stock receipts, when this phone may.
  static Future<void> open(BuildContext context) async {
    if (!await askPin(context, PinKeys.viewStockReceipts) || !context.mounted) {
      return;
    }
    context.push(GatePaths.stockReceipts);
  }

  /// Asks for the PIN when the owner (or an admin) wants it for [key], a
  /// key of the "Stock receipts" group.
  static Future<bool> askPin(BuildContext context, String key) {
    return PinProtection.requirePinIfNeeded(
      context,
      isRequired: () async =>
          await PinService().isPinRequired(key) ||
          // These also book or delete a sale.
          (_changesSales.contains(key) &&
              LicenseService().current.isPinForced(FeatureKey.sales)),
      title: PinFeatures.byKey[key]!.title,
      subtitle: 'Enter PIN to continue',
    );
  }

  static const _changesSales = {
    PinKeys.countStock,
    PinKeys.editStockReceipt,
    PinKeys.deleteStockReceipt,
  };

  /// Whether the licenses allow writing. [sales]: a sale is booked or
  /// deleted too.
  static Future<bool> ensureLicensed(
    BuildContext context, {
    bool sales = false,
  }) async {
    if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit)) {
      return false;
    }
    if (!sales) return true;
    if (!context.mounted) return false;
    return LicenseGate.ensure(context, FeatureKey.sales);
  }

  /// [ensureLicensed], then [askPin]: before an action that writes.
  static Future<bool> start(BuildContext context, String key) async =>
      await ensureLicensed(context) &&
      context.mounted &&
      await askPin(context, key);
}

/// [child] (a way into the stock receipts), unless the owner hid them on
/// this phone.
class StockReceiptsEntry extends StatelessWidget {
  const StockReceiptsEntry({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<PinState>(
        valueListenable: PinService().state,
        builder: (context, pin, _) =>
            isRouteAvailable(GatePaths.stockReceipts, pin)
                ? child
                : const SizedBox.shrink(),
      );
}

/// Reloads everything a stock invoice changes.
void refreshStock(WidgetRef ref) {
  ref.invalidate(stockInvoicesProvider);
  ref.invalidate(productsProvider);
  ref.invalidate(salesProvider);
  ref.invalidate(inventoryMovementsProvider);
}

/// What to tell the person when saving or deleting failed.
String stockErrorText(Object error) => switch (error) {
      StockInvoiceException e => e.message,
      SaleLedgerException e => e.message,
      StockOperationException e => e.message,
      _ => 'Something went wrong. Nothing was saved.',
    };
