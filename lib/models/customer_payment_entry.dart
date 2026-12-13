/// Part of a repayment applied to one sale.
class PaymentAllocation {
  final String saleId;
  final double amount;

  /// The sale's `amountPaid` on the recording device just before this
  /// payment. Lets every device rebuild a sale's paid amount from the
  /// payment entries without counting a payment twice (see
  /// `PaymentLedger.effectiveAmountPaid`).
  final double paidBefore;

  const PaymentAllocation({
    required this.saleId,
    required this.amount,
    required this.paidBefore,
  });

  Map<String, dynamic> toMap() => {
        'saleId': saleId,
        'amount': amount,
        'paidBefore': paidBefore,
      };

  factory PaymentAllocation.fromMap(Map<String, dynamic> map) {
    return PaymentAllocation(
      saleId: map['saleId'] as String,
      amount: (map['amount'] as num).toDouble(),
      paidBefore: (map['paidBefore'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

/// One customer repayment ("Record payment"), written once and never
/// edited. Synced as its own collection (`customerPayments`), so two
/// phones recording payments on the same receipt before they sync both
/// keep theirs: a sale's paid amount is rebuilt from these entries
/// instead of relying on the last-written sale row.
///
/// Older app versions do not know this collection and ignore it; they
/// keep reading `Sale.amountPaid`, which is still written.
class CustomerPaymentEntry {
  final String id;
  final String customerId;

  /// Money applied to the customer's unpaid sales (sum of [allocations]).
  final double amount;

  /// Money beyond what was due that was kept as store credit (its credit
  /// ledger line is written separately).
  final double creditedAmount;

  final List<PaymentAllocation> allocations;

  /// Install id of the phone that recorded the payment.
  final String deviceId;
  final String? note;
  final DateTime createdAt;

  CustomerPaymentEntry({
    required this.id,
    required this.customerId,
    required this.amount,
    this.creditedAmount = 0.0,
    this.allocations = const [],
    required this.deviceId,
    this.note,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  /// Cash actually taken in by this payment.
  double get collected => amount + creditedAmount;

  List<String> get saleIds => [for (final a in allocations) a.saleId];

  Map<String, dynamic> toMap() => {
        'id': id,
        'customerId': customerId,
        'amount': amount,
        'creditedAmount': creditedAmount,
        'allocations': [for (final a in allocations) a.toMap()],
        'deviceId': deviceId,
        'note': note,
        'createdAt': createdAt.toIso8601String(),
      };

  factory CustomerPaymentEntry.fromMap(Map<String, dynamic> map) {
    final rawAllocations = map['allocations'];
    final allocations = <PaymentAllocation>[];
    if (rawAllocations is List) {
      for (final item in rawAllocations) {
        if (item is! Map) continue;
        try {
          allocations
              .add(PaymentAllocation.fromMap(Map<String, dynamic>.from(item)));
        } catch (_) {
          // A malformed allocation is skipped, the rest still counts.
        }
      }
    }
    return CustomerPaymentEntry(
      id: map['id'] as String,
      customerId: map['customerId'] as String,
      amount: (map['amount'] as num?)?.toDouble() ?? 0.0,
      creditedAmount: (map['creditedAmount'] as num?)?.toDouble() ?? 0.0,
      allocations: allocations,
      deviceId: map['deviceId'] as String? ?? 'unknown',
      note: map['note'] as String?,
      createdAt: DateTime.parse(map['createdAt'] as String),
    );
  }
}
