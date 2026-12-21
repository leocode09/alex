import 'package:flutter/foundation.dart';

import '../models/customer_payment_entry.dart';
import '../models/sale.dart';
import '../models/sync_data.dart';
import '../repositories/customer_payment_repository.dart';
import '../repositories/product_repository.dart';
import '../repositories/sale_repository.dart';
import '../utils/money_format.dart';
import 'bonus_engine.dart';
import 'customer_ledger.dart';
import 'data_sync_triggers.dart';
import 'receipt_print_service.dart';
import 'sync_event_bus.dart';

/// A sale write that could not be completed. Stock was rolled back (unless
/// [message] says otherwise) and nothing else changed.
class SaleLedgerException implements Exception {
  const SaleLedgerException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Outcome of [SaleLedgerService.commitSale] and
/// [SaleLedgerService.updateSaleItems].
class SaleWriteResult {
  const SaleWriteResult({
    required this.sale,
    this.customerWarning,
    this.repaidKeptAsCredit = 0,
  });

  /// The sale as saved (with its customer snapshots).
  final Sale sale;

  /// Set when the sale was saved but its customer side (credit, bonus,
  /// totals) could not be: the cashier should be told.
  final String? customerWarning;

  /// Repaid money the edited receipt no longer needs, kept as the
  /// customer's store credit.
  final double repaidKeptAsCredit;
}

/// Outcome of [SaleLedgerService.deleteSale].
class SaleDeleteResult {
  const SaleDeleteResult({
    required this.missingProducts,
    this.customerWarning,
    this.repaidKeptAsCredit = 0,
  });

  /// Products of the receipt that no longer exist, so were not restocked.
  final int missingProducts;
  final String? customerWarning;

  /// Money repaid on the deleted receipt, kept as the customer's store
  /// credit.
  final double repaidKeptAsCredit;
}

/// Outcome of [SaleLedgerService.recordRepayment].
class RepaymentOutcome {
  const RepaymentOutcome({
    required this.payment,
    required this.credited,
    required this.bonusGranted,
    this.warning,
  });

  final CustomerPaymentResult payment;

  /// Money beyond what was due that went to store credit.
  final double credited;
  final double bonusGranted;

  /// Set when the payment was recorded but a later step (the overpayment
  /// credit) was not: the cashier is told, and must not record it again.
  final String? warning;
}

/// The one place that writes sales: stock deltas, the package-bucket
/// refit, the sale row, rollback on failure, the customer's ledger
/// ([BonusEngine]) and the sync trigger. The Sales page checkout and the
/// receipt page's edit / delete call this instead of repeating the
/// sequence.
class SaleLedgerService {
  SaleLedgerService({
    ProductRepository? productRepository,
    SaleRepository? saleRepository,
    CustomerPaymentRepository? paymentRepository,
    BonusEngine? bonusEngine,
    void Function(String reason)? syncTrigger,
  })  : _products = productRepository ?? ProductRepository(),
        _sales = saleRepository ?? SaleRepository(),
        _payments = paymentRepository ?? CustomerPaymentRepository(),
        _bonusOverride = bonusEngine,
        _syncTrigger = syncTrigger ??
            ((reason) => DataSyncTriggers.trigger(reason: reason));

  final ProductRepository _products;
  final SaleRepository _sales;
  final CustomerPaymentRepository _payments;
  final BonusEngine? _bonusOverride;
  final void Function(String reason) _syncTrigger;

  BonusEngine get _bonus =>
      _bonusOverride ?? BonusEngine(saleRepository: _sales);

  static const double _epsilon = 0.000001;

  // ======================= STOCK MATHS =======================

  /// Base units per product over [items].
  static Map<String, int> baseUnitsByProduct(Iterable<SaleItem> items) {
    final quantities = <String, int>{};
    for (final item in items) {
      quantities[item.productId] =
          (quantities[item.productId] ?? 0) + item.baseUnitsSold;
    }
    return quantities;
  }

  /// Stock change per product when a receipt goes from [oldItems] to
  /// [newItems] (positive = back into stock). Zero changes are left out.
  static Map<String, int> stockDeltas({
    required Iterable<SaleItem> oldItems,
    required Iterable<SaleItem> newItems,
  }) {
    final before = baseUnitsByProduct(oldItems);
    final after = baseUnitsByProduct(newItems);
    final deltas = <String, int>{};
    for (final id in {...before.keys, ...after.keys}) {
      final delta = (before[id] ?? 0) - (after[id] ?? 0);
      if (delta != 0) deltas[id] = delta;
    }
    return deltas;
  }

  static Map<String, int> _inverted(Map<String, int> deltas) =>
      {for (final e in deltas.entries) e.key: -e.value};

  // ======================= COMMIT =======================

  /// Books a new [sale]: deducts its stock, saves it, then applies the
  /// customer side (credit spent, bonus, totals) and stamps the snapshots
  /// on the row. The applied credit is checked against the customer's
  /// current ledger balance first (another phone may have spent it).
  /// Throws [SaleLedgerException] when nothing was booked.
  Future<SaleWriteResult> commitSale(Sale sale) async {
    final customerId = sale.customerId;
    if (sale.creditApplied > _epsilon) {
      final available =
          customerId == null ? 0.0 : await _bonus.availableCredit(customerId);
      if (sale.creditApplied > available + _epsilon) {
        throw SaleLedgerException(
          'Only ${formatMoney(available)} store credit is available now.',
        );
      }
    }

    // The credit spent is recorded before anything else, whether or not
    // the customer record is on this phone: a sale saved with credit but
    // no redeem line would let the credit be spent again, and a later
    // edit or delete would hand back credit that was never taken.
    final spendsCredit = customerId != null && sale.creditApplied > _epsilon;
    if (spendsCredit) {
      try {
        await _withRetry(() => _bonus.recordCreditSpent(sale));
      } catch (e) {
        debugPrint('SaleLedgerService: credit spend not recorded: $e');
        throw const SaleLedgerException(
            'The store credit used could not be recorded, so the sale was '
            'not saved. Try again.');
      }
    }

    try {
      await _writeWithStock(
        saleId: sale.id,
        oldItems: const <SaleItem>[],
        newItems: sale.items,
        reason: 'sale',
        note: 'Stock deducted from sale',
        effectiveAt: sheetTimeOf(sale),
        write: () => _sales.insertSale(sale),
        failure: 'Failed to save sale.',
      );
    } catch (_) {
      if (spendsCredit) {
        try {
          await _withRetry(() => _bonus.returnUnbookedCredit(sale));
          _customerChanged('customer_updated');
        } catch (e) {
          debugPrint('SaleLedgerService: unbooked credit not returned: $e');
        }
      }
      rethrow;
    }

    var saved = sale;
    String? warning;
    if (customerId != null) {
      try {
        final result = await _withRetry(() => _bonus.applyForNewSale(sale));
        if (result != null) {
          saved = sale.copyWith(
            bonusEarned: result.bonusEarned,
            customerTotalSpentAfter: result.totalSpentAfter,
            customerCreditBalanceAfter: result.creditBalanceAfter,
          );
          await _sales.updateSale(saved);
        }
      } catch (e) {
        debugPrint('SaleLedgerService: customer update failed: $e');
        warning = sale.creditApplied > _epsilon
            ? 'Sale saved, but the customer\'s credit could not be updated.'
            : 'Sale saved, but the customer\'s rewards could not be updated.';
      }
      _customerChanged('customer_updated');
    }
    _syncTrigger('sale_created');
    return SaleWriteResult(sale: saved, customerWarning: warning);
  }

  // ======================= EDIT =======================

  /// Replaces [sale]'s lines with [newItems] ([Sale.withEditedItems] keeps
  /// the money consistent; a receipt settled through repayments is never
  /// treated as paid at the till, so added items are booked as due),
  /// moving stock by the difference, then adjusts the customer (credit
  /// returned, spend, bonus re-evaluated). Repaid money the smaller
  /// receipt no longer needs is kept as the customer's store credit
  /// ([repaidCreditForEdit] tells the cashier beforehand). Throws
  /// [SaleLedgerException] when nothing was changed.
  ///
  /// The stored row is the base, not the page's copy of [sale]: a
  /// repayment synced in while the receipt was open must not be undone.
  /// Changes to one receipt run one at a time, so a double tap applies
  /// the stock change once.
  Future<SaleWriteResult> updateSaleItems(
    Sale page,
    List<SaleItem> newItems,
  ) =>
      _serialized(page.id, () => _updateSaleItems(page, newItems));

  Future<SaleWriteResult> _updateSaleItems(
    Sale page,
    List<SaleItem> newItems,
  ) async {
    final sale = await _requireLocal(page);
    final allocations = await _allocationsFor(sale.id);
    final updated =
        sale.withEditedItems(newItems, repaid: allocations.isNotEmpty);
    final customerId = sale.customerId;
    final freed = customerId == null
        ? 0.0
        : await _repaidStillToKeep(
            customerId,
            sale.id,
            PaymentLedger.repaidFreedByEdit(sale, updated, allocations),
            allocations,
          );
    await _writeWithStock(
      saleId: sale.id,
      oldItems: sale.items,
      newItems: newItems,
      reason: 'sale_receipt_edit',
      note: 'Stock adjusted from receipt item update',
      effectiveAt: sheetTimeOf(sale),
      write: () => _sales.updateSale(updated),
      failure: 'Failed to update receipt.',
    );

    var saved = updated;
    String? warning;
    var kept = 0.0;
    if (customerId != null) {
      try {
        final bonusDelta = await _bonus.adjustForEditedSale(sale, updated);
        if (bonusDelta != null && bonusDelta.abs() > _epsilon) {
          final earned = sale.bonusEarned + bonusDelta;
          saved = updated.copyWith(bonusEarned: earned > 0 ? earned : 0);
          await _sales.updateSale(saved);
        }
      } catch (e) {
        debugPrint('SaleLedgerService: customer edit adjust failed: $e');
        warning = 'Receipt updated, but the customer\'s credit and rewards '
            'could not be updated.';
      }
      if (freed > _epsilon) {
        try {
          await _withRetry(() => _bonus.keepAsCredit(
                entryId: CreditEntryIds.repaidKeptOnEdit(
                  sale.id,
                  repaidTotal: PaymentLedger.repaidTotal(allocations),
                  paidBefore: sale.amountPaid,
                  newTotal: updated.total,
                ),
                customerId: customerId,
                amount: freed,
                saleId: sale.id,
                reason: 'Repaid money kept as store credit: receipt edited',
              ));
          kept = freed;
        } catch (e) {
          debugPrint('SaleLedgerService: repaid money not kept: $e');
          warning = 'Receipt updated, but the ${formatMoney(freed)} already '
              'repaid could not be added as store credit.';
        }
      }
      _customerChanged('customer_updated');
    }
    _syncTrigger('receipt_items_updated');
    return SaleWriteResult(
      sale: (await _sales.getSaleById(sale.id)) ?? saved,
      customerWarning: warning,
      repaidKeptAsCredit: kept,
    );
  }

  /// Repaid money that saving [newItems] on [page] would keep as store
  /// credit (zero when the receipt is not on this phone or has no
  /// customer), so the edit confirmation can say so.
  Future<double> repaidCreditForEdit(Sale page, List<SaleItem> newItems) async {
    final sale = await _sales.getSaleById(page.id);
    final customerId = sale?.customerId;
    if (sale == null || customerId == null) return 0;
    final allocations = await _allocationsFor(sale.id);
    final updated =
        sale.withEditedItems(newItems, repaid: allocations.isNotEmpty);
    return _repaidStillToKeep(
      customerId,
      sale.id,
      PaymentLedger.repaidFreedByEdit(sale, updated, allocations),
      allocations,
    );
  }

  // ======================= DELETE =======================

  /// Deletes [sale]: its items go back into stock (products that no longer
  /// exist are skipped and counted), the row is deleted with a tombstone,
  /// and the customer's credit, bonus and totals are reversed. Money the
  /// customer repaid on it is kept as their store credit
  /// ([repaidCreditForDelete] tells the cashier beforehand). Throws
  /// [SaleLedgerException] when nothing was deleted.
  Future<SaleDeleteResult> deleteSale(Sale page) =>
      _serialized(page.id, () => _deleteSale(page));

  Future<SaleDeleteResult> _deleteSale(Sale page) async {
    final sale = await _requireLocal(page);
    final repaid = await _repaidKeptOnDelete(sale);
    final existing = {for (final p in await _products.getAllProducts()) p.id};
    final missing = baseUnitsByProduct(sale.items)
        .keys
        .where((id) => !existing.contains(id))
        .length;
    final kept = [
      for (final item in sale.items)
        if (existing.contains(item.productId)) item,
    ];

    await _writeWithStock(
      saleId: sale.id,
      oldItems: kept,
      newItems: const <SaleItem>[],
      reason: 'sale_delete',
      note: 'Stock restored from deleted receipt',
      effectiveAt: sheetTimeOf(sale),
      write: () => _sales.deleteSale(sale.id),
      failure: 'Failed to delete receipt.',
    );

    String? warning;
    var credited = 0.0;
    final customerId = sale.customerId;
    if (customerId != null) {
      try {
        await _withRetry(() => _bonus.reverseForSale(sale));
      } catch (e) {
        debugPrint('SaleLedgerService: customer reversal failed: $e');
        warning = 'Receipt deleted, but the customer\'s credit and rewards '
            'could not be updated.';
      }
      if (repaid > _epsilon) {
        try {
          await _withRetry(() => _bonus.keepAsCredit(
                entryId: CreditEntryIds.repaidKeptOnDelete(sale.id),
                customerId: customerId,
                amount: repaid,
                saleId: sale.id,
                reason: 'Repaid money kept as store credit: receipt deleted',
              ));
          credited = repaid;
        } catch (e) {
          debugPrint('SaleLedgerService: repaid money not kept: $e');
          warning = 'Receipt deleted, but the ${formatMoney(repaid)} already '
              'repaid could not be added as store credit.';
        }
      }
      _customerChanged('customer_updated');
    }
    try {
      await ReceiptPrintService().remove([sale.id]);
    } catch (e) {
      debugPrint('SaleLedgerService: print count cleanup failed: $e');
    }
    _syncTrigger('receipt_deleted');
    return SaleDeleteResult(
      missingProducts: missing,
      customerWarning: warning,
      repaidKeptAsCredit: credited,
    );
  }

  /// Money repaid on [page] that deleting it would keep as store credit
  /// (zero when the receipt is not on this phone or has no customer).
  Future<double> repaidCreditForDelete(Sale page) async {
    final sale = await _sales.getSaleById(page.id);
    if (sale == null) return 0;
    return _repaidKeptOnDelete(sale);
  }

  // ======================= DETAILS =======================

  /// Whether [sale]'s customer may be changed or cleared. Not when it used
  /// store credit or still has money due (their balances would be left
  /// wrong), nor when it earned a bonus (the bonus would stay with the
  /// old customer; checked on the sale and in the customer's ledger).
  Future<bool> canChangeCustomer(Sale sale) async =>
      sale.creditApplied <= _epsilon &&
      sale.amountDue <= _epsilon &&
      sale.bonusEarned <= _epsilon &&
      await _bonus.saleHasNoBonus(sale);

  /// Saves receipt details edited without touching its lines: customer,
  /// payment method, date. Only the fields that differ between [page] and
  /// [updated] are applied, onto the stored row (a repayment synced in
  /// meanwhile is kept). The payment method may only change as
  /// [Sale.switchablePaymentMethods] allows, so what was paid never
  /// changes. A customer change moves the purchase out of the old
  /// customer's totals and into the new one's.
  /// Throws [SaleLedgerException] when the receipt is not on this phone,
  /// the change is not allowed, or it could not be saved.
  Future<SaleWriteResult> updateSaleDetails(Sale page, Sale updated) =>
      _serialized(page.id, () => _updateSaleDetails(page, updated));

  Future<SaleWriteResult> _updateSaleDetails(Sale page, Sale updated) async {
    final stored = await _requireLocal(page);

    var next = stored;
    if (updated.paymentMethod != page.paymentMethod &&
        updated.paymentMethod != stored.paymentMethod) {
      if (!stored.switchablePaymentMethods().contains(updated.paymentMethod)) {
        throw SaleLedgerException(stored.isPaidInFull
            ? 'A paid receipt cannot be moved to ${updated.paymentMethod}. '
                'Delete it and ring the sale up again instead.'
            : 'Record a payment to settle what is due first.');
      }
      next = next.withPaymentMethod(updated.paymentMethod);
    }

    final customerChanged = updated.customerId != page.customerId &&
        updated.customerId != stored.customerId;
    if (customerChanged) {
      if (!await canChangeCustomer(stored)) {
        throw const SaleLedgerException(
            'This receipt used store credit, has money due or earned a '
            'bonus, so its customer cannot be changed.');
      }
      next = next.copyWith(
        customerId: updated.customerId,
        customerNameSnapshot: updated.customerNameSnapshot,
      );
    } else if (updated.customerNameSnapshot != page.customerNameSnapshot &&
        updated.customerId == stored.customerId) {
      next = next.copyWith(customerNameSnapshot: updated.customerNameSnapshot);
    }

    if (!updated.createdAt.isAtSameMomentAs(page.createdAt)) {
      next = next.copyWith(createdAt: updated.createdAt);
    }

    if (!await _sales.updateSale(next)) {
      throw const SaleLedgerException('Failed to update receipt.');
    }

    String? warning;
    if (customerChanged) {
      try {
        await _withRetry(() => _bonus.moveSaleCustomer(stored, next));
      } catch (e) {
        debugPrint('SaleLedgerService: customer move failed: $e');
        warning = 'Receipt updated, but the customers\' totals could not '
            'be updated.';
      }
      _customerChanged('customer_updated', sales: true);
    }
    _syncTrigger('receipt_details_updated');
    return SaleWriteResult(
      sale: (await _sales.getSaleById(stored.id)) ?? next,
      customerWarning: warning,
    );
  }

  // ======================= REPAYMENT =======================

  /// Records a customer repayment ([SaleRepository.recordCustomerPayment]):
  /// oldest unpaid sale first (or only [saleId]); money beyond what is due
  /// becomes store credit when [keepExtraAsCredit] (`adj-overpay-<paymentId>`,
  /// so it can never be written twice); spend that just got paid is
  /// evaluated for the bonus rule. Throws only when the payment itself
  /// could not be saved: once it is on record, a failed later step comes
  /// back as [RepaymentOutcome.warning], so the cashier does not record
  /// the payment again.
  Future<RepaymentOutcome> recordRepayment({
    required String customerId,
    required double amount,
    String? saleId,
    bool keepExtraAsCredit = false,
  }) async {
    final result = await _sales.recordCustomerPayment(
      customerId: customerId,
      amount: amount,
      saleId: saleId,
      keepLeftoverAsCredit: keepExtraAsCredit,
    );
    var credited = 0.0;
    var bonus = 0.0;
    String? warning;
    final payment = result.payment;
    if (keepExtraAsCredit && result.leftover > _epsilon && payment != null) {
      try {
        await _withRetry(() => _bonus.keepAsCredit(
              entryId: CreditEntryIds.overpayment(payment.id),
              customerId: customerId,
              amount: result.leftover,
              reason: 'Overpayment kept as store credit',
            ));
        credited = result.leftover;
      } catch (e) {
        debugPrint('SaleLedgerService: overpayment credit failed: $e');
        warning = 'Payment recorded, but the extra '
            '${formatMoney(result.leftover)} could not be added as store '
            'credit.';
      }
    }
    if (payment != null) {
      try {
        bonus = await _bonus.evaluateAfterPayment(payment);
      } catch (e) {
        debugPrint('SaleLedgerService: bonus after payment failed: $e');
      }
    }
    _customerChanged('customer_repayment', sales: true);
    _syncTrigger('customer_repayment');
    return RepaymentOutcome(
      payment: result,
      credited: credited,
      bonusGranted: bonus,
      warning: warning,
    );
  }

  // ======================= INTERNALS =======================

  /// Repaid money deleting [sale] keeps as store credit: what was repaid on
  /// it ([PaymentLedger.repaidPart]), less what edits already kept.
  Future<double> _repaidKeptOnDelete(Sale sale) async {
    final customerId = sale.customerId;
    if (customerId == null) return 0;
    final allocations = await _allocationsFor(sale.id);
    return _repaidStillToKeep(
      customerId,
      sale.id,
      PaymentLedger.repaidPart(sale, allocations),
      allocations,
    );
  }

  /// [amount] of sale [saleId]'s repaid money to keep as store credit,
  /// capped at what its [allocations] repaid minus what earlier edits or a
  /// delete (on any phone, as synced here) already kept, so the customer
  /// never gets back more than they repaid. Not capped when no repayment
  /// of the sale is known (an older version may have raised the paid
  /// amount without a log entry).
  Future<double> _repaidStillToKeep(
    String customerId,
    String saleId,
    double amount,
    List<PaymentAllocation> allocations,
  ) async {
    if (amount <= _epsilon) return 0;
    if (allocations.isEmpty) return amount;
    final room = PaymentLedger.repaidTotal(allocations) -
        await _bonus.repaidKeptForSale(customerId, saleId);
    final capped = amount < room ? amount : room;
    return capped > _epsilon ? capped : 0;
  }

  /// Repayment allocations recorded against sale [saleId].
  Future<List<PaymentAllocation>> _allocationsFor(String saleId) async =>
      PaymentLedger.allocationsBySale(await _payments.getAll())[saleId] ??
      const <PaymentAllocation>[];

  static final Map<String, Future<void>> _saleTails = <String, Future<void>>{};

  /// Runs [body] after every earlier change to receipt [saleId] finished,
  /// so two taps never both apply the same stock change.
  static Future<T> _serialized<T>(String saleId, Future<T> Function() body) {
    final previous = _saleTails[saleId] ?? Future<void>.value();
    final result = previous.then((_) => body());
    late final Future<void> tail;
    tail = result.then<void>((_) {}, onError: (_) {}).whenComplete(() {
      if (identical(_saleTails[saleId], tail)) _saleTails.remove(saleId);
    });
    _saleTails[saleId] = tail;
    return result;
  }

  /// The stored row of [sale]. Refuses receipts this phone does not hold
  /// (cloud-only history): moving stock for them would corrupt the counts.
  Future<Sale> _requireLocal(Sale sale) async {
    final stored = await _sales.getSaleById(sale.id);
    if (stored == null) {
      throw const SaleLedgerException(
          'This receipt is not stored on this phone, so it cannot be '
          'changed here.');
    }
    return stored;
  }

  /// Applies the stock change of [oldItems] -> [newItems] and refits the
  /// package buckets in one hold of the catalog lock (a sync import can
  /// never run between the two on a half-updated product), then runs
  /// [write]. When [write] fails (false or throws) the stock and buckets
  /// are put back, again in one hold, with a compensating `sale_rollback`
  /// movement: the movement the stock change logged stays in the synced
  /// log, so without it peers and [StockReconciler] would apply a sale
  /// that never happened (and the stock sheet would count it as sold).
  /// Throws [SaleLedgerException].
  Future<void> _writeWithStock({
    required String saleId,
    required List<SaleItem> oldItems,
    required List<SaleItem> newItems,
    required String reason,
    required String note,
    required Future<bool> Function() write,
    required String failure,
    DateTime? effectiveAt,
  }) async {
    final changes = stockDeltas(oldItems: oldItems, newItems: newItems);
    var stockApplied = false;
    var bucketsRefit = false;
    try {
      if (changes.isNotEmpty) {
        await _products.runLocked(() async {
          await _products.applyStockChanges(
            changes,
            reason: reason,
            referenceId: saleId,
            note: note,
            absorbInventoryDrift: false,
            effectiveAt: effectiveAt,
          );
          stockApplied = true;
          await _products.reconcilePackageBucketsAfterSale(
            deduct: newItems,
            reverseFirst: oldItems,
          );
          bucketsRefit = true;
        });
      }
      if (!await write()) throw SaleLedgerException(failure);
    } catch (e) {
      if (stockApplied) {
        try {
          await _products.runLocked(() async {
            await _products.applyStockChanges(
              _inverted(changes),
              reason: rollbackReason,
              referenceId: saleId,
              note: 'Rollback: $note',
              absorbInventoryDrift: false,
              effectiveAt: effectiveAt,
            );
            // Without the refit the buckets were never touched.
            if (bucketsRefit) {
              await _products.reconcilePackageBucketsAfterSale(
                deduct: oldItems,
                reverseFirst: newItems,
              );
            }
          });
        } catch (rollbackError) {
          throw SaleLedgerException('$e Stock rollback failed: $rollbackError');
        }
      }
      if (e is SaleLedgerException) rethrow;
      throw SaleLedgerException(e.toString());
    }
  }

  /// Where the stock sheet places the stock change of a sale, its edit or
  /// its deletion: on the receipt's own day when that is an earlier day
  /// (a sale recorded for a past day on the stock sheet, or an older
  /// receipt changed today), so that day's sold figure nets it out and the
  /// days after it follow. Null for a receipt of today.
  static DateTime? sheetTimeOf(Sale sale, {DateTime? now}) {
    final today = now ?? DateTime.now();
    final at = sale.createdAt;
    final sameDay =
        at.year == today.year && at.month == today.month && at.day == today.day;
    return sameDay ? null : at;
  }

  /// Movement reason of a stock change undone because its sale write
  /// failed. Starts with `sale`, so the stock sheet nets it against the
  /// movement it cancels; [StockReconciler] applies it as a plain delta.
  static const String rollbackReason = 'sale_rollback';

  /// Runs a customer-ledger step, retrying once: its ledger lines have
  /// fixed ids, so a repeat never doubles them.
  static Future<T> _withRetry<T>(Future<T> Function() step) async {
    try {
      return await step();
    } on CustomerLedgerWriteException {
      return step();
    }
  }

  static void _customerChanged(String reason, {bool sales = false}) {
    SyncEventBus.instance.emit(
      reason: reason,
      collections: {
        SyncCollections.customers,
        SyncCollections.customerCreditEntries,
        if (sales) ...{
          SyncCollections.sales,
          SyncCollections.customerPayments,
        },
      },
    );
  }
}
