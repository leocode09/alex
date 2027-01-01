import 'package:flutter/material.dart' show DateTimeRange;

import '../models/inventory_movement.dart';
import '../models/product.dart';
import '../models/sale.dart';
import '../utils/search_match.dart';
import 'report_period.dart';

/// Case-insensitive "contains" over [haystacks]; an empty [query] matches.
bool reportQueryMatches(String query, Iterable<String?> haystacks) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  for (final h in haystacks) {
    if (h != null && h.toLowerCase().contains(q)) return true;
  }
  return false;
}

/// The Sales / Invoices chips and search over a period's sales.
///
/// A category chip keeps the invoices that contain at least one line of
/// that category; [itemFilter] then limits line-level figures (units, net
/// sales, cost, top products) to those lines.
class SaleFilter {
  const SaleFilter({this.payment, this.category, this.query = ''});

  final String? payment;
  final String? category;
  final String query;

  static const String unknownPayment = 'Unknown';
  static const String uncategorized = 'Uncategorized';

  static String paymentOf(Sale sale) =>
      sale.paymentMethod.isEmpty ? unknownPayment : sale.paymentMethod;

  static String categoryOf(Product? product) =>
      product?.category ?? uncategorized;

  bool get isEmpty => payment == null && category == null && query.isEmpty;

  /// Line filter for a category chip; null without one.
  bool Function(SaleItem item)? itemFilter(Map<String, Product> productById) {
    final category = this.category;
    if (category == null) return null;
    return (item) => categoryOf(productById[item.productId]) == category;
  }

  /// The sales that pass the chips and the search, in input order.
  List<Sale> apply(List<Sale> sales, Map<String, Product> productById) {
    if (isEmpty) return sales;
    final lineFilter = itemFilter(productById);
    final chosen = sales.where((sale) {
      if (payment != null && paymentOf(sale) != payment) return false;
      if (lineFilter != null && !sale.items.any(lineFilter)) return false;
      return true;
    });
    return searchOrLetters(
      chosen,
      query,
      exact: (sale) => reportQueryMatches(query, [
        sale.id,
        sale.paymentMethod,
        sale.employeeId,
        sale.customerNameSnapshot,
        sale.total.toStringAsFixed(2),
        for (final item in sale.items) ...[item.productName, item.productId],
      ]),
      names: (sale) => [
        sale.customerNameSnapshot,
        for (final item in sale.items) item.productName,
      ],
    );
  }

  /// Chip options: payment methods and categories present in [sales],
  /// sorted, always including the active selections.
  static ({List<String> payments, List<String> categories}) options(
    List<Sale> sales,
    Map<String, Product> productById, {
    String? selectedPayment,
    String? selectedCategory,
  }) {
    final payments = <String>{if (selectedPayment != null) selectedPayment};
    final categories = <String>{
      if (selectedCategory != null) selectedCategory,
    };
    for (final sale in sales) {
      payments.add(paymentOf(sale));
      for (final item in sale.items) {
        categories.add(categoryOf(productById[item.productId]));
      }
    }
    return (
      payments: payments.toList()..sort(),
      categories: categories.toList()..sort(),
    );
  }
}

/// Stock-state chip on the Inventory tab.
enum StockStateFilter { all, low, outOfStock }

/// Inventory chips and search.
class ProductFilter {
  const ProductFilter({
    this.category,
    this.stockState = StockStateFilter.all,
    this.query = '',
  });

  final String? category;
  final StockStateFilter stockState;
  final String query;

  List<Product> apply(List<Product> products) {
    final chosen = products.where((p) {
      if (category != null && SaleFilter.categoryOf(p) != category) {
        return false;
      }
      switch (stockState) {
        case StockStateFilter.all:
          break;
        case StockStateFilter.low:
          if (!StockLevels.isLow(p.stock)) return false;
          break;
        case StockStateFilter.outOfStock:
          if (!StockLevels.isOut(p.stock)) return false;
          break;
      }
      return true;
    });
    return searchOrLetters(
      chosen,
      query,
      exact: (p) => reportQueryMatches(query, [
        p.name,
        p.category,
        p.barcode,
        p.sku,
        p.description,
        p.supplier,
      ]),
      names: (p) => [p.name],
    );
  }
}

/// Variance movements of a period plus whether the capped movement log
/// may be missing older ones.
class VariancesInRange {
  const VariancesInRange(this.movements, {this.truncated = false});

  /// Newest first.
  final List<InventoryMovement> movements;

  /// True when the log is full and [range] starts before its oldest
  /// entry, so variances at the start of the period may be gone.
  final bool truncated;

  static const VariancesInRange empty = VariancesInRange([]);

  /// [log] is the whole movement log, newest first; [cap] its size limit.
  factory VariancesInRange.from(
    List<InventoryMovement> log,
    DateTimeRange range, {
    required int cap,
  }) {
    final inRange = [
      for (final m in log)
        if (m.isVariance && ReportPeriod.contains(range, m.createdAt)) m,
    ];
    final truncated = log.length >= cap &&
        log.isNotEmpty &&
        log.last.createdAt.isAfter(range.start);
    return VariancesInRange(inRange, truncated: truncated);
  }
}

/// The Inventory tab's chips and search over a period's variances.
///
/// The category and stock chips keep the variances of products that pass
/// them (by product id; a variance of a deleted product only shows while
/// neither chip is set). The reason chip and the search apply to the
/// movement itself.
class VarianceFilter {
  const VarianceFilter({
    this.category,
    this.stockState = StockStateFilter.all,
    this.reason,
    this.query = '',
  });

  final String? category;
  final StockStateFilter stockState;
  final String? reason;
  final String query;

  /// [variances] newest first; [products] the whole catalog.
  List<InventoryMovement> apply(
    List<InventoryMovement> variances,
    List<Product> products,
  ) {
    final Set<String>? productIds =
        category == null && stockState == StockStateFilter.all
            ? null
            : {
                for (final p in ProductFilter(
                  category: category,
                  stockState: stockState,
                ).apply(products))
                  p.id,
              };
    return searchOrLetters(
      variances.where((m) =>
          (productIds == null || productIds.contains(m.productId)) &&
          (reason == null || m.reason == reason)),
      query,
      exact: (m) => reportQueryMatches(query, [
        m.productName,
        InventoryMovement.reasonLabel(m.reason),
        m.reason,
      ]),
      names: (m) => [m.productName],
    );
  }

  /// Units moved (absolute deltas) per product, largest first. Keyed by
  /// product id, so a renamed product is one row and two products with the
  /// same name stay two; each row shows the product's current name (the
  /// newest logged name for a deleted product).
  static List<MapEntry<String, int>> topProducts(
    List<InventoryMovement> variances,
    List<Product> products,
  ) {
    final names = {for (final p in products) p.id: p.name};
    final moved = <String, int>{};
    for (final m in variances) {
      moved[m.productId] = (moved[m.productId] ?? 0) + m.delta.abs();
      // Newest first: the first name seen is the latest one.
      names.putIfAbsent(m.productId, () => m.productName);
    }
    return [
      for (final e in moved.entries) MapEntry(names[e.key]!, e.value),
    ]..sort((a, b) => b.value.compareTo(a.value));
  }
}

/// Local sales merged with sales read back from the cloud archive.
class ArchiveMerge {
  const ArchiveMerge(this.sales, this.archivedIds);

  /// Every sale inside the range, local copies winning, in no set order.
  final List<Sale> sales;

  /// Ids (inside the range) that exist only in the cloud archive; such
  /// sales are shown read-only.
  final Set<String> archivedIds;
}

/// Where local sales stop and the cloud archive takes over.
///
/// The local retention service evicts paid, backed-up sales created before
/// `startOfToday - localWindowDays` (and a fresh device only downloads
/// that window), so anything before that [cutoff] may exist only in the
/// cloud. Old unpaid or not-yet-backed-up sales stay on the device, but
/// they never decide whether the archive is read: the cutoff does.
abstract final class ReportArchive {
  /// The instant before which sales may exist only in the cloud: the
  /// latest of the retention formula (`startOfToday - windowDays`, as in
  /// `LocalRetentionService.run`), a fresh device's first-sync floor
  /// (`now - windowDays`; the first pull reaches back at least that far)
  /// and the retention [retentionWatermark] (it never moves backwards, so
  /// sales evicted under a longer window stay cloud-only). Reading too much
  /// from the archive is harmless (local copies win in [merge]); reading
  /// too little would undercount without warning.
  static DateTime cutoff(DateTime now, int windowDays,
      {DateTime? retentionWatermark}) {
    final startOfToday = DateTime(now.year, now.month, now.day);
    var cutoff = startOfToday.subtract(Duration(days: windowDays));
    final firstSyncFloor = now.subtract(Duration(days: windowDays));
    if (firstSyncFloor.isAfter(cutoff)) cutoff = firstSyncFloor;
    if (retentionWatermark != null && retentionWatermark.isAfter(cutoff)) {
      cutoff = retentionWatermark;
    }
    return cutoff;
  }

  /// The part of [range] to read from the archive: `[range.start,
  /// min(range.end, cutoff))`, or null when the range starts at or after
  /// the cutoff (everything is local).
  static DateTimeRange? fetchWindow(DateTimeRange range, DateTime cutoff) {
    if (!range.start.isBefore(cutoff)) return null;
    final end = range.end.isBefore(cutoff) ? range.end : cutoff;
    return DateTimeRange(start: range.start, end: end);
  }

  /// Local and archived sales inside [range], de-duplicated by id with the
  /// local copy winning (it may hold newer repayments or edits).
  static ArchiveMerge merge(
    List<Sale> local,
    List<Sale> archived,
    DateTimeRange range,
  ) {
    final byId = <String, Sale>{};
    for (final s in local) {
      if (ReportPeriod.contains(range, s.createdAt)) byId[s.id] = s;
    }
    final localIds = {for (final s in local) s.id};
    final archivedIds = <String>{};
    for (final s in archived) {
      if (localIds.contains(s.id)) continue;
      if (!ReportPeriod.contains(range, s.createdAt)) continue;
      if (byId.putIfAbsent(s.id, () => s) == s) archivedIds.add(s.id);
    }
    return ArchiveMerge(byId.values.toList(), archivedIds);
  }
}
