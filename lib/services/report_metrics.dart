import 'package:flutter/material.dart' show DateTimeRange;

import '../models/customer_payment_entry.dart';
import '../models/product.dart';
import '../models/sale.dart';
import 'customer_ledger.dart';
import 'report_period.dart';

/// Money taken in during a period (cash basis): what the period's sales
/// collected at checkout plus every repayment recorded in the period,
/// whatever day its receipt was booked.
class CollectedMetrics {
  const CollectedMetrics({
    required this.upFront,
    required this.repaid,
    required this.repayments,
  });

  /// Paid at checkout on sales booked in the period.
  final double upFront;

  /// Collected by repayments recorded in the period (store credit kept
  /// from an overpayment included).
  final double repaid;

  /// Number of repayments recorded in the period.
  final int repayments;

  double get total => upFront + repaid;
}

/// Payment-method line of the sales report.
class PaymentMetrics {
  const PaymentMetrics({required this.total, required this.count});

  final double total;
  final int count;
}

/// One product's sales in a period (keyed by product id, so renamed
/// products stay together and same-named products stay apart).
class ProductPerformance {
  ProductPerformance(this.name);

  /// The newest name the product was sold under.
  String name;
  DateTime _nameAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Base units sold (packages counted as their units).
  int units = 0;
  double revenue = 0.0;
  double profit = 0.0;

  /// Units sold loose (no package, or the "Single" card).
  int singles = 0;

  /// Packages sold, one entry per package kind (by package id), in the
  /// order first seen.
  final Map<String, PackageSold> packages = {};

  /// Packages sold in all (any kind).
  int get packageCount =>
      packages.values.fold<int>(0, (sum, p) => sum + p.count);

  /// "3 Carton (24), 5 singles": what was sold, packages largest first.
  /// Empty when the product sold no packages (only loose units).
  String get breakdown {
    if (packages.isEmpty) return '';
    final kinds = packages.values.toList()
      ..sort((a, b) => b.count.compareTo(a.count));
    return [
      for (final p in kinds) '${p.count} ${p.label}',
      if (singles > 0) '$singles single${singles == 1 ? '' : 's'}',
    ].join(', ');
  }
}

/// One kind of package sold of a product, e.g. 3 x "Carton" of 24.
class PackageSold {
  PackageSold(this.name, this.unitsPerPackage);

  /// The newest name the package was sold under.
  String name;
  final int unitsPerPackage;
  int count = 0;

  /// "Carton (24)".
  String get label => '$name ($unitsPerPackage)';
}

/// Whether [item] was sold as a package (not loose units or the "Single"
/// card).
bool isPackageLine(SaleItem item) =>
    item.packageId != null &&
    item.packageId != productPackageSingleItemId &&
    item.unitsPerPackage != null;

/// Totals for the Sales tab.
///
/// * [grossSales]: Σ line price × quantity, before line discounts.
/// * [netSales]: Σ line subtotals (after line discounts) — the base for
///   profit and margin.
/// * [recordedSales]: Σ sale totals (what was billed: net sales minus
///   store credit redeemed, [creditUsed]).
/// * [collected] / [outstanding]: paid vs still due, so a Pay Later or
///   part-paid sale counts as outstanding until it is repaid
///   (`collected + outstanding == recordedSales`).
/// * [cogs] uses the cost captured on each line at sale time
///   ([SaleItem.costPrice]); lines sold before costs were captured fall
///   back to today's product cost and are counted in [estimatedCostItems].
class SalesMetrics {
  const SalesMetrics({
    required this.recordedSales,
    required this.creditUsed,
    required this.discounts,
    required this.netSales,
    required this.collected,
    required this.outstanding,
    required this.orders,
    required this.itemsSold,
    required this.cogs,
    required this.costedItems,
    required this.estimatedCostItems,
    required this.missingCostItems,
    required this.paymentBreakdown,
    this.packagesSold = 0,
    this.singlesSold = 0,
  });

  /// Packages sold (any kind; each counts once). Their units are also in
  /// [itemsSold].
  final int packagesSold;

  /// Units sold loose (no package, or the "Single" card).
  final int singlesSold;

  final double recordedSales;
  final double creditUsed;
  final double discounts;
  final double netSales;
  final double collected;
  final double outstanding;
  final int orders;
  final int itemsSold;
  final double cogs;
  final int costedItems;
  final int estimatedCostItems;
  final int missingCostItems;
  final Map<String, PaymentMetrics> paymentBreakdown;

  double get grossSales => netSales + discounts;
  double get adjustments => recordedSales - netSales;
  double get avgOrder => orders > 0 ? netSales / orders : 0.0;
  double get grossProfit => netSales - cogs;
  double get grossMargin => netSales > 0 ? grossProfit / netSales : 0.0;
}

/// Pure report maths, shared by the Reports page and its tests.
abstract final class ReportMetrics {
  /// Retail value of one base unit: the unit price, or for products sold
  /// only by package, the cheapest package price per unit.
  static double unitRetail(Product p) {
    if (p.price > 0) return p.price;
    double? best;
    for (final pkg in p.packages) {
      final price = pkg.packagePrice;
      if (price == null || pkg.unitsPerPackage <= 0) continue;
      final perUnit = price / pkg.unitsPerPackage;
      if (best == null || perUnit < best) best = perUnit;
    }
    return best ?? 0.0;
  }

  /// Cost of one base unit: the unit cost, or a package cost per unit;
  /// null when no cost is known.
  static double? unitCost(Product p) {
    if (p.costPrice != null) return p.costPrice;
    for (final pkg in p.packages) {
      final cost = pkg.packageCostPrice;
      if (cost != null && pkg.unitsPerPackage > 0) {
        return cost / pkg.unitsPerPackage;
      }
    }
    return null;
  }

  /// Sales totals. With [itemFilter] (a category chip), only matching
  /// lines count toward units, net sales and cost; sale-level figures
  /// (billed, paid, due, payment methods) still use whole sales.
  static SalesMetrics sales(
    List<Sale> sales, {
    List<Product> products = const [],
    bool Function(SaleItem item)? itemFilter,
  }) {
    final productById = {for (final p in products) p.id: p};
    var recorded = 0.0;
    var credit = 0.0;
    var discounts = 0.0;
    var net = 0.0;
    var collected = 0.0;
    var outstanding = 0.0;
    var cogs = 0.0;
    var itemsSold = 0;
    var packagesSold = 0;
    var singlesSold = 0;
    var costed = 0;
    var estimated = 0;
    var missing = 0;
    final payments = <String, PaymentMetrics>{};

    for (final sale in sales) {
      recorded += sale.total;
      credit += sale.creditApplied;
      collected += sale.amountPaid < sale.total ? sale.amountPaid : sale.total;
      outstanding += sale.amountDue;
      final method =
          sale.paymentMethod.isNotEmpty ? sale.paymentMethod : 'Unknown';
      final prev = payments[method];
      payments[method] = PaymentMetrics(
        total: (prev?.total ?? 0) + sale.total,
        count: (prev?.count ?? 0) + 1,
      );

      for (final item in sale.items) {
        if (itemFilter != null && !itemFilter(item)) continue;
        final units = item.baseUnitsSold;
        net += item.subtotal;
        discounts += (item.discount ?? 0) * item.quantity;
        itemsSold += units;
        if (isPackageLine(item)) {
          packagesSold += item.quantity;
        } else {
          singlesSold += units;
        }
        final captured = item.costPrice;
        if (captured != null) {
          cogs += captured * units;
          costed += units;
          continue;
        }
        final product = productById[item.productId];
        final fallback = product == null ? null : unitCost(product);
        if (fallback != null) {
          cogs += fallback * units;
          costed += units;
          estimated += units;
        } else {
          missing += units;
        }
      }
    }

    return SalesMetrics(
      recordedSales: recorded,
      creditUsed: credit,
      discounts: discounts,
      netSales: net,
      collected: collected,
      outstanding: outstanding,
      orders: sales.length,
      itemsSold: itemsSold,
      packagesSold: packagesSold,
      singlesSold: singlesSold,
      cogs: cogs,
      costedItems: costed,
      estimatedCostItems: estimated,
      missingCostItems: missing,
      paymentBreakdown: payments,
    );
  }

  /// Money collected in `[start, end)` ([CollectedMetrics]). [sales] may
  /// hold sales outside the window (they are skipped); [payments] are all
  /// known repayments (needed to tell a sale's up-front part from what was
  /// repaid later). A repayment counts the day it is recorded, whatever day
  /// its sale was booked, so Pay Later spend counts the day it is paid.
  /// A payment entry seen twice (same id) counts once.
  static CollectedMetrics collected({
    required Iterable<Sale> sales,
    required Iterable<CustomerPaymentEntry> payments,
    required DateTime start,
    required DateTime end,
  }) {
    final ids = <String>{};
    final paymentList = [
      for (final p in payments)
        if (ids.add(p.id)) p,
    ];
    final allocations = PaymentLedger.allocationsBySale(paymentList);
    var upFront = 0.0;
    for (final sale in sales) {
      if (sale.createdAt.isBefore(start) || !sale.createdAt.isBefore(end)) {
        continue;
      }
      upFront += PaymentLedger.upFrontPaid(
          sale, allocations[sale.id] ?? const <PaymentAllocation>[]);
    }
    var count = 0;
    for (final p in paymentList) {
      if (p.createdAt.isBefore(start) || !p.createdAt.isBefore(end)) continue;
      count++;
    }
    return CollectedMetrics(
      upFront: upFront,
      repaid: PaymentLedger.collectedBetween(paymentList, start, end),
      repayments: count,
    );
  }

  /// Per-product units and revenue, keyed by product id.
  static Map<String, ProductPerformance> productStats(
    List<Sale> sales, {
    bool Function(SaleItem item)? itemFilter,
  }) {
    final stats = <String, ProductPerformance>{};
    for (final sale in sales) {
      for (final item in sale.items) {
        if (itemFilter != null && !itemFilter(item)) continue;
        final entry = stats.putIfAbsent(
          item.productId,
          () => ProductPerformance(item.productName),
        );
        if (!sale.createdAt.isBefore(entry._nameAt)) {
          entry.name = item.productName;
          entry._nameAt = sale.createdAt;
        }
        entry.units += item.baseUnitsSold;
        entry.revenue += item.subtotal;
        entry.profit += item.profit ?? 0;
        if (isPackageLine(item)) {
          final kind = entry.packages.putIfAbsent(
            '${item.packageId}|${item.unitsPerPackage}',
            () => PackageSold(
              item.packageName ?? 'Package',
              item.unitsPerPackage!,
            ),
          );
          if (item.packageName != null &&
              !sale.createdAt.isBefore(entry._nameAt)) {
            kind.name = item.packageName!;
          }
          kind.count += item.quantity;
        } else {
          entry.singles += item.baseUnitsSold;
        }
      }
    }
    return stats;
  }

  /// Retail and cost value of the stock on hand. Negative stock counts as
  /// zero. [missingCostUnits] are units with no known cost.
  static ({double retail, double cost, int costedUnits, int missingCostUnits})
      stockValue(List<Product> products) {
    var retail = 0.0;
    var cost = 0.0;
    var costed = 0;
    var missing = 0;
    for (final p in products) {
      final units = p.stock < 0 ? 0 : p.stock;
      retail += unitRetail(p) * units;
      final c = unitCost(p);
      if (c != null) {
        cost += c * units;
        costed += units;
      } else {
        missing += units;
      }
    }
    return (
      retail: retail,
      cost: cost,
      costedUnits: costed,
      missingCostUnits: missing,
    );
  }

  /// Net sales of one sale (Σ line subtotals), limited to the lines that
  /// pass [itemFilter] when given.
  static double saleNet(Sale sale, {bool Function(SaleItem item)? itemFilter}) {
    var net = 0.0;
    for (final item in sale.items) {
      if (itemFilter != null && !itemFilter(item)) continue;
      net += item.subtotal;
    }
    return net;
  }

  /// Orders and net sales per employee id.
  static Map<String, ({int orders, double netSales})> staff(List<Sale> sales) {
    final stats = <String, ({int orders, double netSales})>{};
    for (final sale in sales) {
      final prev = stats[sale.employeeId];
      stats[sale.employeeId] = (
        orders: (prev?.orders ?? 0) + 1,
        netSales: (prev?.netSales ?? 0) + saleNet(sale),
      );
    }
    return stats;
  }

  /// Ranges up to this many days are charted per day; longer ones per
  /// month.
  static const int maxDailyBuckets = 62;

  /// Net sales over [range] (half-open) in time buckets: hours when the
  /// range spans at most a day (a custom 22:00–02:00 range gives four
  /// hours across midnight), days up to [maxDailyBuckets], otherwise
  /// calendar months (spanning years when needed). Each sale is placed in
  /// one pass; sales outside [range] are ignored.
  static RevenueSeries revenueSeries(
    List<Sale> sales,
    DateTimeRange range, {
    bool Function(SaleItem item)? itemFilter,
  }) {
    final start = range.start;
    final end = range.end.isAfter(start)
        ? range.end
        : start.add(const Duration(microseconds: 1));
    final last = end.subtract(const Duration(microseconds: 1));
    final starts = <DateTime>[];
    void addBucket(DateTime b) {
      if (starts.isEmpty || b.isAfter(starts.last)) starts.add(b);
    }

    RevenueBucket unit;
    final dayAfterStart = DateTime(
        start.year, start.month, start.day + 1, start.hour, start.minute);
    if (!end.isAfter(dayAfterStart)) {
      unit = RevenueBucket.hour;
      for (var i = 0;; i++) {
        final b = DateTime(start.year, start.month, start.day, start.hour + i);
        if (!b.isBefore(end)) break;
        addBucket(b);
      }
    } else {
      final firstDay = DateTime(start.year, start.month, start.day);
      final lastDay = DateTime(last.year, last.month, last.day);
      final days = <DateTime>[];
      for (var i = 0; days.length <= maxDailyBuckets; i++) {
        final d = DateTime(firstDay.year, firstDay.month, firstDay.day + i);
        if (d.isAfter(lastDay)) break;
        days.add(d);
      }
      if (days.length <= maxDailyBuckets) {
        unit = RevenueBucket.day;
        days.forEach(addBucket);
      } else {
        unit = RevenueBucket.month;
        for (var i = 0;; i++) {
          final m = DateTime(start.year, start.month + i, 1);
          if (m.isAfter(last)) break;
          addBucket(m);
        }
      }
    }

    final values = List<double>.filled(starts.length, 0.0);
    for (final sale in sales) {
      final t = sale.createdAt;
      if (!ReportPeriod.contains(DateTimeRange(start: start, end: end), t)) {
        continue;
      }
      // Last bucket starting at or before t.
      var lo = 0;
      var hi = starts.length;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (starts[mid].isAfter(t)) {
          hi = mid;
        } else {
          lo = mid + 1;
        }
      }
      final index = lo - 1 < 0 ? 0 : lo - 1;
      values[index] += saleNet(sale, itemFilter: itemFilter);
    }
    return RevenueSeries(unit, starts, values);
  }
}

/// Bucket size of a [RevenueSeries].
enum RevenueBucket { hour, day, month }

/// Net sales per time bucket; [starts] and [values] have the same length.
class RevenueSeries {
  const RevenueSeries(this.unit, this.starts, this.values);

  final RevenueBucket unit;

  /// Start of each bucket, ascending.
  final List<DateTime> starts;
  final List<double> values;

  bool get isEmpty => starts.isEmpty;
  double get maxValue => values.fold<double>(0.0, (m, v) => v > m ? v : m);
}
