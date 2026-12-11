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

  static String editBonus(String saleId, int ms) => 'edit-bonus-$saleId-$ms';

  /// Repaid money a receipt edit no longer needs, kept as store credit
  /// (manual adjustment, positive): keyed by the paid amount before and the
  /// new total, so repeating the same edit never credits twice.
  static String repaidKeptOnEdit(
          String saleId, double paidBefore, double newTotal) =>
      'refund-$saleId-${cents(paidBefore)}-${cents(newTotal)}';

  /// Repaid money of a deleted receipt, kept as store credit.
  static String repaidKeptOnDelete(String saleId) => 'refund-$saleId';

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

  /// Ledger figures per customer id, in one pass.
  static Map<String, CustomerLedgerStats> statsByCustomer(
    Iterable<CustomerCreditEntry> entries,
  ) {
    final byCustomer = <String, List<CustomerCreditEntry>>{};
    for (final e in entries) {
      (byCustomer[e.customerId] ??= <CustomerCreditEntry>[]).add(e);
    }
    return {
      for (final entry in byCustomer.entries) entry.key: statsOf(entry.value),
    };
  }

  /// Ledger figures of one customer's entries:
  ///  - balance: the sum of every amount;
  ///  - bonus earned: bonus lines (grants positive, take-backs negative);
  ///  - credit redeemed: redeem lines negated (spends negative, returns
  ///    positive).
  /// Older versions record a deleted receipt as one net `manualAdjustment`
  /// (`reversal-<saleId>` = credit returned - bonus taken); its split is
  /// rebuilt from that sale's own redeem and bonus lines.
  static CustomerLedgerStats statsOf(Iterable<CustomerCreditEntry> entries) {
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

  /// The paid amount [sale] should show given its known payment
  /// [allocations]: the up-front part plus every repayment, never less than
  /// the stored row (an older phone may have recorded a payment without an
  /// entry) and never more than the total.
  ///
  /// The up-front part is the smallest `paidBefore` among the allocations:
  /// a payment recorded after seeing another one has a larger `paidBefore`
  /// than that one, so the smallest never already includes a payment that
  /// is summed here, and two concurrent payments both count.
  static double effectiveAmountPaid(
    Sale sale,
    Iterable<PaymentAllocation> allocations,
  ) {
    final list = allocations.toList();
    if (list.isEmpty) return sale.amountPaid;
    var base = double.infinity;
    var sum = 0.0;
    for (final a in list) {
      if (a.paidBefore < base) base = a.paidBefore;
      sum += a.amount;
    }
    if (base < 0) base = 0;
    var effective = base + sum;
    if (effective > sale.total) effective = sale.total;
    return effective > sale.amountPaid + _epsilon ? effective : sale.amountPaid;
  }

  /// Money taken in during `[start, end)`: what sales booked in the window
  /// collected up-front, plus every repayment recorded in the window
  /// (whatever day its sale was booked). Pay Later spend counts the day it
  /// is paid, not the day it was booked.
  static double collectedIn({
    required Iterable<Sale> sales,
    required Iterable<CustomerPaymentEntry> payments,
    required DateTime start,
    required DateTime end,
  }) {
    final paymentList = payments.toList();
    final allocations = allocationsBySale(paymentList);
    var total = collectedBetween(paymentList, start, end);
    for (final sale in sales) {
      if (sale.createdAt.isBefore(start) || !sale.createdAt.isBefore(end)) {
        continue;
      }
      total += upFrontPaid(sale, allocations[sale.id] ?? const []);
    }
    return total;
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
