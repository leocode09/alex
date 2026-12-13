import 'package:uuid/uuid.dart';

import '../models/customer.dart';
import '../models/customer_credit_entry.dart';
import '../models/customer_payment_entry.dart';
import '../models/sale.dart';
import '../repositories/customer_credit_repository.dart';
import '../repositories/customer_payment_repository.dart';
import '../repositories/customer_repository.dart';
import '../repositories/sale_repository.dart';
import '../utils/money_format.dart';
import 'bonus_rule_service.dart';
import 'customer_ledger.dart';

/// Result of a sale's customer-side effects: the customer as now shown,
/// the bonus granted, and the snapshots stamped on the sale row.
class BonusApplicationResult {
  final Customer updatedCustomer;
  final double bonusEarned;
  final double totalSpentAfter;
  final double creditBalanceAfter;

  const BonusApplicationResult({
    required this.updatedCustomer,
    required this.bonusEarned,
    required this.totalSpentAfter,
    required this.creditBalanceAfter,
  });
}

/// Thrown when a ledger line could not be saved (storage unreadable or
/// full), so callers can tell the cashier instead of losing the change.
class CustomerLedgerWriteException implements Exception {
  const CustomerLedgerWriteException(this.entryId);
  final String entryId;

  @override
  String toString() => 'Could not save customer ledger line $entryId';
}

/// Customer side of sales: store credit, the spend-within-window bonus and
/// the lifetime totals.
///
/// Every change is an append-only [CustomerCreditEntry] (ids are
/// deterministic where a repeat must be a no-op), and the credit figures
/// are derived from that ledger ([CustomerLedger]), so two phones changing
/// the same customer converge once synced. The counters on [Customer] are
/// still written after each change, for older app versions that read them.
class BonusEngine {
  BonusEngine({
    CustomerRepository? customerRepository,
    CustomerCreditRepository? creditRepository,
    CustomerPaymentRepository? paymentRepository,
    SaleRepository? saleRepository,
    BonusRuleService? ruleService,
    DateTime Function()? clock,
  })  : _customerRepo = customerRepository ?? CustomerRepository(),
        _creditRepo = creditRepository ?? CustomerCreditRepository(),
        _paymentRepo = paymentRepository ?? CustomerPaymentRepository(),
        _saleRepo = saleRepository ?? SaleRepository(),
        _ruleService = ruleService ?? BonusRuleService(),
        _clock = clock ?? DateTime.now;

  final CustomerRepository _customerRepo;
  final CustomerCreditRepository _creditRepo;
  final CustomerPaymentRepository _paymentRepo;
  final SaleRepository _saleRepo;
  final BonusRuleService _ruleService;
  final DateTime Function() _clock;

  static const double _epsilon = 0.000001;

  // ======================= READS =======================

  /// The customer as shown everywhere: the stored record with its credit
  /// figures derived from the ledger and its totals floored by the locally
  /// kept sales. Null when the customer is not on this phone.
  Future<Customer?> loadCustomer(String customerId) async {
    final raw = await _customerRepo.getCustomerById(customerId);
    if (raw == null) return null;
    return CustomerLedger.withDerived(
      raw,
      stats: await ledgerStats(customerId),
      localSpend: await _localSpend(customerId),
    );
  }

  /// Credit figures of [customerId] from the ledger (repaid money kept as
  /// credit capped at what was repaid, see [CustomerLedger.statsOf]).
  Future<CustomerLedgerStats> ledgerStats(String customerId) async =>
      CustomerLedger.statsOf(
        await _creditRepo.entriesForCustomer(customerId),
        repaidBySale: await _repaidBySale(),
      );

  /// Repaid money of sale [saleId] that receipt edits or a delete already
  /// kept as [customerId]'s store credit (by any phone, as synced here).
  Future<double> repaidKeptForSale(String customerId, String saleId) async =>
      CustomerLedger.repaidKeptBySale(
          await _creditRepo.entriesForCustomer(customerId))[saleId] ??
      0;

  /// Store credit [customerId] can spend right now.
  Future<double> availableCredit(String customerId) async {
    final balance = (await ledgerStats(customerId)).creditBalance;
    return balance > 0 ? balance : 0;
  }

  Future<({int count, double spent})?> _localSpend(String customerId) async {
    final sales = await _saleRepo.getSalesByCustomer(customerId);
    return CustomerLedger.spendByCustomer(sales)[customerId];
  }

  // ======================= SALES =======================

  /// Records the store credit [sale] spends (`credit-<saleId>`, redeem,
  /// negative), whether or not the customer record is on this phone. The
  /// sale ledger writes it before the sale itself, so a sale with credit
  /// never exists without its redeem line. A repeat replaces the line.
  Future<void> recordCreditSpent(Sale sale) async {
    final customerId = sale.customerId;
    if (customerId == null || sale.creditApplied <= _epsilon) return;
    await _insert(CustomerCreditEntry(
      id: CreditEntryIds.redeem(sale.id),
      customerId: customerId,
      type: CustomerCreditEntryType.redeem,
      amount: -sale.creditApplied,
      saleId: sale.id,
      reason: 'Applied at checkout',
      createdAt: _clock(),
    ));
  }

  /// Gives back the credit [recordCreditSpent] took for a sale that was
  /// then not saved (`reversal-<saleId>`; checkout uses a new sale id per
  /// attempt, so the id is never reused).
  Future<void> returnUnbookedCredit(Sale sale) async {
    final customerId = sale.customerId;
    if (customerId == null || sale.creditApplied <= _epsilon) return;
    await _insert(CustomerCreditEntry(
      id: CreditEntryIds.reversal(sale.id),
      customerId: customerId,
      type: CustomerCreditEntryType.redeem,
      amount: sale.creditApplied,
      saleId: sale.id,
      reason: 'Sale not saved',
      createdAt: _clock(),
    ));
  }

  /// Whether no bonus is tied to [sale] in its customer's ledger (the
  /// grant at checkout, an edit's grant, or a repayment's grant, net of
  /// take-backs).
  Future<bool> saleHasNoBonus(Sale sale) async {
    final customerId = sale.customerId;
    if (customerId == null) return true;
    var bonus = 0.0;
    for (final e in await _creditRepo.entriesForCustomer(customerId)) {
      if (e.type == CustomerCreditEntryType.bonus && e.saleId == sale.id) {
        bonus += e.amount;
      }
    }
    return bonus <= _epsilon;
  }

  /// A receipt moved from [oldSale]'s customer to [newSale]'s (already
  /// saved): the purchase and its spend leave the old customer's totals
  /// and join the new one's. Credit and bonus are not moved: the sale
  /// ledger only allows the move for receipts without either.
  Future<void> moveSaleCustomer(Sale oldSale, Sale newSale) async {
    final from = oldSale.customerId;
    final to = newSale.customerId;
    if (from == to) return;
    final now = _clock();
    if (from != null) {
      await _refreshStored(
        from,
        purchasesDelta: -1,
        spendDelta: -CustomerLedger.preCreditNet(oldSale),
        now: now,
      );
    }
    if (to != null) {
      await _refreshStored(
        to,
        purchasesDelta: 1,
        spendDelta: CustomerLedger.preCreditNet(newSale),
        now: now,
      );
    }
  }

  /// Customer effects of a sale that was just saved: the credit it spent
  /// (`credit-<saleId>`), a bonus if the rule's threshold is crossed
  /// (`bonus-<saleId>`), and one more purchase in the lifetime totals.
  /// Returns the snapshots to stamp on the sale, or null when the sale has
  /// no customer on this phone. Throws [CustomerLedgerWriteException] when
  /// a ledger line cannot be saved.
  Future<BonusApplicationResult?> applyForNewSale(Sale sale) async {
    final customerId = sale.customerId;
    if (customerId == null) return null;
    if (await _customerRepo.getCustomerById(customerId) == null) return null;
    final now = _clock();

    if (sale.creditApplied > _epsilon) {
      await _insert(CustomerCreditEntry(
        id: CreditEntryIds.redeem(sale.id),
        customerId: customerId,
        type: CustomerCreditEntryType.redeem,
        amount: -sale.creditApplied,
        saleId: sale.id,
        reason: 'Applied at checkout',
        createdAt: now,
      ));
    }

    final bonus = await _grantBonusIfDue(
      customerId: customerId,
      entryId: CreditEntryIds.bonus(sale.id),
      saleId: sale.id,
      pending: sale,
      now: now,
    );

    final updated = await _refreshStored(
      customerId,
      purchasesDelta: 1,
      spendDelta: CustomerLedger.preCreditNet(sale),
      now: now,
    );
    if (updated == null) return null;
    return BonusApplicationResult(
      updatedCustomer: updated,
      bonusEarned: bonus,
      totalSpentAfter: updated.totalSpent,
      creditBalanceAfter: updated.creditBalance,
    );
  }

  /// Customer effects of a receipt edit ([oldSale] -> [newSale], already
  /// saved), written whether or not the customer record is on this phone
  /// (like the credit spent at checkout):
  ///
  /// * credit the smaller receipt no longer uses goes back
  ///   ([CreditEntryIds.edit], redeem, positive). The amount comes from the
  ///   sale's own ledger lines (credit taken minus credit already given
  ///   back), so a phone holding a stale copy never returns it twice;
  /// * the bonus is re-evaluated only when the edit changed the sale's paid
  ///   spend, and only by what the edit itself moved: the spend of the
  ///   window the sale was booked in (its customer's sales from
  ///   `windowDays` before it up to it), once with the old figures and once
  ///   with the new. A crossed threshold grants a bonus, a lost one takes
  ///   back (never more than this sale earned, never below a zero
  ///   balance), as [CreditEntryIds.editBonus] (two phones making the same
  ///   edit write one line). Today's window plays no
  ///   part, so fixing a typo weeks later never touches a fairly earned
  ///   bonus;
  /// * lifetime spend follows the new total.
  ///
  /// Returns the bonus change, or null when the sale has no customer.
  Future<double?> adjustForEditedSale(Sale oldSale, Sale newSale) async {
    final customerId = newSale.customerId ?? oldSale.customerId;
    if (customerId == null) return null;
    final now = _clock();
    final entries = await _creditRepo.entriesForCustomer(customerId);

    final returned = _creditStillToReturn(
      entries,
      newSale.id,
      heldBefore: oldSale.creditApplied,
      keep: newSale.creditApplied,
    );
    if (returned > _epsilon) {
      await _insert(CustomerCreditEntry(
        id: CreditEntryIds.edit(newSale.id, newSale.creditApplied),
        customerId: customerId,
        type: CustomerCreditEntryType.redeem,
        amount: returned,
        saleId: newSale.id,
        reason: 'Credit returned: receipt edited',
        createdAt: now,
      ));
    }

    var bonusDelta = 0.0;
    final oldSpend = CustomerLedger.paidSpend(oldSale);
    final newSpend = CustomerLedger.paidSpend(newSale);
    final rule = await _ruleService.load();
    if (_ruleActive(rule) && (newSpend - oldSpend).abs() > _epsilon) {
      final windowEnd = newSale.createdAt;
      final windowStart = windowEnd.subtract(Duration(days: rule.windowDays));
      var others = 0.0;
      for (final s in await _saleRepo.getSalesByCustomer(customerId)) {
        if (s.id == newSale.id) continue;
        if (s.createdAt.isBefore(windowStart) ||
            s.createdAt.isAfter(windowEnd)) {
          continue;
        }
        others += CustomerLedger.paidSpend(s);
      }
      final delta = ((others + newSpend) / rule.thresholdAmount).floor() -
          ((others + oldSpend) / rule.thresholdAmount).floor();
      if (delta > 0) {
        bonusDelta = delta * rule.bonusAmount;
      } else if (delta < 0) {
        var saleBonus = 0.0;
        for (final e in entries) {
          if (e.type == CustomerCreditEntryType.bonus &&
              e.saleId == newSale.id) {
            saleBonus += e.amount;
          }
        }
        final stats = CustomerLedger.statsOf(entries,
            repaidBySale: await _repaidBySale());
        final balance = stats.creditBalance + returned;
        var take = -delta * rule.bonusAmount;
        if (take > saleBonus) take = saleBonus;
        if (take > balance) take = balance;
        if (take > _epsilon) bonusDelta = -take;
      }
      if (bonusDelta.abs() > _epsilon) {
        await _insert(CustomerCreditEntry(
          id: CreditEntryIds.editBonus(
            newSale.id,
            baseUpdatedAt: oldSale.updatedAt,
            oldSpend: oldSpend,
            newSpend: newSpend,
          ),
          customerId: customerId,
          type: CustomerCreditEntryType.bonus,
          amount: bonusDelta,
          saleId: newSale.id,
          reason: bonusDelta > 0
              ? 'Bonus: receipt edited'
              : 'Bonus taken back: receipt edited',
          createdAt: now,
        ));
      }
    }

    await _refreshStored(
      customerId,
      spendDelta: CustomerLedger.preCreditNet(newSale) -
          CustomerLedger.preCreditNet(oldSale),
      now: now,
    );
    return bonusDelta;
  }

  /// Undoes a deleted sale's effect on its customer, whether or not the
  /// customer record is on this phone: the store credit it still holds goes
  /// back (`reversal-<saleId>`: the credit taken minus what edits already
  /// gave back, from the sale's own ledger lines; the id also makes a
  /// repeat a no-op), every bonus it earned is taken back
  /// (`reversal-bonus-<saleId>`, never below a zero balance), and the
  /// purchase count and lifetime spend drop. Returns the customer as now
  /// shown, or null when the sale had no customer or the customer is not
  /// on this phone.
  Future<Customer?> reverseForSale(Sale sale) async {
    final customerId = sale.customerId;
    if (customerId == null) return null;
    final entries = await _creditRepo.entriesForCustomer(customerId);
    final reversalId = CreditEntryIds.reversal(sale.id);
    if (entries.any((e) => e.id == reversalId)) {
      return loadCustomer(customerId);
    }
    final now = _clock();
    // A take-back line left by an interrupted earlier attempt is ignored
    // here and rewritten under the same id, so a retry never doubles it.
    final bonusTakenId = CreditEntryIds.reversalBonus(sale.id);
    final kept = [
      for (final e in entries)
        if (e.id != bonusTakenId) e,
    ];

    var bonus = 0.0;
    for (final e in kept) {
      if (e.type == CustomerCreditEntryType.bonus && e.saleId == sale.id) {
        bonus += e.amount;
      }
    }
    final credit = _creditStillToReturn(
      kept,
      sale.id,
      heldBefore: sale.creditApplied,
      keep: 0,
    );
    final stats =
        CustomerLedger.statsOf(kept, repaidBySale: await _repaidBySale());
    final balance = stats.creditBalance + credit;
    var bonusTaken = bonus < balance ? bonus : balance;
    if (bonusTaken < 0) bonusTaken = 0;

    if (bonusTaken > _epsilon) {
      await _insert(CustomerCreditEntry(
        id: bonusTakenId,
        customerId: customerId,
        type: CustomerCreditEntryType.bonus,
        amount: -bonusTaken,
        saleId: sale.id,
        reason: 'Bonus taken back: receipt deleted',
        createdAt: now,
      ));
    }
    // Written even when nothing comes back: it marks the sale as reversed
    // for every phone (older versions check this id too).
    await _insert(CustomerCreditEntry(
      id: reversalId,
      customerId: customerId,
      type: CustomerCreditEntryType.redeem,
      amount: credit,
      saleId: sale.id,
      reason: 'Receipt deleted',
      createdAt: now,
    ));
    return _refreshStored(
      customerId,
      purchasesDelta: -1,
      spendDelta: -CustomerLedger.preCreditNet(sale),
      now: now,
    );
  }

  // ======================= PAYMENTS / ADJUSTMENTS =======================

  /// After a repayment: spend that was unpaid did not count towards the
  /// bonus rule, so it is evaluated again now that it is paid. The grant
  /// (`bonus-pay-<paymentId>`) is tied to the last sale the payment
  /// reached, so deleting that receipt takes it back. Returns the bonus.
  Future<double> evaluateAfterPayment(CustomerPaymentEntry payment) async {
    if (payment.allocations.isEmpty) return 0;
    if (await _customerRepo.getCustomerById(payment.customerId) == null) {
      return 0;
    }
    final now = _clock();
    final bonus = await _grantBonusIfDue(
      customerId: payment.customerId,
      entryId: CreditEntryIds.bonusForPayment(payment.id),
      saleId: payment.allocations.last.saleId,
      now: now,
    );
    if (bonus > 0) await _refreshStored(payment.customerId, now: now);
    return bonus;
  }

  /// Records a manual credit adjustment (customer profile, overpayment kept
  /// as credit, ...). Positive [amount] credits the customer; negative
  /// debits. Returns the customer as now shown.
  Future<Customer?> recordManualAdjustment({
    required String customerId,
    required double amount,
    String? reason,
  }) async {
    if (amount == 0) return null;
    if (await _customerRepo.getCustomerById(customerId) == null) return null;
    final now = _clock();
    await _insert(CustomerCreditEntry(
      id: 'adj-${const Uuid().v4()}',
      customerId: customerId,
      type: CustomerCreditEntryType.manualAdjustment,
      amount: amount,
      reason: reason,
      createdAt: now,
    ));
    return _refreshStored(customerId, now: now);
  }

  /// Keeps [amount] of the customer's money as store credit under the
  /// deterministic [entryId] (manual adjustment, positive): repaid money a
  /// receipt edit or delete no longer needs, or a repayment's overpayment.
  /// Written whether or not the customer record is on this phone; a repeat
  /// under the same id replaces the line, so it never credits twice.
  /// Throws [CustomerLedgerWriteException] when the line cannot be saved.
  Future<void> keepAsCredit({
    required String entryId,
    required String customerId,
    required double amount,
    String? saleId,
    String? reason,
  }) async {
    if (amount <= _epsilon) return;
    final now = _clock();
    await _insert(CustomerCreditEntry(
      id: entryId,
      customerId: customerId,
      type: CustomerCreditEntryType.manualAdjustment,
      amount: amount,
      saleId: saleId,
      reason: reason,
      createdAt: now,
    ));
    await _refreshStored(customerId, now: now);
  }

  // ======================= INTERNALS =======================

  /// Credit sale [saleId] still holds beyond [keep], from its own ledger
  /// lines: what `credit-<saleId>` took minus every return already written
  /// for it (by any phone). Without a `credit-` line on this phone the
  /// receipt's own figure [heldBefore] stands in for what it still holds.
  static double _creditStillToReturn(
    Iterable<CustomerCreditEntry> entries,
    String saleId, {
    required double heldBefore,
    required double keep,
  }) {
    final spentId = CreditEntryIds.redeem(saleId);
    double? spent;
    var returned = 0.0;
    for (final e in entries) {
      if (e.type != CustomerCreditEntryType.redeem || e.saleId != saleId) {
        continue;
      }
      if (e.id == spentId) {
        spent = -e.amount;
      } else if (e.amount > 0) {
        returned += e.amount;
      }
    }
    final held = spent == null ? heldBefore : spent - returned;
    final back = held - keep;
    return back > _epsilon ? back : 0;
  }

  Future<Map<String, double>> _repaidBySale() async =>
      PaymentLedger.repaidBySale(
          PaymentLedger.allocationsBySale(await _paymentRepo.getAll()));

  Future<void> _insert(CustomerCreditEntry entry) async {
    if (!await _creditRepo.insertEntry(entry)) {
      throw CustomerLedgerWriteException(entry.id);
    }
  }

  static bool _ruleActive(BonusRule rule) =>
      rule.enabled &&
      rule.thresholdAmount > 0 &&
      rule.bonusAmount > 0 &&
      rule.windowDays > 0;

  /// Paid spend (see [CustomerLedger.paidSpend]) of [sales] since
  /// [windowStart].
  static double _windowSpend(Iterable<Sale> sales, DateTime windowStart) {
    var spend = 0.0;
    for (final s in sales) {
      if (s.createdAt.isBefore(windowStart)) continue;
      spend += CustomerLedger.paidSpend(s);
    }
    return spend;
  }

  /// Thresholds already rewarded in the window. One bonus line can cover
  /// several thresholds (`count * bonusAmount`) and take-backs are negative
  /// lines, so this comes from the amount, not the line count; `round()`
  /// tolerates lines granted at a slightly different bonus amount.
  static int _thresholdsGranted(
    Iterable<CustomerCreditEntry> entries,
    DateTime windowStart,
    BonusRule rule,
  ) {
    var amount = 0.0;
    for (final e in entries) {
      if (e.type != CustomerCreditEntryType.bonus) continue;
      if (e.createdAt.isBefore(windowStart)) continue;
      amount += e.amount;
    }
    final count = (amount / rule.bonusAmount).round();
    return count < 0 ? 0 : count;
  }

  /// Grants the bonus thresholds the customer's paid spend in the window
  /// has crossed and not been rewarded for yet, as one line [entryId]
  /// (a no-op when that line exists). [pending] is a sale that may not be
  /// in the local ledger yet. Returns the amount granted.
  Future<double> _grantBonusIfDue({
    required String customerId,
    required String entryId,
    required String saleId,
    required DateTime now,
    Sale? pending,
  }) async {
    final rule = await _ruleService.load();
    if (!_ruleActive(rule)) return 0;
    final entries = await _creditRepo.entriesForCustomer(customerId);
    if (entries.any((e) => e.id == entryId)) return 0;
    final windowStart = now.subtract(Duration(days: rule.windowDays));
    final sales = await _saleRepo.getSalesByCustomer(customerId);
    var spend = _windowSpend(sales, windowStart);
    if (pending != null &&
        !sales.any((s) => s.id == pending.id) &&
        !pending.createdAt.isBefore(windowStart)) {
      spend += CustomerLedger.paidSpend(pending);
    }
    final eligible = (spend / rule.thresholdAmount).floor() -
        _thresholdsGranted(entries, windowStart, rule);
    if (eligible <= 0) return 0;
    final amount = eligible * rule.bonusAmount;
    await _insert(CustomerCreditEntry(
      id: entryId,
      customerId: customerId,
      type: CustomerCreditEntryType.bonus,
      amount: amount,
      saleId: saleId,
      reason: 'Spent ${formatMoney(rule.thresholdAmount)} within '
          '${rule.windowDays}d',
      createdAt: now,
    ));
    return amount;
  }

  /// Rewrites the stored counters for older app versions: the credit
  /// figures from the ledger, and the purchase count / lifetime spend moved
  /// by the deltas (never below what the local sales show). Re-reads the
  /// record right before writing, so another change synced in meanwhile is
  /// kept. Returns the customer as now shown.
  Future<Customer?> _refreshStored(
    String customerId, {
    int purchasesDelta = 0,
    double spendDelta = 0,
    required DateTime now,
  }) async {
    final raw = await _customerRepo.getCustomerById(customerId);
    if (raw == null) return null;
    final stats = await ledgerStats(customerId);
    final local = await _localSpend(customerId);
    var count = raw.totalPurchases + purchasesDelta;
    if (local != null && local.count > count) count = local.count;
    if (count < 0) count = 0;
    var spent = raw.totalSpent + spendDelta;
    if (local != null && local.spent > spent) spent = local.spent;
    if (spent < _epsilon) spent = 0;
    final shown = raw.copyWith(
      creditBalance: stats.creditBalance,
      totalBonusEarned: stats.totalBonusEarned,
      totalCreditRedeemed: stats.totalCreditRedeemed,
      totalPurchases: count,
      totalSpent: spent,
    );
    final unchanged =
        (shown.creditBalance - raw.creditBalance).abs() < _epsilon &&
            (shown.totalBonusEarned - raw.totalBonusEarned).abs() < _epsilon &&
            (shown.totalCreditRedeemed - raw.totalCreditRedeemed).abs() <
                _epsilon &&
            shown.totalPurchases == raw.totalPurchases &&
            (shown.totalSpent - raw.totalSpent).abs() < _epsilon;
    if (unchanged) return shown;
    final stored = shown.copyWith(updatedAt: now);
    await _customerRepo.updateCustomer(stored);
    return stored;
  }
}
