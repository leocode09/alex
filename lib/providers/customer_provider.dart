import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/customer.dart';
import '../models/customer_credit_entry.dart';
import '../models/customer_payment_entry.dart';
import '../models/sync_data.dart';
import '../repositories/customer_credit_repository.dart';
import '../repositories/customer_payment_repository.dart';
import '../repositories/customer_repository.dart';
import '../services/customer_ledger.dart';
import 'sale_provider.dart';
import 'sync_events_provider.dart';

final customerRepositoryProvider = Provider<CustomerRepository>((ref) {
  return CustomerRepository();
});

final customerCreditRepositoryProvider =
    Provider<CustomerCreditRepository>((ref) {
  return CustomerCreditRepository();
});

final customerPaymentRepositoryProvider =
    Provider<CustomerPaymentRepository>((ref) {
  return CustomerPaymentRepository();
});

/// Every credit ledger line (newest first). The one read of the ledger;
/// the per-customer views below derive from it.
final creditEntriesProvider =
    FutureProvider<List<CustomerCreditEntry>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.customerCreditEntries));
  return ref.watch(customerCreditRepositoryProvider).getAll();
});

/// Credit balance, bonus earned and credit redeemed per customer id,
/// derived from the ledger once per ledger or payment change (never per
/// build). The payments cap repaid money kept as credit at what was repaid
/// ([CustomerLedger.statsOf]).
final customerLedgerStatsProvider =
    FutureProvider<Map<String, CustomerLedgerStats>>((ref) async {
  final entries = await ref.watch(creditEntriesProvider.future);
  final payments = await ref.watch(customerPaymentsProvider.future);
  return CustomerLedger.statsByCustomer(
    entries,
    repaidBySale:
        PaymentLedger.repaidBySale(PaymentLedger.allocationsBySale(payments)),
  );
});

/// Purchase count and spend per customer over the locally kept sales.
final _localSpendProvider =
    FutureProvider<Map<String, ({int count, double spent})>>((ref) async {
  final sales = await ref.watch(salesProvider.future);
  return CustomerLedger.spendByCustomer(sales);
});

/// Every customer (sorted by name) as shown in the app: credit figures from
/// the ledger, totals floored by the local sales
/// ([CustomerLedger.withDerived]). The stored counters are only a copy
/// for older app versions.
final customersProvider = FutureProvider<List<Customer>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.customers));
  final raw = await ref.watch(customerRepositoryProvider).getAllCustomers();
  final stats = await ref.watch(customerLedgerStatsProvider.future);
  final spend = await ref.watch(_localSpendProvider.future);
  return [
    for (final c in raw)
      CustomerLedger.withDerived(
        c,
        stats: stats[c.id],
        localSpend: spend[c.id],
      ),
  ];
});

final customerByIdProvider =
    FutureProvider.family<Customer?, String>((ref, id) async {
  final customers = await ref.watch(customersProvider.future);
  for (final c in customers) {
    if (c.id == id) return c;
  }
  return null;
});

/// The ledger lines of [id] worth showing (newest first). Zero-amount lines
/// (a deleted receipt that used no credit only marks the sale reversed)
/// are left out.
final creditEntriesForCustomerProvider =
    FutureProvider.family<List<CustomerCreditEntry>, String>(
  (ref, id) async {
    final entries = await ref.watch(creditEntriesProvider.future);
    return entries
        .where((e) => e.customerId == id && e.amount.abs() > 0.000001)
        .toList();
  },
);

/// Every recorded repayment (newest first).
final customerPaymentsProvider =
    FutureProvider<List<CustomerPaymentEntry>>((ref) async {
  ref.watch(syncChangesProvider(SyncCollections.customerPayments));
  return ref.watch(customerPaymentRepositoryProvider).getAll();
});

/// Repayments of [customerId] (newest first).
final paymentsForCustomerProvider =
    FutureProvider.family<List<CustomerPaymentEntry>, String>(
  (ref, id) async {
    final entries = await ref.watch(customerPaymentsProvider.future);
    return entries.where((e) => e.customerId == id).toList();
  },
);
