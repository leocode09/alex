import 'package:intl/intl.dart';

import '../models/product.dart';
import '../models/sale.dart';
import '../providers/receipt_provider.dart';
import '../utils/date_ranges.dart';
import '../utils/money_format.dart';
import 'receipt_document.dart';

/// Packages of [product] that can be counted and sold whole.
List<ProductPackage> sheetPackages(Product product) => [
      for (final pkg in product.packages)
        if (pkg.id != productPackageSingleItemId && pkg.unitsPerPackage > 0)
          pkg,
    ];

/// [product] as the stock sheet counts it: loose units that make whole
/// packages are taken as sealed packages (biggest first, one step per
/// package), since packages are the default. Stock is unchanged; the same
/// product when nothing folds.
Product sheetShelf(Product product) {
  final pkgs = sheetPackages(product);
  if (pkgs.isEmpty) return product;
  var loose = product.looseStock;
  final bySize = [...pkgs]
    ..sort((a, b) => b.unitsPerPackage.compareTo(a.unitsPerPackage));
  final extra = <String, int>{};
  for (final pkg in bySize) {
    final n = loose ~/ pkg.unitsPerPackage;
    if (n <= 0) continue;
    extra[pkg.id] = n;
    loose -= n * pkg.unitsPerPackage;
  }
  if (extra.isEmpty) return product;
  return product.copyWith(
    looseStock: loose,
    packages: [
      for (final pkg in product.packages)
        extra.containsKey(pkg.id)
            ? pkg.copyWith(packageCount: pkg.packageCount + extra[pkg.id]!)
            : pkg,
    ],
  );
}

/// [product] as it stood at the end of an earlier day, when it held
/// [units]: the sheet does not know that day's sealed counts, so they are
/// whole packages, biggest first, and the rest loose ([sheetShelf]).
Product sheetDayShelf(Product product, int units) {
  final n = units < 0 ? 0 : units;
  return sheetShelf(product.copyWith(
    stock: n,
    looseStock: n,
    packages: [
      for (final pkg in product.packages) pkg.copyWith(packageCount: 0),
    ],
  ));
}

/// The "Single" line of a product sold by the unit next to its packages.
final ProductPackage sheetSinglePackage = ProductPackage(
  id: productPackageSingleItemId,
  name: 'Single',
  unitsPerPackage: 1,
);

/// What a stock-sheet entry means: the sale lines it makes and what is
/// left afterwards.
class SheetOutcome {
  const SheetOutcome({
    required this.lines,
    required this.stockAfter,
    this.extra = 0,
  });

  /// Sale lines (empty when nothing was sold).
  final List<SaleItem> lines;

  /// Units in stock once the entry is saved.
  final int stockAfter;

  /// Units found above the expected stock (a count only).
  final int extra;

  int get soldUnits => lines.fold(0, (sum, l) => sum + l.baseUnitsSold);
  double get amount => lines.fold(0.0, (sum, l) => sum + l.subtotal);

  /// Null when a line has no cost price.
  double? get profit {
    var total = 0.0;
    for (final line in lines) {
      final p = line.profit;
      if (p == null) return null;
      total += p;
    }
    return total;
  }

  bool get sold => lines.isNotEmpty;
}

/// Sale lines and their maths for the daily stock sheet: a count turned
/// into what was sold, or what was sold turned into what is left.
class StockSheetSales {
  const StockSheetSales._();

  /// One sale line of [quantity] [package]s of [product] (no package: the
  /// product's own unit; [sheetSinglePackage]: loose units of a product
  /// with packages). Prices and costs as the till uses them.
  static SaleItem line(Product product, ProductPackage? package, int quantity) {
    if (package == null) {
      return SaleItem(
        productId: product.id,
        productName: product.name,
        quantity: quantity,
        price: product.price,
        costPrice: product.costPrice,
      );
    }
    final units = package.unitsPerPackage;
    final packageCost = package.packageCostPrice;
    return SaleItem(
      productId: product.id,
      productName: '${product.name} (${package.name})',
      quantity: quantity,
      price: sellingPriceForPackage(unitPrice: product.price, pkg: package),
      packageId: package.id,
      packageName: package.name,
      unitsPerPackage: units,
      costPrice: packageCost != null && units > 0
          ? packageCost / units
          : product.costPrice,
    );
  }

  /// Lines for [packages] (package id → count) and [singles] sold.
  static List<SaleItem> soldLines(
    Product product, {
    Map<String, int> packages = const {},
    int singles = 0,
  }) {
    final pkgs = sheetPackages(product);
    return [
      for (final pkg in pkgs)
        if ((packages[pkg.id] ?? 0) > 0) line(product, pkg, packages[pkg.id]!),
      if (singles > 0)
        line(product, pkgs.isEmpty ? null : sheetSinglePackage, singles),
    ];
  }

  /// What was sold, typed as [packages] and [singles]: the stock left.
  static SheetOutcome sold(
    Product product, {
    Map<String, int> packages = const {},
    int singles = 0,
  }) {
    final lines = soldLines(product, packages: packages, singles: singles);
    final units = lines.fold(0, (sum, l) => sum + l.baseUnitsSold);
    return SheetOutcome(lines: lines, stockAfter: product.stock - units);
  }

  /// What was counted, as [packages] (package id → whole packages on the
  /// shelf) and [singles] (loose units): the gap to the expected stock
  /// becomes sale lines.
  ///
  /// Each package missing is sold as a package and missing loose units as
  /// singles. Loose units above the expected ones mean a package was opened
  /// for them (smallest first), so it counts as units sold, not as a
  /// package. When the packages do not explain the gap (a big package
  /// broken into small ones), the gap is sold as single units.
  static SheetOutcome count(
    Product product, {
    Map<String, int> packages = const {},
    int singles = 0,
  }) {
    final pkgs = sheetPackages(product);
    var counted = singles;
    for (final pkg in pkgs) {
      counted += (packages[pkg.id] ?? 0) * pkg.unitsPerPackage;
    }
    final gap = product.stock - counted;
    if (gap <= 0) {
      return SheetOutcome(lines: const [], stockAfter: counted, extra: -gap);
    }
    if (pkgs.isEmpty) {
      return SheetOutcome(
        lines: [line(product, null, gap)],
        stockAfter: counted,
      );
    }

    final missing = <String, int>{
      for (final pkg in pkgs)
        pkg.id: pkg.packageCount - (packages[pkg.id] ?? 0),
    };
    var missingSingles = product.looseStock - singles;
    final bySize = [...pkgs]
      ..sort((a, b) => a.unitsPerPackage.compareTo(b.unitsPerPackage));
    for (final pkg in bySize) {
      if (missingSingles >= 0) break;
      final gone = missing[pkg.id]!;
      if (gone <= 0) continue;
      final units = pkg.unitsPerPackage;
      // Packages opened to make the extra loose units (one step, never one
      // package at a time: counts can be huge).
      var open = (-missingSingles + units - 1) ~/ units;
      if (open > gone) open = gone;
      missing[pkg.id] = gone - open;
      missingSingles += open * units;
    }

    final soldPackages = <String, int>{
      for (final e in missing.entries)
        if (e.value > 0) e.key: e.value,
    };
    final soldSingles = missingSingles > 0 ? missingSingles : 0;
    var explained = soldSingles;
    for (final pkg in pkgs) {
      explained += (soldPackages[pkg.id] ?? 0) * pkg.unitsPerPackage;
    }
    final lines = explained == gap
        ? soldLines(product, packages: soldPackages, singles: soldSingles)
        : [line(product, sheetSinglePackage, gap)];
    return SheetOutcome(lines: lines, stockAfter: counted);
  }
}

/// One product line of a day's sales, merged across receipts.
class DaySalesLine {
  DaySalesLine({required this.name, required this.price});

  final String name;
  final double price;
  int quantity = 0;
  double amount = 0;
  double? profit = 0;
}

/// Everything sold on one day, merged into one receipt.
class DaySales {
  DaySales._(this.day, this.lines, this.receipts);

  /// Start of the day.
  final DateTime day;
  final List<DaySalesLine> lines;

  /// Sales that day.
  final int receipts;

  double get total => lines.fold(0.0, (sum, l) => sum + l.amount);

  /// Null when a line has no cost price.
  double? get profit {
    var total = 0.0;
    for (final line in lines) {
      final p = line.profit;
      if (p == null) return null;
      total += p;
    }
    return total;
  }

  bool get isEmpty => lines.isEmpty;

  /// The sales of [sales] made on [day], each product and package (at
  /// one price) on one line, biggest amount first.
  static DaySales of(Iterable<Sale> sales, DateTime day) {
    final range = DayRange.day(day);
    final byKey = <String, DaySalesLine>{};
    var receipts = 0;
    for (final sale in sales) {
      if (!range.contains(sale.createdAt)) continue;
      receipts++;
      for (final item in sale.items) {
        if (item.quantity == 0) continue;
        final price = item.price - (item.discount ?? 0);
        final key = '${item.productId}|${item.packageId ?? ''}|$price';
        final line = byKey.putIfAbsent(
          key,
          () => DaySalesLine(name: item.productName, price: price),
        );
        line.quantity += item.quantity;
        line.amount += item.subtotal;
        final p = item.profit;
        line.profit =
            p == null || line.profit == null ? null : line.profit! + p;
      }
    }
    final lines = byKey.values.toList()
      ..sort((a, b) {
        final byAmount = b.amount.compareTo(a.amount);
        return byAmount != 0 ? byAmount : a.name.compareTo(b.name);
      });
    return DaySales._(range.start, lines, receipts);
  }

  /// The day as a receipt: shop, date, each line, the total. Never profit
  /// (receipts are shown and shared).
  ReceiptDocument document(
    ReceiptSettings settings, {
    MoneyFormat? money,
    String? fallbackShopName,
  }) {
    final fmt = money ?? MoneyFormat.current;
    final header = <ReceiptLine>[];
    final name = settings.headerName(fallbackShopName);
    if (name.isNotEmpty) header.add(ReceiptTitle(name));
    header
      ..add(const ReceiptCentered('DAY SALES', bold: true))
      ..add(ReceiptMeta(
        DateFormat('EEE d MMM y').format(day),
        '$receipts receipt${receipts == 1 ? '' : 's'}',
      ));
    final items = <ReceiptItemLine>[
      for (final (i, line) in lines.indexed)
        ReceiptItemLine(
          index: i,
          name: '${i + 1}. ${line.name}',
          detail: line.quantity == 1
              ? null
              : '${line.quantity} x ${fmt.format(line.price)}',
          amount: fmt.format(line.amount),
        ),
    ];
    final footer = <ReceiptLine>[
      ReceiptPair('TOTAL', fmt.format(total), emphasis: ReceiptEmphasis.total),
    ];
    return ReceiptDocument(header: header, items: items, footer: footer);
  }
}
