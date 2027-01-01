import 'dart:async';

import 'package:flutter/material.dart' show AppLifecycleListener, DateTimeRange;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/expense.dart';
import '../../../models/inventory_movement.dart';
import '../../../models/product.dart';
import '../../../models/sale.dart';
import '../../../providers/customer_provider.dart';
import '../../../providers/expense_provider.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../repositories/sale_repository.dart';
import '../../../services/cloud/cloud_history_service.dart';
import '../../../services/report_metrics.dart';
import '../../../services/report_period.dart';
import '../../../services/report_query.dart';
import '../../../services/retention/local_retention_service.dart';
import '../../../utils/search_match.dart';

// ---------------------------------------------------------------------------
// Page state: period, search and chips (one object, lives while the Reports
// page watches it).
// ---------------------------------------------------------------------------

class ReportFilters {
  const ReportFilters({
    this.period = ReportPeriod.today,
    this.customRange,
    this.query = '',
    this.salesPayment,
    this.salesCategory,
    this.invCategory,
    this.invStockState = StockStateFilter.all,
    this.invVarianceReason,
    this.invoicesUnpaidOnly = false,
  });

  final ReportPeriod period;
  final DateTimeRange? customRange;
  final String query;
  final String? salesPayment;
  final String? salesCategory;
  final String? invCategory;
  final StockStateFilter invStockState;
  final String? invVarianceReason;
  final bool invoicesUnpaidOnly;

  SaleFilter get saleFilter =>
      SaleFilter(payment: salesPayment, category: salesCategory, query: query);

  ProductFilter get productFilter => ProductFilter(
        category: invCategory,
        stockState: invStockState,
        query: query,
      );

  bool get hasSalesChips => salesPayment != null || salesCategory != null;
  bool get hasInventoryChips =>
      invCategory != null ||
      invStockState != StockStateFilter.all ||
      invVarianceReason != null;

  static const Object _keep = Object();

  ReportFilters copyWith({
    ReportPeriod? period,
    Object? customRange = _keep,
    String? query,
    Object? salesPayment = _keep,
    Object? salesCategory = _keep,
    Object? invCategory = _keep,
    StockStateFilter? invStockState,
    Object? invVarianceReason = _keep,
    bool? invoicesUnpaidOnly,
  }) {
    return ReportFilters(
      period: period ?? this.period,
      customRange: identical(customRange, _keep)
          ? this.customRange
          : customRange as DateTimeRange?,
      query: query ?? this.query,
      salesPayment: identical(salesPayment, _keep)
          ? this.salesPayment
          : salesPayment as String?,
      salesCategory: identical(salesCategory, _keep)
          ? this.salesCategory
          : salesCategory as String?,
      invCategory: identical(invCategory, _keep)
          ? this.invCategory
          : invCategory as String?,
      invStockState: invStockState ?? this.invStockState,
      invVarianceReason: identical(invVarianceReason, _keep)
          ? this.invVarianceReason
          : invVarianceReason as String?,
      invoicesUnpaidOnly: invoicesUnpaidOnly ?? this.invoicesUnpaidOnly,
    );
  }
}

class ReportFiltersNotifier extends AutoDisposeNotifier<ReportFilters> {
  @override
  ReportFilters build() => const ReportFilters();

  void update(ReportFilters Function(ReportFilters f) change) {
    state = change(state);
  }
}

final reportFiltersProvider =
    NotifierProvider.autoDispose<ReportFiltersNotifier, ReportFilters>(
        ReportFiltersNotifier.new);

/// The active period's half-open range, recomputed only when the period
/// changes.
final reportRangeProvider = Provider.autoDispose<DateTimeRange>((ref) {
  ref.watch(reportDayProvider);
  final (period, custom) =
      ref.watch(reportFiltersProvider.select((f) => (f.period, f.customRange)));
  return period.range(DateTime.now(), custom: custom);
});

/// The start of today. Rebuilds at midnight and when the app resumes on
/// another day, so "Today" and the archive cutoff never go stale while
/// Reports stays open.
final reportDayProvider = Provider.autoDispose<DateTime>((ref) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final nextMidnight = DateTime(now.year, now.month, now.day + 1);
  final timer = Timer(nextMidnight.difference(now), ref.invalidateSelf);
  final lifecycle = AppLifecycleListener(onResume: () {
    final n = DateTime.now();
    if (DateTime(n.year, n.month, n.day) != today) ref.invalidateSelf();
  });
  ref.onDispose(() {
    timer.cancel();
    lifecycle.dispose();
  });
  return today;
});

// ---------------------------------------------------------------------------
// Cloud archive (sales evicted from this device).
// ---------------------------------------------------------------------------

/// Access to the cloud archive and the local retention window; overridden
/// in tests.
class ArchivedSalesSource {
  const ArchivedSalesSource();

  Future<bool> isAvailable() => CloudHistoryService.instance.isAvailable();

  Future<int> localWindowDays() =>
      LocalRetentionService.instance.localWindowDays();

  /// Newest createdAt the retention service has evicted up to, if any.
  Future<DateTime?> retentionWatermark() =>
      SaleRepository().getRetentionWatermark();

  /// Sales with `createdAt` in `[start, endInclusive]`, newest first,
  /// capped by the service.
  Future<CloudHistoryResult> fetch(DateTime start, DateTime endInclusive) =>
      CloudHistoryService.instance.fetchHistory(start, endInclusive);

  DateTime now() => DateTime.now();
}

final archivedSalesSourceProvider =
    Provider<ArchivedSalesSource>((ref) => const ArchivedSalesSource());

/// Archived sales for one report range.
class ArchivedSales {
  const ArchivedSales({
    this.window,
    this.sales = const [],
    this.hasOlder = false,
    this.loadingOlder = false,
  });

  static const ArchivedSales none = ArchivedSales();

  /// The part of the range read from the cloud (null: nothing to read).
  final DateTimeRange? window;

  /// Newest first.
  final List<Sale> sales;

  /// More archived sales exist before the oldest loaded one.
  final bool hasOlder;
  final bool loadingOlder;

  DateTime? get oldestLoaded => sales.isEmpty ? null : sales.last.createdAt;
}

/// Reads `[range.start, min(range.end, cutoff))` from the cloud archive,
/// newest first in capped pages (so the loaded sales always join up with
/// the local ones), with [loadOlder] fetching the next older page.
class ArchivedSalesNotifier
    extends AutoDisposeFamilyAsyncNotifier<ArchivedSales, DateTimeRange> {
  @override
  Future<ArchivedSales> build(DateTimeRange range) async {
    final source = ref.watch(archivedSalesSourceProvider);
    ref.watch(reportDayProvider);
    if (!await source.isAvailable()) return ArchivedSales.none;
    final days = await source.localWindowDays();
    final cutoff = ReportArchive.cutoff(source.now(), days,
        retentionWatermark: await source.retentionWatermark());
    final window = ReportArchive.fetchWindow(range, cutoff);
    if (window == null) return ArchivedSales.none;
    final result = await source.fetch(
      window.start,
      window.end.subtract(const Duration(milliseconds: 1)),
    );
    return ArchivedSales(
      window: window,
      sales: result.sales,
      hasOlder: result.truncated,
    );
  }

  Future<void> loadOlder() async {
    final current = state.valueOrNull;
    final window = current?.window;
    final oldest = current?.oldestLoaded;
    if (current == null ||
        window == null ||
        oldest == null ||
        !current.hasOlder ||
        current.loadingOlder) {
      return;
    }
    state = AsyncData(ArchivedSales(
      window: window,
      sales: current.sales,
      hasOlder: true,
      loadingOlder: true,
    ));
    final source = ref.read(archivedSalesSourceProvider);
    // Inclusive of the oldest instant so sales sharing it are not skipped;
    // duplicates are dropped by id.
    final result = await source.fetch(window.start, oldest);
    final known = {for (final s in current.sales) s.id};
    final fresh = [
      for (final s in result.sales)
        if (!known.contains(s.id)) s,
    ];
    state = AsyncData(ArchivedSales(
      window: window,
      sales: [...current.sales, ...fresh],
      hasOlder: result.truncated && fresh.isNotEmpty,
    ));
  }
}

final archivedSalesProvider = AsyncNotifierProvider.autoDispose
    .family<ArchivedSalesNotifier, ArchivedSales, DateTimeRange>(
        ArchivedSalesNotifier.new);

// ---------------------------------------------------------------------------
// The period's sales (local + archive), and per-tab derived reports. Each tab
// watches only its own provider, so only the visible tab computes.
// ---------------------------------------------------------------------------

class ReportSales {
  const ReportSales({
    required this.range,
    required this.sales,
    required this.archivedIds,
  });

  final DateTimeRange range;

  /// Every sale in the period (local wins over archive), newest first.
  final List<Sale> sales;

  /// Sales in [sales] that exist only in the cloud archive (read-only).
  final Set<String> archivedIds;
}

final reportSalesProvider =
    FutureProvider.autoDispose<ReportSales>((ref) async {
  final range = ref.watch(reportRangeProvider);
  final local = await ref.watch(salesProvider.future);
  // Never wait for the network: archived sales join in when they land.
  final archived =
      ref.watch(archivedSalesProvider(range)).valueOrNull ?? ArchivedSales.none;
  final merged = ReportArchive.merge(local, archived.sales, range);
  final sales = merged.sales
    ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  return ReportSales(
    range: range,
    sales: sales,
    archivedIds: merged.archivedIds,
  );
});

Map<String, Product> _byId(List<Product> products) =>
    {for (final p in products) p.id: p};

final _productsByIdProvider =
    Provider.autoDispose<AsyncValue<Map<String, Product>>>((ref) {
  return ref.watch(productsProvider).whenData(_byId);
});

/// Sales and invoice chip options for the period.
final salesChipOptionsProvider =
    Provider.autoDispose<({List<String> payments, List<String> categories})>(
        (ref) {
  final sales = ref.watch(reportSalesProvider).valueOrNull?.sales ?? const [];
  final byId = ref.watch(_productsByIdProvider).valueOrNull ?? const {};
  final (payment, category) = ref.watch(
      reportFiltersProvider.select((f) => (f.salesPayment, f.salesCategory)));
  return SaleFilter.options(sales, byId,
      selectedPayment: payment, selectedCategory: category);
});

/// Inventory chip options: product categories and the period's variance
/// reasons.
final inventoryChipOptionsProvider =
    Provider.autoDispose<({List<String> categories, List<String> reasons})>(
        (ref) {
  final products = ref.watch(productsProvider).valueOrNull ?? const [];
  final range = ref.watch(reportRangeProvider);
  final variances =
      ref.watch(inventoryVariancesInRangeProvider(range)).valueOrNull;
  final selected = ref.watch(reportFiltersProvider
      .select((f) => (f.invCategory, f.invVarianceReason)));
  final categories = <String>{
    if (selected.$1 != null) selected.$1!,
    for (final p in products) SaleFilter.categoryOf(p),
  };
  final reasons = <String>{
    if (selected.$2 != null) selected.$2!,
    for (final m in variances?.movements ?? const []) m.reason,
  };
  return (
    categories: categories.toList()..sort(),
    reasons: reasons.toList()..sort(),
  );
});

class SalesReport {
  const SalesReport({
    required this.metrics,
    required this.sales,
    required this.series,
    required this.topByRevenue,
    required this.topByUnits,
    required this.payments,
    required this.expenses,
    required this.totalExpenses,
    required this.hasAnyExpense,
    required this.costLoading,
    required this.costError,
    required this.expenseLoading,
    required this.expenseError,
    this.repaid = 0,
    this.repaymentCount = 0,
    this.packagesSold = const [],
  });

  final SalesMetrics metrics;

  /// Every package kind sold in the period, per product, most sold first.
  final List<({ProductPerformance product, PackageSold package})> packagesSold;

  /// Repayments recorded in the period, whatever day their sale was booked
  /// (cash basis; store credit kept from an overpayment included).
  final double repaid;
  final int repaymentCount;
  final List<Sale> sales;
  final RevenueSeries series;
  final List<ProductPerformance> topByRevenue;
  final List<ProductPerformance> topByUnits;
  final List<MapEntry<String, PaymentMetrics>> payments;

  /// The period's expenses matching the search, newest first.
  final List<Expense> expenses;
  final double totalExpenses;
  final bool hasAnyExpense;
  final bool costLoading;
  final bool costError;
  final bool expenseLoading;
  final bool expenseError;

  double get balance => metrics.grossProfit - totalExpenses;
}

final salesReportProvider =
    FutureProvider.autoDispose<SalesReport>((ref) async {
  final period = await ref.watch(reportSalesProvider.future);
  final productsAsync = ref.watch(_productsByIdProvider);
  final expensesAsync = ref.watch(expensesProvider);
  final paymentsAsync = ref.watch(customerPaymentsProvider);
  final (payment, category, query) = ref.watch(reportFiltersProvider
      .select((f) => (f.salesPayment, f.salesCategory, f.query)));
  final saleFilter =
      SaleFilter(payment: payment, category: category, query: query);

  final byId = productsAsync.valueOrNull ?? const <String, Product>{};
  final sales = saleFilter.apply(period.sales, byId);
  final itemFilter = saleFilter.itemFilter(byId);
  final metrics = ReportMetrics.sales(
    sales,
    products: byId.values.toList(),
    itemFilter: itemFilter,
  );
  final stats =
      ReportMetrics.productStats(sales, itemFilter: itemFilter).values;
  final allExpenses = expensesAsync.valueOrNull ?? const <Expense>[];
  final expenses = searchOrLetters(
    allExpenses
        .where((e) => ReportPeriod.contains(period.range, e.createdAt)),
    query,
    exact: (e) => reportQueryMatches(
        query, [e.title, e.note, e.amount.toStringAsFixed(2)]),
    names: (e) => [e.title],
  )..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  final collected = ReportMetrics.collected(
    sales: const [],
    payments: paymentsAsync.valueOrNull ?? const [],
    start: period.range.start,
    end: period.range.end,
  );

  return SalesReport(
    metrics: metrics,
    repaid: collected.repaid,
    repaymentCount: collected.repayments,
    sales: sales,
    series: ReportMetrics.revenueSeries(sales, period.range,
        itemFilter: itemFilter),
    topByRevenue: stats.toList()
      ..sort((a, b) => b.revenue.compareTo(a.revenue)),
    topByUnits: stats.toList()..sort((a, b) => b.units.compareTo(a.units)),
    packagesSold: [
      for (final p in stats)
        for (final pkg in p.packages.values) (product: p, package: pkg),
    ]..sort((a, b) {
        final byCount = b.package.count.compareTo(a.package.count);
        return byCount != 0
            ? byCount
            : a.product.name
                .toLowerCase()
                .compareTo(b.product.name.toLowerCase());
      }),
    payments: metrics.paymentBreakdown.entries.toList()
      ..sort((a, b) => b.value.total.compareTo(a.value.total)),
    expenses: expenses,
    totalExpenses: expenses.fold<double>(0.0, (sum, e) => sum + e.amount),
    hasAnyExpense: allExpenses.isNotEmpty,
    costLoading: !productsAsync.hasValue,
    costError: productsAsync.hasError,
    expenseLoading: !expensesAsync.hasValue,
    expenseError: expensesAsync.hasError,
  );
});

class InvoicesReport {
  const InvoicesReport({
    required this.invoices,
    required this.archivedIds,
    required this.total,
    required this.paid,
    required this.due,
  });

  /// Newest first.
  final List<Sale> invoices;
  final Set<String> archivedIds;
  final double total;
  final double paid;
  final double due;
}

final invoicesReportProvider =
    FutureProvider.autoDispose<InvoicesReport>((ref) async {
  final period = await ref.watch(reportSalesProvider.future);
  final byId =
      ref.watch(_productsByIdProvider).valueOrNull ?? const <String, Product>{};
  final (payment, category, query, unpaidOnly) =
      ref.watch(reportFiltersProvider.select((f) => (
            f.salesPayment,
            f.salesCategory,
            f.query,
            f.invoicesUnpaidOnly,
          )));
  final invoices =
      SaleFilter(payment: payment, category: category, query: query)
          .apply(period.sales, byId)
          .where((s) => !unpaidOnly || !s.isPaidInFull)
          .toList();
  var total = 0.0;
  var paid = 0.0;
  var due = 0.0;
  for (final s in invoices) {
    total += s.total;
    paid += s.amountPaid < s.total ? s.amountPaid : s.total;
    due += s.amountDue;
  }
  return InvoicesReport(
    invoices: invoices,
    archivedIds: period.archivedIds,
    total: total,
    paid: paid,
    due: due,
  );
});

class StaffReport {
  const StaffReport(
      {required this.rows, required this.netSales, required this.orders});

  /// Employee id with orders and net sales, best seller first.
  final List<({String employeeId, int orders, double netSales})> rows;
  final double netSales;
  final int orders;
}

final staffReportProvider =
    FutureProvider.autoDispose<StaffReport>((ref) async {
  final period = await ref.watch(reportSalesProvider.future);
  final query = ref.watch(reportFiltersProvider.select((f) => f.query));
  final sales = searchOrLetters(
    period.sales,
    query,
    exact: (s) => reportQueryMatches(query, [s.employeeId]),
    names: (s) => [s.employeeId],
  );
  final rows = [
    for (final e in ReportMetrics.staff(sales).entries)
      (employeeId: e.key, orders: e.value.orders, netSales: e.value.netSales),
  ]..sort((a, b) => b.netSales.compareTo(a.netSales));
  return StaffReport(
    rows: rows,
    netSales: rows.fold<double>(0.0, (sum, r) => sum + r.netSales),
    orders: sales.length,
  );
});

class InventoryReport {
  const InventoryReport({
    required this.products,
    required this.totalUnits,
    required this.negativeStockItems,
    required this.lowStock,
    required this.outOfStock,
    required this.stockValue,
    required this.categoryUnits,
    required this.topValue,
    required this.variances,
    required this.variancesTruncated,
    required this.topVarianceProducts,
  });

  /// Products matching the chips and search.
  final List<Product> products;

  /// Units on hand; negative stock counts as zero.
  final int totalUnits;

  /// Products whose recorded stock is below zero (a count is due).
  final int negativeStockItems;
  final List<Product> lowStock;
  final List<Product> outOfStock;
  final ({
    double retail,
    double cost,
    int costedUnits,
    int missingCostUnits
  }) stockValue;

  /// Units per category (negative stock as zero), largest first.
  final List<MapEntry<String, int>> categoryUnits;

  /// The five products with the highest retail value on hand.
  final List<({Product product, double value})> topValue;

  /// The period's variances matching the chips and search, newest first.
  final List<InventoryMovement> variances;
  final bool variancesTruncated;

  /// Products by absolute units moved by variances, largest first.
  final List<MapEntry<String, int>> topVarianceProducts;
}

final inventoryReportProvider =
    FutureProvider.autoDispose<InventoryReport>((ref) async {
  final allProducts = await ref.watch(productsProvider.future);
  final range = ref.watch(reportRangeProvider);
  final variancesAsync = ref.watch(inventoryVariancesInRangeProvider(range));
  final (category, stockState, reason, query) =
      ref.watch(reportFiltersProvider.select((f) => (
            f.invCategory,
            f.invStockState,
            f.invVarianceReason,
            f.query,
          )));

  final products = ProductFilter(
    category: category,
    stockState: stockState,
    query: query,
  ).apply(allProducts);

  var totalUnits = 0;
  var negative = 0;
  final categoryUnits = <String, int>{};
  for (final p in products) {
    final units = p.stock < 0 ? 0 : p.stock;
    if (p.stock < 0) negative++;
    totalUnits += units;
    final cat = SaleFilter.categoryOf(p);
    categoryUnits[cat] = (categoryUnits[cat] ?? 0) + units;
  }

  final valued = [
    for (final p in products)
      (
        product: p,
        value: ReportMetrics.unitRetail(p) * (p.stock < 0 ? 0 : p.stock)
      ),
  ]..sort((a, b) => b.value.compareTo(a.value));

  final inRange = variancesAsync.valueOrNull ?? VariancesInRange.empty;
  final variances = VarianceFilter(
    category: category,
    stockState: stockState,
    reason: reason,
    query: query,
  ).apply(inRange.movements, allProducts);

  return InventoryReport(
    products: products,
    totalUnits: totalUnits,
    negativeStockItems: negative,
    lowStock: products.where((p) => StockLevels.isLow(p.stock)).toList()
      ..sort((a, b) => a.stock.compareTo(b.stock)),
    outOfStock: products.where((p) => StockLevels.isOut(p.stock)).toList()
      ..sort((a, b) => a.stock.compareTo(b.stock)),
    stockValue: ReportMetrics.stockValue(products),
    categoryUnits: categoryUnits.entries.where((e) => e.value > 0).toList()
      ..sort((a, b) => b.value.compareTo(a.value)),
    topValue: valued.take(5).toList(),
    variances: variances,
    variancesTruncated: inRange.truncated,
    topVarianceProducts: VarianceFilter.topProducts(variances, allProducts),
  );
});
