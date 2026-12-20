import '../models/inventory_movement.dart';
import '../models/product.dart';
import '../models/sale.dart';
import '../repositories/product_repository.dart';
import '../utils/date_ranges.dart';
import 'stock_sheet.dart';
import 'stock_sheet_sales.dart';

enum SheetEntryKind { count, sale, delivery }

/// One thing recorded for a product on a day: a count (with the sale of
/// its gap), a sale, or a delivery. It can be edited or undone.
class SheetEntry {
  const SheetEntry({
    required this.kind,
    required this.time,
    required this.units,
    this.movement,
    this.sale,
    this.lines = const [],
  });

  final SheetEntryKind kind;
  final DateTime time;

  /// Count: units counted. Sale: units sold. Delivery: units delivered,
  /// edits included.
  final int units;

  /// The count or delivery movement.
  final InventoryMovement? movement;

  /// The receipt: a sale's own, or the one a count made of its gap.
  final Sale? sale;

  /// The product's lines on [sale].
  final List<SaleItem> lines;

  int get soldUnits => lines.fold(0, (sum, l) => sum + l.baseUnitsSold);
  double get amount => lines.fold(0.0, (sum, l) => sum + l.subtotal);

  /// A count's change beyond its sale: found (+) or lost (−).
  int get countChange => kind == SheetEntryKind.count ? movement!.delta : 0;

  /// Stable id, for keys.
  String get id => movement?.id ?? sale!.id;
}

/// What was recorded for a product on a day, and the maths to edit or
/// undo it.
class StockSheetHistory {
  const StockSheetHistory._();

  /// Entries of [product] on [day], newest first: counts, sales (from the
  /// till too) and deliveries, without those undone.
  static List<SheetEntry> of({
    required Product product,
    required Iterable<InventoryMovement> movements,
    required Iterable<Sale> sales,
    required DateTime day,
  }) {
    final range = DayRange.day(day);
    final own = [
      for (final m in movements)
        if (m.productId == product.id) m,
    ];
    final undone = undoneMovementIds(own);
    final edits = <String, int>{};
    for (final m in own) {
      final ref = m.referenceId;
      if (ref != null && ref.startsWith(sheetEditPrefix)) {
        final id = ref.substring(sheetEditPrefix.length);
        edits[id] = (edits[id] ?? 0) + m.delta;
      }
    }

    final salesById = <String, Sale>{};
    for (final sale in sales) {
      if (range.contains(sale.createdAt)) salesById[sale.id] = sale;
    }
    List<SaleItem> linesOf(Sale sale) => [
          for (final item in sale.items)
            if (item.productId == product.id) item,
        ];

    final entries = <SheetEntry>[];
    final linkedSales = <String>{};
    for (final m in own) {
      if (!range.contains(m.createdAt) || undone.contains(m.id)) continue;
      final ref = m.referenceId ?? '';
      if (ref.startsWith(sheetUndoPrefix) || ref.startsWith(sheetEditPrefix)) {
        continue;
      }
      if (m.isVariance) {
        final sale = salesById[ref];
        if (sale != null) linkedSales.add(sale.id);
        entries.add(SheetEntry(
          kind: SheetEntryKind.count,
          time: m.createdAt,
          units: m.stockAfter,
          movement: m,
          sale: sale,
          lines: sale == null ? const [] : linesOf(sale),
        ));
      } else if (stockSheetDeliveryReasons.contains(m.reason) && m.delta > 0) {
        final units = m.delta + (edits[m.id] ?? 0);
        if (units <= 0) continue;
        entries.add(SheetEntry(
          kind: SheetEntryKind.delivery,
          time: m.createdAt,
          units: units,
          movement: m,
        ));
      }
    }
    for (final sale in salesById.values) {
      if (linkedSales.contains(sale.id)) continue;
      final lines = linesOf(sale);
      if (lines.isEmpty) continue;
      entries.add(SheetEntry(
        kind: SheetEntryKind.sale,
        time: sale.createdAt,
        units: lines.fold(0, (sum, l) => sum + l.baseUnitsSold),
        sale: sale,
        lines: lines,
      ));
    }
    entries.sort((a, b) => b.time.compareTo(a.time));
    return entries;
  }

  /// [product] as it is once [entry] is undone (the dialog edits against
  /// it). Mirrors the undo: a receipt's lines go back into their
  /// packages, then the count's or delivery's change is reversed.
  static Product without(Product product, SheetEntry entry) {
    var p = product;
    if (entry.lines.isNotEmpty) p = withLinesBack(p, entry.lines);
    final reverse = switch (entry.kind) {
      SheetEntryKind.count => -entry.countChange,
      SheetEntryKind.delivery => -entry.units,
      SheetEntryKind.sale => 0,
    };
    if (reverse != 0) {
      p = ProductRepository.withStock(p, p.stock + reverse);
    }
    return p;
  }

  /// [product] with [lines] sold back: package lines into their sealed
  /// counts, the rest loose.
  static Product withLinesBack(Product product, List<SaleItem> lines) {
    var loose = product.looseStock;
    var stock = product.stock;
    final packages = [for (final pkg in product.packages) pkg.copyWith()];
    for (final line in lines) {
      if (line.productId != product.id) continue;
      stock += line.baseUnitsSold;
      final i = packages.indexWhere((p) => p.id == line.packageId);
      if (line.packageId != null && i >= 0) {
        packages[i] = packages[i]
            .copyWith(packageCount: packages[i].packageCount + line.quantity);
      } else {
        loose += line.baseUnitsSold;
      }
    }
    return product.copyWith(
      stock: stock,
      looseStock: loose,
      packages: packages,
    );
  }

  /// What the dialog starts from when [entry] is edited, against
  /// [before] (the product with [entry] undone): package id → whole
  /// packages, and single units.
  static (Map<String, int>, int) initialFor(Product before, SheetEntry entry) {
    final pkgs = sheetPackages(before);
    switch (entry.kind) {
      case SheetEntryKind.sale:
        final packages = <String, int>{};
        var singles = 0;
        for (final line in entry.lines) {
          final id = line.packageId;
          if (id != null && pkgs.any((p) => p.id == id)) {
            packages[id] = (packages[id] ?? 0) + line.quantity;
          } else {
            singles += line.baseUnitsSold;
          }
        }
        return (packages, singles);
      case SheetEntryKind.delivery:
        return split(pkgs, entry.units);
      case SheetEntryKind.count:
        if (pkgs.isEmpty) return (const {}, entry.units);
        // What was on the shelf: the expected packages less those sold.
        final packages = <String, int>{};
        var inPackages = 0;
        for (final pkg in pkgs) {
          var count = pkg.packageCount;
          for (final line in entry.lines) {
            if (line.packageId == pkg.id) count -= line.quantity;
          }
          if (count < 0) count = 0;
          packages[pkg.id] = count;
          inPackages += count * pkg.unitsPerPackage;
        }
        final singles = entry.units - inPackages;
        if (singles >= 0) return (packages, singles);
        return split(pkgs, entry.units);
    }
  }

  /// [units] as whole packages, biggest first, and the rest as singles
  /// (one step per package, never one package at a time).
  static (Map<String, int>, int) split(List<ProductPackage> pkgs, int units) {
    final packages = <String, int>{};
    var left = units < 0 ? 0 : units;
    final bySize = [...pkgs]
      ..sort((a, b) => b.unitsPerPackage.compareTo(a.unitsPerPackage));
    for (final pkg in bySize) {
      final size = pkg.unitsPerPackage;
      if (size <= 0) continue;
      final count = left ~/ size;
      packages[pkg.id] = count;
      left -= count * size;
    }
    return (packages, left);
  }

  /// [sale]'s lines with [product]'s replaced by [newLines]: a line of a
  /// package already on the receipt keeps its price and discount.
  static List<SaleItem> replaceLines(
    Sale sale,
    Product product,
    List<SaleItem> newLines,
  ) {
    final old = [
      for (final item in sale.items)
        if (item.productId == product.id) item,
    ];
    SaleItem keepPrice(SaleItem line) {
      for (final o in old) {
        if (o.packageId == line.packageId &&
            o.unitsPerPackage == line.unitsPerPackage) {
          return SaleItem(
            productId: o.productId,
            productName: o.productName,
            quantity: line.quantity,
            price: o.price,
            discount: o.discount,
            packageId: o.packageId,
            packageName: o.packageName,
            unitsPerPackage: o.unitsPerPackage,
            costPrice: o.costPrice,
          );
        }
      }
      return line;
    }

    return [
      for (final item in sale.items)
        if (item.productId != product.id) item,
      for (final line in newLines) keepPrice(line),
    ];
  }
}
