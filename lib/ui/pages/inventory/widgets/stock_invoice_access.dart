import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../helpers/license_gate.dart';
import '../../../../helpers/pin_protection.dart';
import '../../../../models/license_policy.dart';
import '../../../../providers/inventory_movement_provider.dart';
import '../../../../providers/product_provider.dart';
import '../../../../providers/sale_provider.dart';
import '../../../../providers/stock_invoice_provider.dart';
import '../../../../repositories/product_repository.dart';
import '../../../../services/pin_service.dart';
import '../../../../services/sale_ledger_service.dart';
import '../../../../services/stock_invoice_service.dart';

/// Licenses and PIN for writing a stock invoice, asked once per save.
class StockInvoiceAccess {
  const StockInvoiceAccess._();

  /// [sells]: a sale is booked. [changesSale]: a booked one is deleted.
  static Future<bool> ensure(
    BuildContext context, {
    bool sells = false,
    bool changesSale = false,
  }) async {
    if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit)) {
      return false;
    }
    if (sells || changesSale) {
      if (!context.mounted) return false;
      if (!await LicenseGate.ensure(context, FeatureKey.sales)) return false;
    }
    if (!context.mounted) return false;
    final pins = PinService();
    return PinProtection.requirePinIfNeeded(
      context,
      isRequired: () async =>
          await pins.isPinRequired(PinKeys.adjustStock) ||
          (sells && await pins.isPinRequired(PinKeys.createSale)) ||
          (changesSale && await pins.isPinRequired(PinKeys.deleteReceipt)),
      title: 'Stock',
      subtitle: 'Enter PIN to change the stock',
    );
  }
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
