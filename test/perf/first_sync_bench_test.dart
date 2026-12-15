// Manual benchmark, skipped in the normal suite. Run it with the
// ALEX_BENCH environment variable set:
//   $env:ALEX_BENCH=1; flutter test test/perf/first_sync_bench_test.dart
// A big shop is exported, the phone is emptied, and the data is imported
// back in pages, one collection after another, as the first cloud download
// does. Prints the longest UI-isolate stall and busy time per page size.

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/sync_data.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/providers/sale_provider.dart';
import 'package:alex/services/sync_service.dart';

import '../services/ledger_fixture.dart';
import 'big_shop_bench_test.dart' as big;

SyncData _only({
  List products = const [],
  List customers = const [],
  List sales = const [],
  List movements = const [],
  List credits = const [],
}) =>
    SyncData(
      products: [...products],
      categories: const [],
      customers: [...customers],
      employees: const [],
      expenses: const [],
      sales: [...sales],
      stores: const [],
      inventoryMovements: [...movements],
      customerCreditEntries: [...credits],
      deviceId: 'cloud',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('first download in pages', () async {
    for (final pageSize in [200, 50, 10]) {
      await resetLedgerStores();
      await big.seedBigShop();
      final full = await SyncService().exportAllData();
      await resetLedgerStores();
      // Open pages keep these alive, as on the Sales page.
      final container = ProviderContainer();
      final subs = [
        container.listen(productsProvider, (_, __) {}),
        container.listen(productPopularityProvider, (_, __) {}),
        container.listen(salesProvider, (_, __) {}),
      ];
      final sync = SyncService();
      Future<void> pages(
          String label, List items, SyncData Function(List page) wrap) async {
        var worst = 0;
        var busy = 0;
        final sw = Stopwatch()..start();
        for (var i = 0; i < items.length; i += pageSize) {
          final page = items.sublist(
              i, i + pageSize > items.length ? items.length : i + pageSize);
          final stall = big.Stall();
          await sync.importData(wrap(page), origin: ImportOrigin.cloud);
          await Future<void>.delayed(const Duration(milliseconds: 5));
          stall.stop();
          if (stall.max > worst) worst = stall.max;
          busy += stall.busy;
        }
        // ignore: avoid_print
        print('BENCH page $pageSize ${label.padRight(12)} '
            '${items.length.toString().padLeft(5)} items  '
            'wall ${sw.elapsedMilliseconds.toString().padLeft(6)} ms  '
            'worst stall ${(worst / 1000).toStringAsFixed(1).padLeft(6)} ms  '
            'busy ${(busy / 1000).toStringAsFixed(0).padLeft(6)} ms');
      }

      await pages('products', full.products, (p) => _only(products: p));
      await pages('customers', full.customers, (p) => _only(customers: p));
      await pages(
          'movements', full.inventoryMovements, (p) => _only(movements: p));
      await pages(
          'credits', full.customerCreditEntries, (p) => _only(credits: p));
      await pages('sales', full.sales, (p) => _only(sales: p));
      for (final s in subs) {
        s.close();
      }
      container.dispose();
    }
  },
      skip: !Platform.environment.containsKey('ALEX_BENCH'),
      timeout: const Timeout(Duration(minutes: 20)));
}
