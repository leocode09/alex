import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/repositories/inventory_movement_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/stock_reconciler.dart';
import 'package:alex/services/sync_service.dart';

InventoryMovement _m(
  String id,
  String productId,
  int delta,
  DateTime at, {
  String reason = 'sale',
  int before = 0,
  int? after,
}) =>
    InventoryMovement(
      id: id,
      productId: productId,
      productName: productId,
      delta: delta,
      stockBefore: before,
      stockAfter: after ?? before + delta,
      reason: reason,
      createdAt: at,
    );

SyncData _payload({
  List<Product> products = const [],
  List<InventoryMovement> movements = const [],
}) =>
    SyncData(
      products: products,
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      inventoryMovements: movements,
      deviceId: 'peer',
    );

void main() {
  final t0 = DateTime(2026, 12, 1, 9);
  DateTime at(int minutes) => t0.add(Duration(minutes: minutes));

  group('StockReconciler', () {
    test('applies each new delta once on top of local stock', () {
      final out = StockReconciler.reconcile(
        currentStock: {'soap': 7},
        allMovements: [
          _m('local', 'soap', -3, at(1)),
          _m('remote', 'soap', -2, at(2)),
        ],
        newMovementIds: {'remote'},
      );
      expect(out, {'soap': 5});
    });

    test('a count anchors stock: count plus every later movement', () {
      final out = StockReconciler.reconcile(
        currentStock: {'soap': 3},
        allMovements: [
          _m('old-sale', 'soap', -1, at(0)),
          _m('count', 'soap', 0, at(5),
              reason: 'variance_count', before: 10, after: 20),
          _m('sale-after', 'soap', -4, at(6)),
        ],
        newMovementIds: {'count'},
      );
      expect(out, {'soap': 16});
    });

    test('a late movement from before the count changes nothing', () {
      final out = StockReconciler.reconcile(
        currentStock: {'soap': 20},
        allMovements: [
          _m('late', 'soap', -2, at(1)),
          _m('count', 'soap', 0, at(5),
              reason: 'variance_count', before: 20, after: 20),
        ],
        newMovementIds: {'late'},
      );
      expect(out, isEmpty);
    });

    test('movements already in a received product are not re-applied', () {
      final out = StockReconciler.reconcile(
        currentStock: {'rice': 10},
        allMovements: [
          _m('in-record', 'rice', 10, at(1), reason: 'restock'),
          _m('after', 'rice', -1, at(3)),
        ],
        newMovementIds: {'in-record', 'after'},
        baselines: {'rice': at(2)},
      );
      expect(out, {'rice': 9});
    });

    test('movements older than a full log are not re-applied', () {
      final out = StockReconciler.reconcile(
        currentStock: {'soap': 10},
        allMovements: [_m('ancient', 'soap', -5, at(0))],
        newMovementIds: {'ancient'},
        pruneHorizon: at(10),
      );
      expect(out, isEmpty);
    });

    test('unknown products are ignored and stock never goes negative', () {
      final out = StockReconciler.reconcile(
        currentStock: {'soap': 1},
        allMovements: [
          _m('a', 'soap', -3, at(1)),
          _m('b', 'ghost', -3, at(1)),
        ],
        newMovementIds: {'a', 'b'},
      );
      expect(out, {'soap': 0});
    });
  });

  group('ProductRepository.withStock keeps package buckets consistent', () {
    test('opens packages when they exceed the new stock', () {
      final p = Product(
        id: 'p',
        name: 'P',
        price: 1,
        stock: 30,
        looseStock: 6,
        packages: [
          ProductPackage(id: 'box', name: 'Box', unitsPerPackage: 12,
              packageCount: 2),
        ],
      );
      final out = ProductRepository.withStock(p, 20);
      expect(out.stock, 20);
      expect(out.packages.single.packageCount, 1);
      expect(out.looseStock, 8);
      expect(out.looseStock + baseUnitsInPackages(out.packages), 20);
    });

    // A shop's catalog had stocks like 11111111 and 1073741824 cases; 1.0.27
    // opened them one at a time on the UI isolate and froze the phone.
    test('huge package counts are refitted at once', () {
      Product big(int stock, int units, int count) => Product(
            id: 'p',
            name: 'P',
            price: 1,
            stock: stock,
            looseStock: 0,
            packages: [
              ProductPackage(
                  id: 'case', name: 'Case', unitsPerPackage: units,
                  packageCount: count),
            ],
          );
      final clock = Stopwatch()..start();
      final emptied = ProductRepository.withStock(big(0, 12, 1073741431), 0);
      final kept = ProductRepository.withStock(
          big(11111111, 12, 99999998), 11111111);
      clock.stop();
      expect(clock.elapsedMilliseconds, lessThan(1000));
      expect(emptied.packages.single.packageCount, 0);
      expect(emptied.looseStock, 0);
      expect(kept.packages.single.packageCount, 925925);
      expect(kept.looseStock, 11);
      expect(kept.looseStock + baseUnitsInPackages(kept.packages), 11111111);
    });

    test('gives what opening one package at a time gave', () {
      // The 1.0.27 algorithm, kept here as the reference.
      List<int> oneAtATime(List<ProductPackage> pkgs, int target) {
        final counts = [for (final p in pkgs) p.packageCount];
        var inPackages = baseUnitsInPackages(pkgs);
        if (inPackages > target) {
          final order = List<int>.generate(pkgs.length, (i) => i)
            ..sort((a, b) =>
                pkgs[a].unitsPerPackage.compareTo(pkgs[b].unitsPerPackage));
          for (final i in order) {
            while (inPackages > target && counts[i] > 0) {
              counts[i]--;
              inPackages -= pkgs[i].unitsPerPackage;
            }
            if (inPackages <= target) break;
          }
        }
        return [...counts, target - inPackages];
      }

      var seed = 7;
      int next(int n) => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) % n;
      for (var round = 0; round < 2000; round++) {
        final pkgs = [
          for (var k = 0; k < 1 + next(3); k++)
            ProductPackage(
              id: 'k$k',
              name: 'K$k',
              unitsPerPackage: next(4) == 0 ? 0 : 1 + next(24),
              packageCount: next(30),
            ),
        ];
        final stock = next(400) - 20;
        final p = Product(
          id: 'p',
          name: 'P',
          price: 1,
          stock: stock,
          looseStock: 0,
          packages: pkgs,
        );
        final out = ProductRepository.withStock(p, stock);
        final target = stock < 0 ? 0 : stock;
        expect(
          [...out.packages.map((k) => k.packageCount), out.looseStock],
          oneAtATime(pkgs, target),
          reason: 'round $round',
        );
        expect(out.stock, target);
      }
    });
  });

  group('two phones selling the same product (SyncService import)', () {
    final service = SyncService();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    String id(String name) => 'conv-$stamp-$name';

    setUpAll(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await ProductRepository().replaceAllProducts(const []);
      await InventoryMovementRepository().replaceAllMovements(const []);
    });
    tearDown(SyncService.debugResetPeerImports);

    test('both sales count, whichever product record is newer', () async {
      final repo = ProductRepository();
      final now = DateTime.now();
      await repo.insertProduct(Product(
          id: id('soap'), name: 'Soap', price: 1, stock: 10, updatedAt: t0));
      await repo.applyStockChanges({id('soap'): -3}, reason: 'sale');

      // The other phone sold 2 from the same 10 and wrote its record later.
      final later = now.add(const Duration(seconds: 5));
      await service.importData(_payload(
        products: [
          Product(
              id: id('soap'),
              name: 'Soap',
              price: 1,
              stock: 8,
              updatedAt: later),
        ],
        movements: [
          _m(id('remote-sale'), id('soap'), -2, later, before: 10),
        ],
      ));

      final soap = (await repo.getProductById(id('soap')))!;
      expect(soap.stock, 5);

      // The same movement arriving again (full snapshot) is not re-applied.
      await service.importData(_payload(movements: [
        _m(id('remote-sale'), id('soap'), -2, later, before: 10),
      ]));
      expect((await repo.getProductById(id('soap')))!.stock, 5);
    });

    test('a product new to this phone keeps the stock it arrived with',
        () async {
      final repo = ProductRepository();
      final made = DateTime.now().subtract(const Duration(minutes: 1));
      await service.importData(_payload(
        products: [
          Product(
              id: id('rice'), name: 'Rice', price: 1, stock: 10,
              updatedAt: made),
        ],
        movements: [
          _m(id('rice-in'), id('rice'), 10, made, reason: 'restock'),
        ],
      ));
      expect((await repo.getProductById(id('rice')))!.stock, 10);
    });

    test('a stock typed on the product form reaches other phones', () async {
      final repo = ProductRepository();
      await repo.insertProduct(Product(
          id: id('oil'), name: 'Oil', price: 1, stock: 4, updatedAt: t0));
      final oil = (await repo.getProductById(id('oil')))!;
      await repo.updateProduct(oil.copyWith(stock: 9));
      final logged = (await InventoryMovementRepository().getAllMovements())
          .where((m) => m.productId == id('oil'))
          .toList();
      expect(logged.single.reason, 'stock_set');
      expect(logged.single.stockAfter, 9);
    });
  });
}
