import '../models/customer.dart';
import '../models/customer_credit_entry.dart';
import '../models/customer_payment_entry.dart';
import '../models/sale.dart';

/// Ledger id prefixes shared by the writers (`BonusEngine`) and the
/// derivation below. Ids are deterministic where a repeat must be a no-op.
class CreditEntryIds {
  const CreditEntryIds._();

  /// Credit spent at checkout (`credit-<saleId>`, redeem, negative).
  static String redeem(String saleId) => 'credit-$saleId';

  /// Bonus granted by a sale (`bonus-<saleId>`, bonus, positive).
  static String bonus(String saleId) => 'bonus-$saleId';

  /// Bonus granted when a repayment let earlier spend count.
  static String bonusForPayment(String paymentId) => 'bonus-pay-$paymentId';

  /// A deleted receipt's credit coming back. Written by every version
  /// (older versions write one net `manualAdjustment` line), so its
  /// presence alone marks the sale as reversed.
  static String reversal(String saleId) => 'reversal-$saleId';

  /// A deleted receipt's bonus taken back (bonus, negative).
  static String reversalBonus(String saleId) => 'reversal-bonus-$saleId';

  /// Credit a receipt edit gave back (redeem, positive). Keyed by the
  /// credit the receipt keeps: an edit can only lower the applied credit,
  /// so each level is reached once, and two phones making the same edit
  /// write the same line instead of returning the credit twice. (Older
  /// builds of this version keyed it by time, `edit-<saleId>-<ms>`.)
  static String edit(String saleId, double creditKept) =>
      'edit-$saleId-c${cents(creditKept)}';

  /// Bonus a receipt edit granted or took back (bonus line). Keyed by the
  /// version of the receipt that was edited ([baseUpdatedAt], the stored
  /// row's `updatedAt`) and the spend change: two phones making the same
  /// edit to the same synced receipt write the same line (also when one of
  /// them already received the other's line but not its row yet), while
  /// moving the spend back and forth edits a new version each time and
  /// gets a new line. (Older builds of this version keyed it by time,
  /// `edit-bonus-<saleId>-<ms>`; those lines still count.)
  static String editBonus(
    String saleId, {
    required DateTime baseUpdatedAt,
    required double oldSpend,
    required double newSpend,
  }) =>
      '$_editBonusPrefix$saleId-v${baseUpdatedAt.millisecondsSinceEpoch}-'
      '${cents(oldSpend)}-${cents(newSpend)}';

  static const String _editBonusPrefix = 'edit-bonus-';

  /// Whether [e] is a receipt edit's bonus line for sale [saleId] (either
  /// id format).
  static bool isEditBonus(CustomerCreditEntry e, String saleId) =>
      e.type == CustomerCreditEntryType.bonus &&
      e.saleId == saleId &&
      e.id.startsWith('$_editBonusPrefix$saleId-');

  /// Repaid money a receipt edit no longer needs, kept as store credit
  /// (manual adjustment, positive): keyed by the total repaid on the sale
  /// so far, the paid amount before and the new total, so repeating the
  /// same edit (or two phones making it) never credits twice, while a
  /// later repayment followed by the same shrink gets its own line.
  static String repaidKeptOnEdit(
    String saleId, {
    required double repaidTotal,
    required double paidBefore,
    required double newTotal,
  }) =>
      '$_repaidKeptPrefix$saleId-r${cents(repaidTotal)}-'
      '${cents(paidBefore)}-${cents(newTotal)}';

  /// Repaid money of a deleted receipt, kept as store credit.
  static String repaidKeptOnDelete(String saleId) =>
      '$_repaidKeptPrefix$saleId';

  static const String _repaidKeptPrefix = 'refund-';

  /// Whether [e] keeps repaid money of a receipt (edit or delete) as store
  /// credit; its sale is [CustomerCreditEntry.saleId].
  static bool isRepaidKept(CustomerCreditEntry e) =>
      e.type == CustomerCreditEntryType.manualAdjustment &&
      e.saleId != null &&
      e.id.startsWith(_repaidKeptPrefix);

  /// Money paid beyond what was due, kept as store credit.
  static String overpayment(String paymentId) => 'adj-overpay-$paymentId';

  /// [amount] in hundredths, for ids (whatever the shop's decimals).
  static int cents(double amount) => (amount * 100).round();

  static const String _reversalPrefix = 'reversal-';
  static const String _reversalBonusPrefix = 'reversal-bonus-';

  static bool isLegacyReversal(CustomerCreditEntry e) =>
      e.type == CustomerCreditEntryType.manualAdjustment &&
      e.id.startsWith(_reversalPrefix) &&
      !e.id.startsWith(_reversalBonusPrefix);
}

/// A customer's store-credit figures, derived from their credit ledger.
class CustomerLedgerStats {
  const CustomerLedgerStats({
    required this.creditBalance,
    required this.totalBonusEarned,
    required this.totalCreditRedeemed,
  });

  static const CustomerLedgerStats zero = CustomerLedgerStats(
    creditBalance: 0,
    totalBonusEarned: 0,
    totalCreditRedeemed: 0,
  );

  final double creditBalance;
  final double totalBonusEarned;
  final double totalCreditRedeemed;
}

/// Pure derivations over the append-only customer ledgers.
///
/// The credit ledger merges by id on every phone, so a balance computed
/// from it converges once the phones have synced, whatever order the
/// entries arrived in. The denormalized counters on [Customer] are only a
/// copy for older app versions (last writer wins, so they can drop another
/// phone's change); they are written, never trusted.
class CustomerLedger {
  const CustomerLedger._();

  static const double _epsilon = 0.000001;

  /// Ledger figures per customer id, in one pass ([repaidBySale]: see
  /// [statsOf]).
  static Map<String, CustomerLedgerStats> statsByCustomer(
    Iterable<CustomerCreditEntry> entries, {
    Map<String, double>? repaidBySale,
  }) {
    final byCustomer = <String, List<CustomerCreditEntry>>{};
    for (final e in entries) {
      (byCustomer[e.customerId] ??= <CustomerCreditEntry>[]).add(e);
    }
    return {
      for (final entry in byCustomer.entries)
        entry.key: statsOf(entry.value, repaidBySale: repaidBySale),
    };
  }

  /// Repaid money kept as store credit per sale id ([CreditEntryIds
  /// .isRepaidKept] lines, each id counted once), before any cap.
  static Map<String, double> repaidKeptBySale(
    Iterable<CustomerCreditEntry> entries,
  ) {
    final seen = <String>{};
    final out = <String, double>{};
    for (final e in entries) {
      if (!CreditEntryIds.isRepaidKept(e) || !seen.add(e.id)) continue;
      final saleId = e.saleId!;
      out[saleId] = (out[saleId] ?? 0) + e.amount;
    }
    return out;
  }

  /// Ledger figures of one customer's entries:
  ///  - balance: the sum of every amount;
  ///  - bonus earned: bonus lines (grants positive, take-backs negative);
  ///  - credit redeemed: redeem lines negated (spends negative, returns
  ///    positive).
  /// Older versions record a deleted receipt as one net `manualAdjustment`
  /// (`reversal-<saleId>` = credit returned - bonus taken); its split is
  /// rebuilt from that sale's own redeem and bonus lines.
  ///
  /// [repaidBySale] (sale id -> money repaid on it, from
  /// [PaymentLedger.repaidBySale]) caps the repaid money a sale keeps as
  /// store credit ([CreditEntryIds.isRepaidKept] lines) at what was repaid
  /// on it: two phones that each shrank or deleted the same repaid receipt
  /// before syncing both wrote a line. A sale without known repayments is
  /// not capped (its payment entries may not have arrived yet).
  static CustomerLedgerStats statsOf(
    Iterable<CustomerCreditEntry> entries, {
    Map<String, double>? repaidBySale,
  }) {
    final unique = <String, CustomerCreditEntry>{};
    for (final e in entries) {
      unique.putIfAbsent(e.id, () => e);
    }
    var balance = 0.0;
    var bonus = 0.0;
    var redeemed = 0.0;
    final legacyReversals = <CustomerCreditEntry>[];
    final redeemBySale = <String, double>{};
    final bonusBySale = <String, double>{};
    final spentBySale = <String, double>{};
    final returnedBySale = <String, double>{};
    for (final e in unique.values) {
      balance += e.amount;
      final saleId = e.saleId;
      switch (e.type) {
        case CustomerCreditEntryType.bonus:
          bonus += e.amount;
          if (saleId != null) {
            bonusBySale[saleId] = (bonusBySale[saleId] ?? 0) + e.amount;
          }
        case CustomerCreditEntryType.redeem:
          redeemed -= e.amount;
          if (saleId != null) {
            redeemBySale[saleId] = (redeemBySale[saleId] ?? 0) + e.amount;
            if (e.id == CreditEntryIds.redeem(saleId)) {
              spentBySale[saleId] = -e.amount;
            } else if (e.amount > 0) {
              returnedBySale[saleId] = (returnedBySale[saleId] ?? 0) + e.amount;
            }
          }
        case CustomerCreditEntryType.manualAdjustment:
          if (CreditEntryIds.isLegacyReversal(e)) legacyReversals.add(e);
      }
    }
    // A sale never gives back more credit than it took: two phones that
    // each shrank or deleted the same receipt before syncing both wrote a
    // return, so the returns beyond the `credit-<saleId>` line are ignored
    // and every phone converges on the same balance.
    for (final entry in returnedBySale.entries) {
      final spent = spentBySale[entry.key];
      if (spent == null) continue;
      final excess = entry.value - (spent > 0 ? spent : 0);
      if (excess <= _epsilon) continue;
      balance -= excess;
      redeemed += excess;
      redeemBySale[entry.key] = (redeemBySale[entry.key] ?? 0) - excess;
    }
    if (repaidBySale != null) {
      for (final entry in repaidKeptBySale(unique.values).entries) {
        final repaid = repaidBySale[entry.key];
        if (repaid == null) continue;
        final excess = entry.value - (repaid > 0 ? repaid : 0);
        if (excess > _epsilon) balance -= excess;
      }
    }
    for (final r in legacyReversals) {
      final saleId = r.saleId ?? r.id.substring('reversal-'.length);
      final credit = _atLeastZero(-(redeemBySale[saleId] ?? 0));
      final saleBonus = _atLeastZero(bonusBySale[saleId] ?? 0);
      var bonusTaken = credit - r.amount;
      if (bonusTaken < 0) bonusTaken = 0;
      if (bonusTaken > saleBonus) bonusTaken = saleBonus;
      redeemed -= credit;
      bonus -= bonusTaken;
    }
    return CustomerLedgerStats(
      creditBalance: _clean(balance),
      totalBonusEarned: _clean(_atLeastZero(bonus)),
      totalCreditRedeemed: _clean(_atLeastZero(redeemed)),
    );
  }

  /// What a sale counts towards the bonus rule: only money actually paid
  /// (up-front or repaid) plus the store credit it used. Unpaid "Pay
  /// Later" spend earns nothing until it is paid.
  static double paidSpend(Sale sale) {
    var paid = sale.amountPaid;
    if (paid > sale.total) paid = sale.total;
    if (paid < 0) paid = 0;
    return paid + sale.creditApplied;
  }

  /// The sale's value before store credit (what lifetime spend counts).
  static double preCreditNet(Sale sale) => sale.total + sale.creditApplied;

  /// Purchase count and lifetime spend per customer over [sales].
  static Map<String, ({int count, double spent})> spendByCustomer(
    Iterable<Sale> sales,
  ) {
    final out = <String, ({int count, double spent})>{};
    for (final s in sales) {
      final id = s.customerId;
      if (id == null) continue;
      final current = out[id];
      out[id] = (
        count: (current?.count ?? 0) + 1,
        spent: (current?.spent ?? 0) + preCreditNet(s),
      );
    }
    return out;
  }

  /// [raw] with its credit figures taken from the ledger ([stats], zero
  /// when the customer has no ledger lines) and its purchase count and
  /// lifetime spend raised to at least what the locally kept sales show.
  /// (Old paid sales are evicted locally, so the stored totals stay the
  /// floor; the local sales repair an increment another phone's record
  /// overwrote.)
  static Customer withDerived(
    Customer raw, {
    CustomerLedgerStats? stats,
    ({int count, double spent})? localSpend,
  }) {
    final s = stats ?? CustomerLedgerStats.zero;
    final localCount = localSpend?.count ?? 0;
    final localSpent = localSpend?.spent ?? 0.0;
    return raw.copyWith(
      creditBalance: s.creditBalance,
      totalBonusEarned: s.totalBonusEarned,
      totalCreditRedeemed: s.totalCreditRedeemed,
      totalPurchases:
          localCount > raw.totalPurchases ? localCount : raw.totalPurchases,
      totalSpent: localSpent > raw.totalSpent + _epsilon
          ? _clean(localSpent)
          : raw.totalSpent,
    );
  }

  static double _atLeastZero(double v) => v < 0 ? 0 : v;

  /// Rounds float noise (1e-12) away so balances compare and print cleanly.
  static double _clean(double v) {
    final rounded = (v * 1000000).roundToDouble() / 1000000;
    return rounded == 0 ? 0 : rounded;
  }
}

/// Pure derivations over [CustomerPaymentEntry] records.
class PaymentLedger {
  const PaymentLedger._();

  static const double _epsilon = 0.000001;

  /// Payment allocations grouped by sale id (an entry counted once by id).
  static Map<String, List<PaymentAllocation>> allocationsBySale(
    Iterable<CustomerPaymentEntry> entries,
  ) {
    final seen = <String>{};
    final out = <String, List<PaymentAllocation>>{};
    for (final e in entries) {
      if (!seen.add(e.id)) continue;
      for (final a in e.allocations) {
        if (a.amount <= 0) continue;
        (out[a.saleId] ??= <PaymentAllocation>[]).add(a);
      }
    }
    return out;
  }

  /// Money repaid per sale id: the sum of its allocations.
  static Map<String, double> repaidBySale(
    Map<String, List<PaymentAllocation>> allocationsBySale,
  ) =>
      {
        for (final entry in allocationsBySale.entries)
          entry.key: repaidTotal(entry.value),
      };

  /// Money repaid through [allocations].
  static double repaidTotal(Iterable<PaymentAllocation> allocations) {
    var sum = 0.0;
    for (final a in allocations) {
      sum += a.amount;
    }
    return sum;
  }

  /// The paid amount [sale] should show given its known payment
  /// [allocations]: the up-front part plus every repayment, never less than
  /// the stored row (an older phone may have recorded a payment without an
  /// entry) and never more than the total.
  ///
  /// The up-front part is the smallest `paidBefore` among the allocations:
  /// a payment recorded after seeing another one has a larger `paidBefore`
  /// than that one, so the smallest never already includes a payment that
  /// is summed here, and two concurrent payments both count.
  ///
  /// [keptAsCredit] is the repaid money of this sale already kept as store
  /// credit by receipt edits ([CustomerLedger.repaidKeptBySale]): the
  /// receipt no longer holds it, so it is not counted again (capped at what
  /// the allocations repaid).
  static double effectiveAmountPaid(
    Sale sale,
    Iterable<PaymentAllocation> allocations, {
    double keptAsCredit = 0,
  }) {
    final list = allocations.toList();
    if (list.isEmpty) return sale.amountPaid;
    var base = double.infinity;
    var sum = 0.0;
    for (final a in list) {
      if (a.paidBefore < base) base = a.paidBefore;
      sum += a.amount;
    }
    if (base < 0) base = 0;
    var kept = keptAsCredit < 0 ? 0.0 : keptAsCredit;
    if (kept > sum) kept = sum;
    var effective = base + sum - kept;
    if (effective > sale.total) effective = sale.total;
    return effective > sale.amountPaid + _epsilon ? effective : sale.amountPaid;
  }

  /// What [sale] collected at checkout: its paid amount before any
  /// recorded repayment.
  static double upFrontPaid(
      Sale sale, Iterable<PaymentAllocation> allocations) {
    var paid = sale.amountPaid > sale.total ? sale.total : sale.amountPaid;
    for (final a in allocations) {
      if (a.paidBefore < paid) paid = a.paidBefore;
    }
    return paid < 0 ? 0 : paid;
  }

  /// The part of [sale]'s paid amount that came in after checkout through
  /// repayments: the paid amount (capped at the total) minus what was paid
  /// at the till. Pay Later paid nothing at the till; a Cash sale paid at
  /// most the cash handed over. This is the money a receipt edit or delete
  /// keeps as store credit when the receipt no longer needs it (money paid
  /// at the till is handed back there, as for any paid receipt).
  static double repaidPart(Sale sale, Iterable<PaymentAllocation> allocations) {
    var paid = sale.amountPaid > sale.total ? sale.total : sale.amountPaid;
    if (paid < 0) paid = 0;
    var upFront = sale.paymentMethod == kPaymentPayLater
        ? 0.0
        : upFrontPaid(sale, allocations);
    final cash = sale.cashReceived;
    if (sale.paymentMethod == kPaymentCash && cash != null && cash < upFront) {
      upFront = cash < 0 ? 0 : cash;
    }
    final repaid = paid - upFront;
    return repaid > _epsilon ? repaid : 0;
  }

  /// Repaid money ([repaidPart]) that a receipt edit from [before] to
  /// [after] no longer needs: the drop in the paid amount, at most what was
  /// repaid.
  static double repaidFreedByEdit(
    Sale before,
    Sale after,
    Iterable<PaymentAllocation> allocations,
  ) {
    var paidBefore =
        before.amountPaid > before.total ? before.total : before.amountPaid;
    if (paidBefore < 0) paidBefore = 0;
    final dropped = paidBefore - after.amountPaid;
    if (dropped <= _epsilon) return 0;
    final repaid = repaidPart(before, allocations);
    final freed = dropped < repaid ? dropped : repaid;
    return freed > _epsilon ? freed : 0;
  }

  /// Money collected from payments recorded in `[start, end)`.
  static double collectedBetween(
    Iterable<CustomerPaymentEntry> entries,
    DateTime start,
    DateTime end,
  ) {
    var total = 0.0;
    for (final e in entries) {
      if (e.createdAt.isBefore(start) || !e.createdAt.isBefore(end)) continue;
      total += e.collected;
    }
    return total;
  }
}
