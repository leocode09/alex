import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/customer.dart';
import '../models/sale.dart';
import '../models/sync_data.dart';
import '../repositories/sale_repository.dart';
import 'customer_provider.dart';
import 'sync_events_provider.dart';

// Repository provider
final saleRepositoryProvider = Provider<SaleRepository>((ref) {
  return SaleRepository();
});

// State provider to track which receipt is being edited
final editingReceiptProvider = StateProvider<Sale?>((ref) => null);

// All sales provider — the single source of truth for the sale ledger.
// Report figures derive from it (see ReportMetrics). The repository
// keeps the decoded ledger in memory, so a reload is a cheap copy.
final salesProvider = FutureProvider<List<Sale>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.sales));
  final repository = ref.watch(saleRepositoryProvider);
  return repository.getAllSales();
});

/// Aggregate snapshot for the customer management dashboard. One per
/// `Customer`, with derived totals computed from the global sale list.
class CustomerSummary {
  final Customer customer;
  final double amountDue;
  final int unpaidCount;
  final DateTime? lastSaleAt;

  const CustomerSummary({
    required this.customer,
    required this.amountDue,
    required this.unpaidCount,
    required this.lastSaleAt,
  });
}

/// Sales bucketed by customer id in a single pass over the ledger. Shared by
/// the per-customer providers below so none of them rescans the full list
/// once per customer.
final _salesByCustomerProvider =
    FutureProvider<Map<String, List<Sale>>>((ref) async {
  final sales = await ref.watch(salesProvider.future);
  final Map<String, List<Sale>> byCustomer = {};
  for (final sale in sales) {
    final customerId = sale.customerId;
    if (customerId == null) continue;
    (byCustomer[customerId] ??= []).add(sale);
  }
  return byCustomer;
});

/// Every sale of [customerId], newest first.
final customerSalesProvider =
    FutureProvider.family<List<Sale>, String>((ref, customerId) async {
  final salesByCustomer = await ref.watch(_salesByCustomerProvider.future);
  return [...?salesByCustomer[customerId]]
    ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
});

/// Sales (oldest first) where the customer still owes money.
final customerUnpaidSalesProvider =
    FutureProvider.family<List<Sale>, String>((ref, customerId) async {
  final salesByCustomer = await ref.watch(_salesByCustomerProvider.future);
  final unpaid = (salesByCustomer[customerId] ?? const <Sale>[])
      .where((s) => s.amountDue > 0.000001)
      .toList()
    ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  return unpaid;
});

/// Total amount currently owed by [customerId] across every sale on file.
final customerAmountDueProvider =
    FutureProvider.family<double, String>((ref, customerId) async {
  final salesByCustomer = await ref.watch(_salesByCustomerProvider.future);
  return (salesByCustomer[customerId] ?? const <Sale>[])
      .fold<double>(0.0, (sum, s) => sum + s.amountDue);
});

/// Per-customer summary (joined with the sale ledger). Drives the
/// management dashboard and the sortable customer list.
final customerSummariesProvider =
    FutureProvider<List<CustomerSummary>>((ref) async {
  final customers = await ref.watch(customersProvider.future);
  final salesByCustomer = await ref.watch(_salesByCustomerProvider.future);
  return customers.map((c) {
    final theirs = salesByCustomer[c.id] ?? const <Sale>[];
    double due = 0;
    int unpaid = 0;
    DateTime? last;
    for (final s in theirs) {
      due += s.amountDue;
      if (s.amountDue > 0.000001) unpaid++;
      if (last == null || s.createdAt.isAfter(last)) last = s.createdAt;
    }
    return CustomerSummary(
      customer: c,
      amountDue: due,
      unpaidCount: unpaid,
      lastSaleAt: last,
    );
  }).toList();
});

/// Sum of every customer's outstanding balance.
final totalAmountDueProvider = FutureProvider<double>((ref) async {
  final summaries = await ref.watch(customerSummariesProvider.future);
  return summaries.fold<double>(0.0, (sum, s) => sum + s.amountDue);
});

/// Sum of every customer's available store credit.
final totalCreditOutstandingProvider = FutureProvider<double>((ref) async {
  final customers = await ref.watch(customersProvider.future);
  return customers.fold<double>(0.0, (sum, c) => sum + c.creditBalance);
});

/// Sum of bonuses earned across all customers.
final totalBonusEarnedProvider = FutureProvider<double>((ref) async {
  final customers = await ref.watch(customersProvider.future);
  return customers.fold<double>(0.0, (sum, c) => sum + c.totalBonusEarned);
});
