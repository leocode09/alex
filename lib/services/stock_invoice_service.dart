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

/// Where a product stood before a count: the last in-store invoice listing
/// it, or its stock just before the first came-in invoice listing it.
class StockPosition {
  const StockPosition({
    required this.before,
    required this.since,
    this.cameIn = 0,
    this.soldUnits = 0,
    this.soldAmount = 0,
    this.soldProfit = 0,
  });

  final int before;
  final DateTime since;

  /// Units that arrived since.
  final int cameIn;

  /// What the till sold since.
  final int soldUnits;
  final double soldAmount;
  final double? soldProfit;
}

/// What saving an in-store invoice will do.
class StockCountPlan {
  const StockCountPlan({
    required this.lines,
    required this.saleItems,
    required this.soldLines,
    required this.counts,
    required this.missing,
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

  /// Products of earlier invoices left out of this one: their stock stays.
  final List<String> missing;

  /// When the sold period starts (the oldest count it goes back to).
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
/// already lowered the expected stock, so nothing is sold twice), the
/// count and the goods are stock movements.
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

  /// Where each product of [invoices] stands (see [StockPosition]).
  static Map<String, StockPosition> positions({
    required List<StockInvoice> invoices,
    required List<InventoryMovement> movements,
    required List<Sale> sales,
  }) {
    final newest = [...invoices]..sort(StockInvoiceRepository.newestFirst);
    final start = <String, (int, DateTime)>{};
    for (final invoice in newest) {
      if (invoice.kind != StockInvoiceKind.inStore) continue;
      for (final line in invoice.lines) {
        start.putIfAbsent(line.productId, () => (line.units, invoice.createdAt));
      }
    }
    // Never counted, but received through an invoice: from the first one.
    for (final invoice in newest.reversed) {
      if (invoice.kind != StockInvoiceKind.cameIn) continue;
      for (final line in invoice.lines) {
        start.putIfAbsent(
            line.productId, () => (line.before, invoice.createdAt));
      }
    }
    if (start.isEmpty) return const {};

    // Goods from the movement log (it also has the restocks made on other
    // pages); from the invoices once the log no longer goes back that far.
    final logStart = InventoryMovementRepository.historyStart(movements);
    final fromLog = <String, int>{};
    for (final m in movements) {
      final at = start[m.productId]?.$2;
      if (at == null || !stockArrivalReasons.contains(m.reason)) continue;
      if (m.createdAt.isBefore(at)) continue;
      fromLog[m.productId] = (fromLog[m.productId] ?? 0) + m.delta;
    }
    final fromInvoices = <String, int>{};
    for (final invoice in newest) {
      if (invoice.kind != StockInvoiceKind.cameIn) continue;
      for (final line in invoice.lines) {
        final at = start[line.productId]!.$2;
        if (invoice.createdAt.isBefore(at)) continue;
        fromInvoices[line.productId] =
            (fromInvoices[line.productId] ?? 0) + line.units;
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
      if (counted.contains(sale.id)) continue;
      for (final item in sale.items) {
        final id = item.productId;
        final at = start[id]?.$2;
        if (at == null || !sale.createdAt.isAfter(at)) continue;
        units[id] = (units[id] ?? 0) + item.baseUnitsSold;
        amounts[id] = (amounts[id] ?? 0) + item.subtotal;
        final have = profits.containsKey(id) ? profits[id] : 0.0;
        final p = item.profit;
        profits[id] = have == null || p == null ? null : have + p;
      }
    }

    return {
      for (final MapEntry(key: id, value: (before, at)) in start.entries)
        id: StockPosition(
          before: before,
          since: at,
          cameIn: (logStart != null && logStart.isAfter(at)
                  ? fromInvoices[id]
                  : fromLog[id]) ??
              0,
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
    final missing = <String>[];
    DateTime? since;

    final sorted = [...products]..sort(byName);
    for (final product in sorted) {
      final quantity = quantities[product.id];
      final position = positions[product.id];
      if (quantity == null) {
        if (position != null) missing.add(product.name);
        continue;
      }
      final counted = shelf(product, quantity);
      final packages = _sealed(counted);
      counts[product.id] = (units: counted.stock, packages: packages);

      // A first count only says what is there: nothing was sold.
      final outcome = position == null
          ? null
          : StockSheetSales.count(sheetShelf(product),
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
      missing: missing,
      since: since,
    );
  }

  static int byName(Product a, Product b) =>
      a.name.toLowerCase().compareTo(b.name.toLowerCase());

  // ======================= WRITES =======================

  /// [plan] against what is stored now.
  Future<StockCountPlan> planCount(
          Map<String, StockQuantity> quantities) async =>
      plan(
        products: await _products.getAllProducts(),
        quantities: quantities,
        positions: positions(
          invoices: await _invoices.getAll(),
          movements: await _movements.getAllMovements(),
          sales: await _sales.getAllSales(),
        ),
      );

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
      if (plan.lines.length != quantities.length) {
        throw const StockInvoiceException(
            'A product on the list no longer exists.');
      }
      final now = DateTime.now();
      final id = _uuid.v4();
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
        await _ledger.commitSale(sale);
      }
      var counted = false;
      try {
        await _products.recordStockCounts(
          plan.counts,
          referenceId: id,
          note: 'Stock invoice: in store',
        );
        counted = true;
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
        if (sale != null) await _ledger.deleteSale(sale);
        if (counted) await _undoCount(id, plan.lines);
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
      if (invoice.kind != StockInvoiceKind.sold) return invoice;
    }
    return null;
  }

  /// Deletes [invoice] (it must be the [changeable] one) with everything
  /// it did: the sold invoice and its receipt, and the stock change.
  Future<void> delete(StockInvoice invoice) {
    return _locked('stock_invoice_deleted', () async {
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
        await _undoCount(invoice.id, invoice.lines);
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

  Future<void> _undoCount(String id, List<StockInvoiceLine> lines) =>
      _takeBack({for (final l in lines) l.productId: -l.change},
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
