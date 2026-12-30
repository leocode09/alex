import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/stock_invoice.dart';
import '../models/sync_data.dart';
import '../repositories/stock_invoice_repository.dart';
import '../services/stock_invoice_service.dart';
import 'inventory_movement_provider.dart';
import 'product_provider.dart';
import 'sale_provider.dart';
import 'sync_events_provider.dart';

final stockInvoiceRepositoryProvider =
    Provider<StockInvoiceRepository>((ref) => StockInvoiceRepository());

final stockInvoiceServiceProvider = Provider<StockInvoiceService>((ref) {
  return StockInvoiceService(
    products: ref.watch(productRepositoryProvider),
    sales: ref.watch(saleRepositoryProvider),
    movements: ref.watch(inventoryMovementRepositoryProvider),
    invoices: ref.watch(stockInvoiceRepositoryProvider),
  );
});

/// Every stock invoice, newest first.
final stockInvoicesProvider = FutureProvider<List<StockInvoice>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.stockInvoices));
  return ref.watch(stockInvoiceRepositoryProvider).getAll();
});

/// [stockInvoicesProvider] at today's selling prices
/// ([StockInvoiceService.atCurrentPrices]): what the pages show.
final pricedStockInvoicesProvider =
    FutureProvider<List<StockInvoice>>((ref) async {
  final invoices = await ref.watch(stockInvoicesProvider.future);
  final products = await ref.watch(productsProvider.future);
  return StockInvoiceService.atCurrentPrices(invoices, products);
});

/// Where each product stands since it was last counted.
final stockPositionsProvider =
    FutureProvider.autoDispose<Map<String, StockPosition>>((ref) async {
  return StockInvoiceService.positions(
    invoices: await ref.watch(stockInvoicesProvider.future),
    products: await ref.watch(productsProvider.future),
    movements: await ref.watch(inventoryMovementsProvider.future),
    sales: await ref.watch(salesProvider.future),
  );
});
