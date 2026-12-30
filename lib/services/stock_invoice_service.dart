import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../models/inventory_movement.dart';
import '../models/product.dart';
import '../models/sale.dart';
import '../models/stock_invoice.dart';
import '../providers/receipt_provider.dart';
import '../repositories/inventory_movement_repository.dart';
import '../repositories/product_repository.dart';
import '../repositories/sale_repository.dart';
import '../repositories/stock_invoice_repository.dart';
import '../utils/money_format.dart';
import 'data_sync_triggers.dart';
import 'receipt_document.dart';
import 'sale_ledger_service.dart';
import 'stock_sheet_sales.dart';

/// Movement reasons that count as goods arriving in the shop.
const Set<String> stockArrivalReasons = {'restock', 'bulk_restock', 'delivery'};

/// A quantity typed for one product: whole packages (by package id) and
/// loose units.
@immutable
class StockQuantity {
  const StockQuantity({this.packages = const {}, this.singles = 0});

  final Map<String, int> packages;
  final int singles;
}

/// Where a product stood before a count, from the invoices alone: what the
/// last in-store invoice says (nothing, when it does not list it) and what
/// happened since. Never [Product.stock]: shops type made-up "unlimited"
/// stocks, and what is above the count would be booked as sold.
class StockPosition {
  const StockPosition({
    required this.before,
    required this.since,
    this.cameIn = 0,
    this.lost = 0,
    this.soldUnits = 0,
    this.soldAmount = 0,
    this.soldProfit = 0,
  });

  final int before;
  final DateTime since;

  /// Units that arrived since.
  final int cameIn;

  /// Units written off since (damage, theft...).
  final int lost;

  /// What the till sold since.
  final int soldUnits;
  final double soldAmount;
  final double? soldProfit;

  /// What should be in the store now.
  int get expected {
    final units = before + cameIn - lost - soldUnits;
    return units < 0 ? 0 : units;
  }
}

/// What saving an in-store invoice will do.
class StockCountPlan {
  const StockCountPlan({
    required this.lines,
    required this.saleItems,
    required this.soldLines,
    required this.counts,
    required this.soldOut,
    required this.since,
  });

  /// Lines of the in-store invoice.
  final List<StockInvoiceLine> lines;

  /// Receipt lines for what is gone without a till sale.
  final List<SaleItem> saleItems;

  /// Lines of the sold invoice (empty: nothing sold, or a first count).
  final List<StockInvoiceLine> soldLines;

  /// What each product's stock becomes.
  final Map<String, ({int units, Map<String, int> packages})> counts;

  /// Products that should still be there but were left empty: an in-store
  /// invoice lists all there is, so they are all sold.
  final List<String> soldOut;

  /// When the sold period starts: the last in-store invoice.
  final DateTime? since;

  double get soldTotal => soldLines.fold(0.0, (sum, l) => sum + l.amount);
  int get soldUnits => soldLines.fold(0, (sum, l) => sum + l.units);
}

/// A stock invoice that could not be saved, changed or deleted. Nothing
/// was recorded unless [message] says so.
class StockInvoiceException implements Exception {
  const StockInvoiceException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Stock invoices: an in-store invoice counts the shelf, a came-in invoice
/// adds goods, and the next in-store invoice makes the sold invoice:
///
///     before + came in - left = sold
///
/// Everything lands in the records the rest of the app reads. What is gone
/// that the till did not ring up is booked as one cash sale (till sales
/// are taken off first, so nothing is sold twice), the count and the goods
/// are stock movements.
class StockInvoiceService {
  StockInvoiceService({
    ProductRepository? products,
    SaleRepository? sales,
    InventoryMovementRepository? movements,
    StockInvoiceRepository? invoices,
    void Function(String reason)? syncTrigger,
  })  : _products = products ?? ProductRepository(),
        _sales = sales ?? SaleRepository(),
        _movements = movements ?? InventoryMovementRepository(),
        _invoices = invoices ?? StockInvoiceRepository(),
        _syncTrigger = syncTrigger ??
            ((reason) => DataSyncTriggers.trigger(reason: reason));

  final ProductRepository _products;
  final SaleRepository _sales;
  final InventoryMovementRepository _movements;
  final StockInvoiceRepository _invoices;
  final void Function(String reason) _syncTrigger;

  static const Uuid _uuid = Uuid();

  /// Its sync trigger is silent: it would fire inside the catalog lock's
  /// zone, and the sync work it starts would then run as if it held the
  /// lock. [_locked] triggers once the lock is released.
  late final SaleLedgerService _ledger = SaleLedgerService(
    productRepository: _products,
    saleRepository: _sales,
    syncTrigger: (_) {},
  );

  /// Runs [body] inside the catalog lock, then syncs what it wrote.
  Future<T> _locked<T>(String reason, Future<T> Function() body) async {
    final result = await _products.runLocked(body);
    _syncTrigger(reason);
    return result;
  }

  // ======================= MATHS =======================

  /// Where each product stands (see [StockPosition]); empty before the
  /// first in-store invoice.
  static Map<String, StockPosition> positions({
    required List<StockInvoice> invoices,
    required List<Product> products,
    required List<InventoryMovement> movements,
    required List<Sale> sales,
  }) {
    final newest = [...invoices]..sort(StockInvoiceRepository.newestFirst);
    final last = newest
        .where((i) => i.kind == StockInvoiceKind.inStore)
        .firstOrNull;
    if (last == null) return const {};
    final since = last.createdAt;
    final find = finder(products);
    String idOf(StockInvoiceLine line) => find(line)?.id ?? line.realProductId;
    void add(Map<String, int> to, String id, int units) =>
        to[id] = (to[id] ?? 0) + units;

    final before = <String, int>{};
    for (final line in last.lines) {
      add(before, idOf(line), line.units);
    }
    final cameIn = <String, int>{};
    for (final invoice in newest) {
      if (invoice.kind != StockInvoiceKind.cameIn) continue;
      if (invoice.createdAt.isBefore(since)) continue;
      for (final line in invoice.lines) {
        add(cameIn, idOf(line), line.units);
      }
    }
    // Stock added on other pages, and write-offs. A movement with a
    // reference belongs to an invoice (or undoes one that is gone).
    final lost = <String, int>{};
    for (final m in movements) {
      if (m.createdAt.isBefore(since) || m.referenceId != null) continue;
      if (stockArrivalReasons.contains(m.reason)) {
        add(cameIn, m.productId, m.delta);
      } else if (m.isVariance && m.varianceCode != 'count' && m.delta < 0) {
        add(lost, m.productId, -m.delta);
      }
    }

    // Till sales since. The receipts booked by earlier counts belong to
    // those counts.
    final counted = {
      for (final i in newest)
        if (i.saleId != null) i.saleId!,
    };
    final units = <String, int>{};
    final amounts = <String, double>{};
    final profits = <String, double?>{};
    for (final sale in sales) {
      if (counted.contains(sale.id) || !sale.createdAt.isAfter(since)) {
        continue;
      }
      for (final item in sale.items) {
        final id = item.productId;
        add(units, id, item.baseUnitsSold);
        amounts[id] = (amounts[id] ?? 0) + item.subtotal;
        final have = profits.containsKey(id) ? profits[id] : 0.0;
        final p = item.profit;
        profits[id] = have == null || p == null ? null : have + p;
      }
    }

    return {
      for (final id in {...before.keys, ...cameIn.keys, ...units.keys})
        id: StockPosition(
          before: before[id] ?? 0,
          since: since,
          cameIn: cameIn[id] ?? 0,
          lost: lost[id] ?? 0,
          soldUnits: units[id] ?? 0,
          soldAmount: amounts[id] ?? 0,
          soldProfit: profits.containsKey(id) ? profits[id] : 0,
        ),
    };
  }

  /// [quantity] of [product] with loose units that make whole packages
  /// taken as packages, as a count or a delivery stores them.
  static Product shelf(Product product, StockQuantity quantity) {
    final packages = [
      for (final pkg in product.packages)
        pkg.copyWith(packageCount: quantity.packages[pkg.id] ?? 0),
    ];
    var units = quantity.singles;
    for (final pkg in sheetPackages(product)) {
      units += (quantity.packages[pkg.id] ?? 0) * pkg.unitsPerPackage;
    }
    return sheetShelf(product.copyWith(
      stock: units,
      looseStock: quantity.singles,
      packages: packages,
    ));
  }

  static Map<String, int> _sealed(Product shelf) => {
        for (final pkg in sheetPackages(shelf))
          if (pkg.packageCount > 0) pkg.id: pkg.packageCount,
      };

  /// "3 Crate + 5"; null for a product sold by the unit.
  static String? textOf(Product shelf) {
    final pkgs = sheetPackages(shelf);
    if (pkgs.isEmpty) return null;
    final parts = [
      for (final pkg in pkgs)
        if (pkg.packageCount > 0) '${pkg.packageCount} ${pkg.name}',
      if (shelf.looseStock > 0) '${shelf.looseStock}',
    ];
    return parts.isEmpty ? '0' : parts.join(' + ');
  }

  /// An invoice line for [quantity] of [product], at its selling price.
  static StockInvoiceLine lineOf(
    Product product,
    StockQuantity quantity, {
    int before = 0,
    int change = 0,
  }) {
    final counted = shelf(product, quantity);
    final packages = _sealed(counted);
    final priced = StockSheetSales.soldLines(product,
        packages: packages, singles: counted.looseStock);
    return StockInvoiceLine(
      productId: product.id,
      name: product.name,
      units: counted.stock,
      amount: priced.fold(0.0, (sum, l) => sum + l.subtotal),
      text: textOf(counted),
      packages: packages,
      singles: counted.looseStock,
      before: before,
      change: change,
    );
  }

  /// Works out an in-store invoice of [quantities] (by product id).
  static StockCountPlan plan({
    required List<Product> products,
    required Map<String, StockQuantity> quantities,
    required Map<String, StockPosition> positions,
  }) {
    final lines = <StockInvoiceLine>[];
    final saleItems = <SaleItem>[];
    final soldLines = <StockInvoiceLine>[];
    final counts = <String, ({int units, Map<String, int> packages})>{};
    final soldOut = <String>[];
    DateTime? since;

    final sorted = [...products]..sort(byName);
    for (final product in sorted) {
      final typed = quantities[product.id];
      final position = positions[product.id];
      if (typed == null) {
        // Never on an invoice: not part of this.
        if (position == null || position.before + position.cameIn <= 0) {
          continue;
        }
        if (position.expected > 0) soldOut.add(product.name);
      }
      final quantity = typed ?? const StockQuantity();
      final counted = shelf(product, quantity);
      final packages = _sealed(counted);
      counts[product.id] = (units: counted.stock, packages: packages);

      // A first count only says what is there: nothing was sold.
      final outcome = position == null
          ? null
          : StockSheetSales.count(sheetDayShelf(product, position.expected),
              packages: packages, singles: counted.looseStock);
      final gone = outcome?.lines ?? const <SaleItem>[];
      saleItems.addAll(gone);
      final goneUnits = outcome?.soldUnits ?? 0;
      lines.add(lineOf(
        product,
        quantity,
        before: product.stock,
        change: counted.stock - (product.stock - goneUnits),
      ));

      if (position == null) continue;
      final sold = position.soldUnits + goneUnits;
      if (sold <= 0) continue;
      final gapProfit = outcome!.profit;
      final tillProfit = position.soldProfit;
      soldLines.add(StockInvoiceLine(
        productId: product.id,
        name: product.name,
        units: sold,
        amount: position.soldAmount + outcome.amount,
        text: textOf(sheetDayShelf(product, sold)),
        before: position.before,
        cameIn: position.cameIn,
        left: counted.stock,
        profit: gapProfit == null || tillProfit == null
            ? null
            : gapProfit + tillProfit,
      ));
      if (since == null || position.since.isBefore(since)) {
        since = position.since;
      }
    }
    return StockCountPlan(
      lines: lines,
      saleItems: saleItems,
      soldLines: soldLines,
      counts: counts,
      soldOut: soldOut,
      since: since,
    );
  }

  /// Finds the product of an invoice line among [products]: by id, else
  /// the only one with the same name (a product deleted and added again
  /// has a new id).
  static Product? Function(StockInvoiceLine line) finder(
      List<Product> products) {
    final byId = {for (final p in products) p.id: p};
    final named = <String, Product?>{};
    for (final p in products) {
      final name = p.name.trim().toLowerCase();
      named[name] = named.containsKey(name) ? null : p;
    }
    return (line) =>
        byId[line.realProductId] ?? named[line.name.trim().toLowerCase()];
  }

  /// What [line] holds, in the packages [product] has today: as it was
  /// typed, or worked out from its units when a package was removed or
  /// changed size since.
  static StockQuantity quantityOf(StockInvoiceLine line, Product product) {
    final pkgs = {for (final pkg in sheetPackages(product)) pkg.id: pkg};
    var units = line.singles;
    var known = true;
    line.packages.forEach((id, n) {
      final pkg = pkgs[id];
      if (pkg == null) {
        known = false;
      } else {
        units += n * pkg.unitsPerPackage;
      }
    });
    if (known && units == line.units) {
      return StockQuantity(packages: line.packages, singles: line.singles);
    }
    final fitted = sheetDayShelf(product, line.units);
    return StockQuantity(
        packages: _sealed(fitted), singles: fitted.looseStock);
  }

  /// [invoices] at today's selling prices: what is in the store and what
  /// came in is worth what it sells for now, so an edited price shows at
  /// once. A sold invoice keeps the prices it was sold at.
  static List<StockInvoice> atCurrentPrices(
      List<StockInvoice> invoices, List<Product> products) {
    final find = finder(products);
    return [
      for (final invoice in invoices)
        if (invoice.kind == StockInvoiceKind.sold)
          invoice
        else
          StockInvoice(
            id: invoice.id,
            kind: invoice.kind,
            createdAt: invoice.createdAt,
            author: invoice.author,
            countId: invoice.countId,
            saleId: invoice.saleId,
            since: invoice.since,
            lines: [
              for (final line in invoice.lines)
                switch (find(line)) {
                  null => line,
                  final product => line.copyWith(
                      amount: lineOf(product, quantityOf(line, product))
                          .amount),
                },
            ],
          ),
    ];
  }

  static int byName(Product a, Product b) =>
      a.name.toLowerCase().compareTo(b.name.toLowerCase());

  // ======================= WRITES =======================

  /// [plan] against what is stored now, as if [replacing] (the count being
  /// edited), its sold invoice and its receipt were already gone.
  Future<StockCountPlan> planCount(
    Map<String, StockQuantity> quantities, {
    StockInvoice? replacing,
  }) async {
    final products = await _products.getAllProducts();
    final all = await _invoices.getAll();
    final sold = replacing == null ? null : soldOf(replacing, all);
    return plan(
      products: products,
      quantities: quantities,
      positions: positions(
        invoices: [
          for (final i in all)
            if (i.id != replacing?.id && i.id != sold?.id) i,
        ],
        products: products,
        movements: await _movements.getAllMovements(),
        sales: [
          for (final sale in await _sales.getAllSales())
            if (sale.id != sold?.saleId) sale,
        ],
      ),
    );
  }

  /// Saves an in-store invoice, and the sold invoice when something sold
  /// since the last one. Returns the invoice to show: the sold one, or the
  /// in-store one.
  Future<StockInvoice> saveInStore(
    Map<String, StockQuantity> quantities, {
    required String author,
  }) async {
    if (quantities.isEmpty) {
      throw const StockInvoiceException('Enter at least one product.');
    }
    // One look at the stock, one sale, one count: a till sale in between
    // must not be counted as missing too.
    return _locked('stock_invoice_created', () async {
      final plan = await planCount(quantities);
      if (!quantities.keys.every(plan.counts.containsKey)) {
        throw const StockInvoiceException(
            'A product on the list no longer exists.');
      }
      final now = DateTime.now();
      final id = _uuid.v4();
      final byId = {for (final p in await _products.getAllProducts()) p.id: p};

      // The sale takes its units off the stock, so the stock must first be
      // what the invoices say (it can be anything: never counted, made up).
      final gone = SaleLedgerService.baseUnitsByProduct(plan.saleItems);
      final corrected = {
        for (final MapEntry(key: productId, value: units) in gone.entries)
          if (byId[productId] case final product?
              when product.stock != plan.counts[productId]!.units + units)
            productId: (
              units: plan.counts[productId]!.units + units,
              packages: _sealed(sheetDayShelf(
                  product, plan.counts[productId]!.units + units)),
            ),
      };
      final changes = <String, int>{};
      Future<void> record(
          Map<String, ({int units, Map<String, int> packages})> counts) async {
        final made = await _products.recordStockCounts(
          counts,
          referenceId: id,
          note: 'Stock invoice: in store',
        );
        made.forEach((productId, change) =>
            changes[productId] = (changes[productId] ?? 0) + change);
      }

      Sale? sale;
      if (plan.saleItems.isNotEmpty) {
        final total = plan.saleItems.fold(0.0, (sum, l) => sum + l.subtotal);
        sale = Sale(
          id: _uuid.v4(),
          items: plan.saleItems,
          total: total,
          paymentMethod: kPaymentCash,
          employeeId: author,
          amountPaid: total,
          createdAt: now,
        );
      }
      var booked = false;
      try {
        if (corrected.isNotEmpty) await record(corrected);
        if (sale != null) {
          await _ledger.commitSale(sale);
          booked = true;
        }
        await record(plan.counts);
        final invoice = StockInvoice(
          id: id,
          kind: StockInvoiceKind.inStore,
          lines: plan.lines,
          createdAt: now,
          author: author,
        );
        final sold = plan.soldLines.isEmpty
            ? null
            : StockInvoice(
                id: 'sold-$id',
                kind: StockInvoiceKind.sold,
                lines: [...plan.soldLines]
                  ..sort((a, b) => b.amount.compareTo(a.amount)),
                createdAt: now,
                author: author,
                countId: id,
                saleId: sale?.id,
                since: plan.since,
              );
        if (!await _invoices.insert(invoice) ||
            (sold != null && !await _invoices.insert(sold))) {
          await _invoices.delete(id);
          throw const StockInvoiceException('The invoice could not be saved.');
        }
        return sold ?? invoice;
      } catch (_) {
        // Nothing half done: take the sale and the count back.
        if (booked) await _ledger.deleteSale(sale!);
        await _undoCount(id, changes);
        rethrow;
      }
    });
  }

  /// Saves a came-in invoice and adds its goods to the stock.
  Future<StockInvoice> saveCameIn(
    Map<String, StockQuantity> quantities, {
    required String author,
  }) {
    return _locked('stock_invoice_created', () async {
      final byId = {
        for (final p in await _products.getAllProducts()) p.id: p,
      };
      final lines = <StockInvoiceLine>[];
      for (final MapEntry(key: id, value: quantity) in quantities.entries) {
        final product = byId[id];
        if (product == null) {
          throw const StockInvoiceException(
              'A product on the list no longer exists.');
        }
        final line = lineOf(product, quantity, before: product.stock);
        if (line.units > 0) lines.add(line);
      }
      if (lines.isEmpty) {
        throw const StockInvoiceException('Enter at least one product.');
      }
      lines.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      final invoice = StockInvoice(
        id: _uuid.v4(),
        kind: StockInvoiceKind.cameIn,
        lines: lines,
        createdAt: DateTime.now(),
        author: author,
      );
      await _products.applyStockChanges(
        {for (final l in lines) l.productId: l.units},
        reason: 'delivery',
        referenceId: invoice.id,
        note: 'Stock invoice: came in',
        sealedPackages: {
          for (final l in lines)
            if (l.packages.isNotEmpty) l.productId: l.packages,
        },
      );
      if (!await _invoices.insert(invoice)) {
        await _undoCameIn(invoice);
        throw const StockInvoiceException('The invoice could not be saved.');
      }
      return invoice;
    });
  }

  /// The invoice that can be changed or deleted: the newest one a person
  /// made. Earlier ones are already part of what sold after them.
  static StockInvoice? changeable(List<StockInvoice> newestFirst) {
    for (final invoice in newestFirst) {
      if (invoice.kind != StockInvoiceKind.sold && !invoice.isListOnly) {
        return invoice;
      }
    }
    return null;
  }

  /// Whether [invoice] can be edited or deleted: the [changeable] one, and
  /// any record-only one (nothing else depends on it but its Sold list).
  static bool canChange(StockInvoice invoice, List<StockInvoice> all) =>
      invoice.isListOnly || changeable(all)?.id == invoice.id;

  /// The in-store invoice a sold one belongs to. Sold lists copied from
  /// paper carry no link: they have the time of their count.
  static StockInvoice? countOf(StockInvoice sold, List<StockInvoice> all) {
    for (final i in all) {
      if (i.kind != StockInvoiceKind.inStore) continue;
      if (sold.countId == null
          ? i.isListOnly &&
              sold.saleId == null &&
              i.createdAt.isAtSameMomentAs(sold.createdAt)
          : i.id == sold.countId) {
        return i;
      }
    }
    return null;
  }

  static StockInvoice? soldOf(StockInvoice count, List<StockInvoice> all) {
    for (final i in all) {
      if (i.kind == StockInvoiceKind.sold && countOf(i, all)?.id == count.id) {
        return i;
      }
    }
    return null;
  }

  /// Replaces the record-only [old] with [quantities], at the same time of
  /// the same day, and works its Sold list out again. Never touches the
  /// stock or the sales.
  Future<StockInvoice> replaceList(
    StockInvoice old,
    Map<String, StockQuantity> quantities, {
    required String author,
  }) =>
      _locked('stock_invoice_edited', () async {
        final products = await _products.getAllProducts();
        final lines = <StockInvoiceLine>[];
        for (final product in [...products]..sort(byName)) {
          final quantity = quantities[product.id];
          if (quantity == null) continue;
          final line = lineOf(product, quantity);
          if (line.units == 0 && old.kind == StockInvoiceKind.cameIn) continue;
          lines.add(line.copyWith(
              productId: '${StockInvoiceLine.listPrefix}${product.id}'));
        }
        if (lines.isEmpty) {
          throw const StockInvoiceException('Enter at least one product.');
        }
        final made = StockInvoice(
          id: _uuid.v4(),
          kind: old.kind,
          lines: lines,
          createdAt: old.createdAt,
          author: author,
        );
        await _swapList(old, made, products);
        return made;
      });

  /// Puts [made] (null: nothing) in the place of the record-only [old],
  /// with the Sold lists that depend on it.
  Future<void> _swapList(
      StockInvoice old, StockInvoice? made, List<Product> products) async {
    final before = await _invoices.getAll();
    if (!before.any((i) => i.id == old.id)) {
      throw const StockInvoiceException('This invoice was changed meanwhile.');
    }
    final after = [
      for (final i in before)
        if (i.id != old.id) i,
      if (made != null) made,
    ]..sort(StockInvoiceRepository.newestFirst);

    // Its own Sold list, and the one of the next count.
    final add = <StockInvoice>[if (made != null) made];
    final remove = <String>[old.id];
    for (final sold in before) {
      if (sold.kind != StockInvoiceKind.sold) continue;
      final count = countOf(sold, before);
      if (count == null || !count.isListOnly) continue;
      final own = count.id == old.id;
      if (own && made == null) {
        remove.add(sold.id);
        continue;
      }
      if (!own && count.createdAt.isBefore(old.createdAt)) continue;
      final again =
          _listSold(sold, count, own ? made! : count, after, products);
      if (again == null) continue;
      add.add(again);
      remove.add(sold.id);
    }

    final saved = <String>[];
    for (final invoice in add) {
      if (!await _invoices.insert(invoice)) {
        for (final id in saved) {
          await _invoices.delete(id);
        }
        throw const StockInvoiceException('The invoice could not be saved.');
      }
      saved.add(invoice.id);
    }
    for (final id in remove) {
      if (!await _invoices.delete(id)) {
        throw const StockInvoiceException(
            'The change was saved, but the old invoice is still listed.');
      }
    }
  }

  /// [sold] worked out again for [count] (which was [oldCount]) from the
  /// record-only lists in [all]: before + came in - left. Null when there
  /// is no earlier count to start from, or nothing changes.
  static StockInvoice? _listSold(
    StockInvoice sold,
    StockInvoice oldCount,
    StockInvoice count,
    List<StockInvoice> all,
    List<Product> products,
  ) {
    StockInvoice? start;
    for (final i in all) {
      if (i.kind == StockInvoiceKind.inStore &&
          i.isListOnly &&
          i.createdAt.isBefore(count.createdAt)) {
        start = i;
        break;
      }
    }
    if (start == null) {
      // Nothing to work it out from: it only follows its count.
      return oldCount.id == count.id
          ? null
          : StockInvoice(
              id: 'sold-${_uuid.v4()}',
              kind: StockInvoiceKind.sold,
              lines: sold.lines,
              createdAt: count.createdAt,
              author: sold.author,
              countId: count.id,
              since: sold.since,
            );
    }
    Map<String, int> unitsOf(Iterable<StockInvoice> from) {
      final units = <String, int>{};
      for (final line in from.expand((i) => i.lines)) {
        units[line.realProductId] =
            (units[line.realProductId] ?? 0) + line.units;
      }
      return units;
    }

    final before = unitsOf([start]);
    final cameIn = unitsOf(all.where((i) =>
        i.kind == StockInvoiceKind.cameIn &&
        i.isListOnly &&
        !i.createdAt.isBefore(start!.createdAt) &&
        !i.createdAt.isAfter(count.createdAt)));
    final left = unitsOf([count]);
    final wasListed = {for (final l in oldCount.lines) l.realProductId};
    final oldLines = {for (final l in sold.lines) l.realProductId: l};
    final byId = {for (final p in products) p.id: p};

    final lines = <StockInvoiceLine>[];
    var changed = oldCount.id != count.id;
    for (final id in {...oldLines.keys, ...before.keys, ...cameIn.keys}) {
      final old = oldLines[id];
      // Left out of the count: sold out if the list already said so,
      // otherwise not counted.
      final listed = left.containsKey(id);
      final soldOut = !listed && old != null && !wasListed.contains(id);
      if (!listed && !soldOut) {
        changed = changed || old != null;
        continue;
      }
      final b = before[id] ?? 0;
      final c = cameIn[id] ?? 0;
      final l = left[id] ?? 0;
      if (old != null && old.before == b && old.cameIn == c && old.left == l) {
        lines.add(old);
        continue;
      }
      final units = b + c - l;
      final product = byId[id];
      if (units <= 0 || product == null) {
        changed = changed || old != null;
        continue;
      }
      changed = true;
      final shelf = sheetDayShelf(product, units);
      final priced = SheetOutcome(
        lines: StockSheetSales.soldLines(product,
            packages: _sealed(shelf), singles: shelf.looseStock),
        stockAfter: l,
      );
      lines.add(StockInvoiceLine(
        productId: id,
        name: product.name,
        units: units,
        amount: priced.amount,
        text: textOf(shelf),
        before: b,
        cameIn: c,
        left: l,
        profit: priced.profit,
      ));
    }
    if (!changed) return null;
    return StockInvoice(
      id: 'sold-${_uuid.v4()}',
      kind: StockInvoiceKind.sold,
      lines: lines..sort((a, b) => b.amount.compareTo(a.amount)),
      createdAt: count.createdAt,
      author: count.author,
      countId: count.id,
      since: start.createdAt,
    );
  }

  /// Deletes [invoice] ([canChange] must allow it) with everything it did: the sold invoice and its receipt, and the stock change.
  Future<void> delete(StockInvoice invoice) {
    return _locked('stock_invoice_deleted', () async {
      if (invoice.isListOnly) {
        await _swapList(invoice, null, await _products.getAllProducts());
        return;
      }
      final all = await _invoices.getAll();
      if (changeable(all)?.id != invoice.id) {
        throw const StockInvoiceException(
            'Only the newest invoice can be changed.');
      }
      final soldInvoices = [
        for (final i in all)
          if (i.countId == invoice.id) i,
      ];
      Sale? sale;
      for (final sold in soldInvoices) {
        final saleId = sold.saleId;
        if (saleId != null) sale = await _sales.getSaleById(saleId);
      }
      await _ensureStockCovers(invoice, sale);

      if (sale != null) await _ledger.deleteSale(sale);
      if (invoice.kind == StockInvoiceKind.inStore) {
        await _undoCount(invoice.id,
            {for (final l in invoice.lines) l.productId: l.change});
      } else {
        await _undoCameIn(invoice);
      }
      for (final sold in soldInvoices) {
        await _invoices.delete(sold.id);
      }
      if (!await _invoices.delete(invoice.id)) {
        throw const StockInvoiceException(
            'The stock was put back, but the invoice could not be deleted.');
      }
    });
  }

  /// Refuses a deletion that would take more than what is left.
  Future<void> _ensureStockCovers(StockInvoice invoice, Sale? sale) async {
    final returned = SaleLedgerService.baseUnitsByProduct(
        sale?.items ?? const <SaleItem>[]);
    final byId = {for (final p in await _products.getAllProducts()) p.id: p};
    for (final line in invoice.lines) {
      final product = byId[line.productId];
      if (product == null) continue;
      final taken = invoice.kind == StockInvoiceKind.inStore
          ? line.change
          : line.units;
      if (product.stock + (returned[line.productId] ?? 0) < taken) {
        throw StockInvoiceException(
            'Some of the ${line.name} on this invoice is already sold.');
      }
    }
  }

  Future<void> _undoCount(String id, Map<String, int> changes) =>
      _takeBack({for (final e in changes.entries) e.key: -e.value},
          // Not a count: a plain change after the one it undoes.
          reason: 'undo_count',
          referenceId: id,
          note: 'Stock invoice deleted: in store');

  Future<void> _undoCameIn(StockInvoice invoice) =>
      _takeBack({for (final l in invoice.lines) l.productId: -l.units},
          // The same reason, so what came in nets out.
          reason: 'delivery',
          referenceId: invoice.id,
          note: 'Stock invoice deleted: came in');

  Future<void> _takeBack(
    Map<String, int> changes, {
    required String reason,
    required String referenceId,
    required String note,
  }) async {
    final known = {for (final p in await _products.getAllProducts()) p.id};
    await _products.applyStockChanges(
      {
        for (final e in changes.entries)
          if (known.contains(e.key)) e.key: e.value,
      },
      reason: reason,
      referenceId: 'undo:$referenceId',
      note: note,
    );
  }

  // ======================= PAPER =======================

  static final DateFormat _date = DateFormat('d MMM y HH:mm');

  /// [invoice] as a receipt, to show, share or print. Never profit.
  static ReceiptDocument document(
    StockInvoice invoice,
    ReceiptSettings settings, {
    MoneyFormat? money,
    String? fallbackShopName,
  }) {
    final fmt = money ?? MoneyFormat.current;
    final sold = invoice.kind == StockInvoiceKind.sold;
    final name = settings.headerName(fallbackShopName);
    final since = invoice.since;
    final reference = invoice.countId ?? invoice.id;
    return ReceiptDocument(
      header: [
        if (name.isNotEmpty) ReceiptTitle(name),
        ReceiptCentered(invoice.kind.label.toUpperCase(), bold: true),
        ReceiptMeta(_date.format(invoice.createdAt),
            '#${ReceiptDocument.shortRef(reference)}'),
        if (sold && since != null) ReceiptText('Since ${_date.format(since)}'),
        if (invoice.author.isNotEmpty) ReceiptText('By: ${invoice.author}'),
        if (sold) const ReceiptText('Before + in - left = sold', muted: true),
      ],
      items: [
        for (final (i, line) in invoice.lines.indexed)
          ReceiptItemLine(
            index: i,
            name: sold && line.text != null
                ? '${i + 1}. ${line.name}: ${line.text}'
                : '${i + 1}. ${line.name}',
            detail: sold
                ? '${line.before} + ${line.cameIn} - ${line.left} = '
                    '${line.before + line.cameIn - line.left}'
                    '${line.other == 0 ? '' : ' (${line.units} sold)'}'
                : line.text == null
                    ? '${line.units}'
                    : '${line.text} (${line.units})',
            amount: fmt.format(line.amount),
          ),
      ],
      footer: [
        ReceiptPair('Products', '${invoice.lines.length}'),
        ReceiptPair('TOTAL', fmt.format(invoice.total),
            emphasis: ReceiptEmphasis.total),
      ],
    );
  }
}
