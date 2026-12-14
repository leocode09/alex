// Manual benchmark, skipped in the normal suite. Run it with the
// ALEX_BENCH environment variable set:
//   $env:ALEX_BENCH=1; flutter test test/perf/big_shop_bench_test.dart
// Seeds a large shop and reports, for the hot paths, the wall
// time and the longest stall of the UI isolate's event loop (a 1 ms timer
// that measures how late it fires): a stall over ~16 ms drops frames, and a
// phone is several times slower than this machine.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/customer.dart';
import 'package:alex/models/customer_credit_entry.dart';
import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/providers/customer_provider.dart';
import 'package:alex/providers/inventory_movement_provider.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/providers/sale_provider.dart';
import 'package:alex/providers/stock_sheet_provider.dart';
import 'package:alex/repositories/customer_credit_repository.dart';
import 'package:alex/repositories/customer_repository.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/bonus_engine.dart';
import 'package:alex/services/receipt_print_service.dart';
import 'package:alex/services/sale_ledger_service.dart';
import 'package:alex/services/stock_sheet.dart';
import 'package:alex/services/sync_event_bus.dart';
import 'package:alex/services/sync_service.dart';

import '../services/ledger_fixture.dart';

const int productCount = 600;
const int customerCount = 300;
const int saleCount = 6000;
const int movementCount = 4000;
const int creditCount = 1500;

class Stall {
  Stall() {
    _last = _sw.elapsedMicroseconds;
    _timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final now = _sw.elapsedMicroseconds;
      final gap = now - _last;
      if (gap > max) max = gap;
      if (gap > 4000) busy += gap - 1000;
      _last = now;
    });
  }
  final Stopwatch _sw = Stopwatch()..start();
  late int _last;
  late final Timer _timer;
  int max = 0;

  /// Microseconds the isolate spent in stalls over 4 ms (roughly its busy
  /// time: on Android the UI isolate runs on the main thread, so this is
  /// time the phone cannot answer a touch either).
  int busy = 0;
  void stop() => _timer.cancel();
}

Future<void> measure(String label, Future<void> Function() body) async {
  // Let the timer settle.
  await Future<void>.delayed(const Duration(milliseconds: 20));
  final stall = Stall();
  final sw = Stopwatch()..start();
  await body();
  sw.stop();
  await Future<void>.delayed(const Duration(milliseconds: 5));
  stall.stop();
  // ignore: avoid_print
  print('BENCH ${label.padRight(44)} wall ${sw.elapsedMilliseconds.toString().padLeft(6)} ms'
      '   max UI stall ${(stall.max / 1000).toStringAsFixed(1).padLeft(7)} ms'
      '   busy ${(stall.busy / 1000).toStringAsFixed(0).padLeft(6)} ms');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('big shop hot paths', () async {
    await resetLedgerStores();
    final now = DateTime.now();
    final products = [
      for (var i = 0; i < productCount; i++)
        Product(
          id: 'p$i',
          name: 'Product number $i with a longer name',
          price: 1000.0 + i,
          costPrice: 700.0 + i,
          stock: 500,
          looseStock: 500,
          barcode: '600${i.toString().padLeft(9, '0')}',
          sku: 'SKU-$i',
          category: 'Category ${i % 12}',
          createdAt: now.subtract(const Duration(days: 60)),
        ),
    ];
    await ProductRepository().replaceAllProducts(products);
    await CustomerRepository().replaceAllCustomers([
      for (var i = 0; i < customerCount; i++)
        Customer(
          id: 'c$i',
          name: 'Customer $i',
          phone: '+25078${i.toString().padLeft(7, '0')}',
          joinDate: now.subtract(const Duration(days: 90)),
        ),
    ]);
    await CustomerCreditRepository().replaceAll([
      for (var i = 0; i < creditCount; i++)
        CustomerCreditEntry(
          id: 'bonus-s$i',
          customerId: 'c${i % customerCount}',
          type: CustomerCreditEntryType.bonus,
          amount: 50,
          saleId: 's$i',
          createdAt: now.subtract(Duration(minutes: i * 20)),
        ),
    ]);
    await InventoryMovementRepository().replaceAllMovements([
      for (var i = 0; i < movementCount; i++)
        InventoryMovement(
          id: 'm$i',
          productId: 'p${i % productCount}',
          productName: 'Product number ${i % productCount} with a longer name',
          delta: -1,
          stockBefore: 501,
          stockAfter: 500,
          reason: i % 10 == 0 ? 'variance_count' : 'sale',
          referenceId: 's$i',
          unitPrice: 1000,
          unitCost: 700,
          createdAt: now.subtract(Duration(minutes: i * 10)),
        ),
    ]);
    final sales = [
      for (var i = 0; i < saleCount; i++)
        Sale(
          id: 's$i',
          items: [
            for (var k = 0; k < 3; k++)
              SaleItem(
                productId: 'p${(i + k * 7) % productCount}',
                productName: 'Product number ${(i + k * 7) % productCount}',
                quantity: 1 + k,
                price: 1000,
                costPrice: 700,
              ),
          ],
          total: 6000,
          paymentMethod: i % 15 == 0 ? 'Pay Later' : 'Cash',
          amountPaid: i % 15 == 0 ? 0 : null,
          employeeId: 'till',
          customerId: i % 3 == 0 ? 'c${i % customerCount}' : null,
          createdAt: now.subtract(Duration(minutes: i * 7)),
        ),
    ];
    await SaleRepository().upsertSalesFromSync(sales, fromCloud: false);

    // Cold start: drop the sales and product caches (the biggest), then do
    // at once what the app does when it opens (repayment repair, the
    // landing page's providers).
    SaleRepository.debugReset();
    ProductRepository.debugResetCache();
    final cold = ProviderContainer();
    await measure('cold start burst (repair + landing providers)', () async {
      await Future.wait<Object?>([
        SaleRepository().repairPaymentRows(deviceId: 'me'),
        cold.read(productsProvider.future),
        cold.read(salesProvider.future),
        cold.read(customersProvider.future),
        cold.read(customerSummariesProvider.future),
        cold.read(stockSheetProvider.future),
        cold.read(inventoryVarianceStatsProvider.future),
      ]);
    });
    cold.dispose();
    // The same parts one by one, each from cold.
    final parts = <String, Future<Object?> Function(ProviderContainer c)>{
      'sales ledger load': (_) => SaleRepository().getAllSales(),
      'products load': (c) => c.read(productsProvider.future),
      'repayment repair (warm ledger)': (_) =>
          SaleRepository().repairPaymentRows(deviceId: 'me'),
      'customer summaries': (c) => c.read(customerSummariesProvider.future),
      'stock sheet + variance stats': (c) => Future.wait<Object?>([
            c.read(stockSheetProvider.future),
            c.read(inventoryVarianceStatsProvider.future),
          ]),
    };
    for (final part in parts.entries) {
      SaleRepository.debugReset();
      ProductRepository.debugResetCache();
      if (part.key.contains('warm')) await SaleRepository().getAllSales();
      final c = ProviderContainer();
      await measure('cold: ${part.key}', () => part.value(c));
      c.dispose();
    }

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await measure('first load: products+sales+customers', () async {
      await container.read(productsProvider.future);
      await container.read(salesProvider.future);
      await container.read(customersProvider.future);
    });
    // Keep the main page providers alive, as open pages do.
    final subs = [
      container.listen(productsProvider, (_, __) {}),
      container.listen(salesProvider, (_, __) {}),
      container.listen(customersProvider, (_, __) {}),
      container.listen(customerSummariesProvider, (_, __) {}),
      container.listen(stockSheetProvider, (_, __) {}),
      container.listen(inventoryVarianceStatsProvider, (_, __) {}),
      container.listen(inventoryLowStockItemsProvider, (_, __) {}),
    ];
    await measure('derived: stock sheet, summaries, stats', () async {
      await container.read(stockSheetProvider.future);
      await container.read(customerSummariesProvider.future);
      await container.read(inventoryVarianceStatsProvider.future);
    });

    final service = SaleLedgerService(syncTrigger: (_) {});
    BonusEngine();
    for (var n = 0; n < 3; n++) {
      await measure('checkout (commitSale) #$n', () async {
        await service.commitSale(Sale(
          id: 'new$n',
          items: [
            SaleItem(
                productId: 'p1',
                productName: 'P1',
                quantity: 1,
                price: 1000,
                costPrice: 700),
            SaleItem(
                productId: 'p2',
                productName: 'P2',
                quantity: 2,
                price: 1000,
                costPrice: 700),
          ],
          total: 3000,
          paymentMethod: 'Cash',
          employeeId: 'till',
          customerId: 'c1',
        ));
      });
    }

    await measure('reload all providers after an event', () async {
      SyncEventBus.instance.emit(reason: 'bench');
      SyncEventBus.instance.debugFlush();
      await Future<void>.delayed(Duration.zero);
      await container.read(productsProvider.future);
      await container.read(salesProvider.future);
      await container.read(customersProvider.future);
      await container.read(customerSummariesProvider.future);
      await container.read(stockSheetProvider.future);
    });

    for (final entry in <String, ProviderOrFamily>{
      'products': productsProvider,
      'sales': salesProvider,
      'customers (raw read)': customersProvider,
      'credit entries': creditEntriesProvider,
      'movements': inventoryMovementsProvider,
    }.entries) {
      await measure('invalidate ${entry.key} and recompute all', () async {
        container.invalidate(entry.value);
        await container.read(productsProvider.future);
        await container.read(salesProvider.future);
        await container.read(customersProvider.future);
        await container.read(customerSummariesProvider.future);
        await container.read(stockSheetProvider.future);
        await container.read(inventoryVarianceStatsProvider.future);
      });
    }

    final allProducts = await ProductRepository().getAllProducts();
    final allMovements = await InventoryMovementRepository().getAllMovements();
    await measure('StockSheet.build alone (7 days)', () async {
      StockSheet.build(
          products: allProducts, movements: allMovements, now: DateTime.now());
    });
    await measure('4000 x toLocal + DateTime(y,m,d)', () async {
      for (final m in allMovements) {
        final l = m.createdAt.toLocal();
        DateTime(l.year, l.month, l.day);
      }
    });
    await measure('InventoryVarianceStats alone', () async {
      InventoryVarianceStats.fromMovements(allMovements);
    });
    await measure('category choices + low stock', () async {
      container.invalidate(productsProvider);
      await container.read(productsProvider.future);
      await container.read(inventoryLowStockItemsProvider.future);
    });

    final sync = SyncService();
    await measure('export delta (one change)', () async {
      await sync.exportChangedSince(
          DateTime.now().subtract(const Duration(seconds: 30)));
    });
    late SyncData full;
    await measure('export all data (peer connect)', () async {
      full = await sync.exportAllData();
    });
    await measure('import full snapshot, nothing new', () async {
      await sync.importData(full);
    });
    await measure('peer snapshot JSON encode (toJson)', () async {
      full.toJson();
    });

    // Print counts: 1.0.18 kept every receipt ever printed (bare counts).
    final oldCounts = {for (var i = 0; i < 20000; i++) 'sale-uuid-$i': 1};
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('receipt_print_counts', jsonEncode(oldCounts));
    await measure('print counts, old way (decode+encode x2)', () async {
      for (var k = 0; k < 2; k++) {
        final raw = prefs.getString('receipt_print_counts')!;
        final m = jsonDecode(raw) as Map<String, dynamic>;
        m['new$k'] = {'c': 1, 't': 0};
        jsonEncode(m);
      }
    });
    ReceiptPrintService.debugReset();
    final printService = ReceiptPrintService();
    await measure('print counts: first read (20000)', () async {
      await printService.getPrintCount('x');
    });
    for (var n = 0; n < 2; n++) {
      await measure('print counts: number + mark printed #$n', () async {
        final next = await printService.getNextPrintNumber('new$n');
        await printService.markPrinted('new$n', printNumber: next);
      });
    }

    for (final s in subs) {
      s.close();
    }
  },
      skip: !Platform.environment.containsKey('ALEX_BENCH'),
      timeout: const Timeout(Duration(minutes: 10)));
}
