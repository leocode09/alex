import '../models/customer_payment_entry.dart';
import '../models/product.dart';
import '../models/sale.dart';
import 'customer_ledger.dart';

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
  int units = 0;
  double revenue = 0.0;
  double profit = 0.0;
}

/// Totals for the Sales tab.
///
/// * [recordedSales]: Σ sale totals (what was billed, after credit).
/// * [netSales]: Σ line subtotals (after line discounts) — the base for
///   profit and margin.
/// * [collected] / [outstanding]: paid now vs still due (Pay Later).
/// * [cogs] uses the cost captured on each line at sale time
///   ([SaleItem.costPrice]); lines sold before costs were captured fall
///   back to today's product cost and are counted in [estimatedCostItems].
class SalesMetrics {
  const SalesMetrics({
    required this.recordedSales,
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
  });

  final double recordedSales;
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
    var discounts = 0.0;
    var net = 0.0;
    var collected = 0.0;
    var outstanding = 0.0;
    var cogs = 0.0;
    var itemsSold = 0;
    var costed = 0;
    var estimated = 0;
    var missing = 0;
    final payments = <String, PaymentMetrics>{};

    for (final sale in sales) {
      recorded += sale.total;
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
      discounts: discounts,
      netSales: net,
      collected: collected,
      outstanding: outstanding,
      orders: sales.length,
      itemsSold: itemsSold,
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
  /// repaid later).
  static CollectedMetrics collected({
    required Iterable<Sale> sales,
    required Iterable<CustomerPaymentEntry> payments,
    required DateTime start,
    required DateTime end,
  }) {
    final paymentList = payments.toList();
    final allocations = PaymentLedger.allocationsBySale(paymentList);
    var upFront = 0.0;
    for (final sale in sales) {
      if (sale.createdAt.isBefore(start) || !sale.createdAt.isBefore(end)) {
        continue;
      }
      upFront += PaymentLedger.upFrontPaid(
          sale, allocations[sale.id] ?? const <PaymentAllocation>[]);
    }
    final seen = <String>{};
    var count = 0;
    for (final p in paymentList) {
      if (!seen.add(p.id)) continue;
      if (p.createdAt.isBefore(start) || !p.createdAt.isBefore(end)) continue;
      count++;
    }
    return CollectedMetrics(
      upFront: upFront,
      repaid: PaymentLedger.collectedBetween(
          {for (final p in paymentList) p.id: p}.values, start, end),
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
}
