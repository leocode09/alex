/// The payment methods checkout offers, in display order. Receipts keep
/// whatever string they were saved with (older phones wrote others, such
/// as 'Other'), so never assume a sale's method is in this list.
const List<String> kPaymentMethods = [
  kPaymentCash,
  kPaymentCard,
  kPaymentMobileMoney,
  kPaymentPayLater,
];

const String kPaymentCash = 'Cash';
const String kPaymentCard = 'Card';
const String kPaymentMobileMoney = 'Mobile Money';

/// Nothing paid at checkout: the whole total is due from the customer.
const String kPaymentPayLater = 'Pay Later';

class Sale {
  final String id;
  final List<SaleItem> items;
  final double total;
  final String paymentMethod;
  final String? customerId;
  final String? customerNameSnapshot;
  final String employeeId;
  final double? cashReceived;
  final double? change;
  final double creditApplied;
  final double bonusEarned;
  final double customerTotalSpentAfter;
  final double customerCreditBalanceAfter;
  final double amountPaid;
  final DateTime createdAt;
  final DateTime updatedAt;

  Sale({
    required this.id,
    required this.items,
    required this.total,
    required this.paymentMethod,
    this.customerId,
    this.customerNameSnapshot,
    required this.employeeId,
    this.cashReceived,
    this.change,
    this.creditApplied = 0.0,
    this.bonusEarned = 0.0,
    this.customerTotalSpentAfter = 0.0,
    this.customerCreditBalanceAfter = 0.0,
    double? amountPaid,
    DateTime? createdAt,
    DateTime? updatedAt,
  })  : amountPaid = amountPaid ?? total,
        createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? createdAt ?? DateTime.now();

  /// How much of the sale total is still owed by the customer. Always
  /// non-negative (overpayments don't surface here).
  double get amountDue {
    final due = total - amountPaid;
    return due > 0 ? due : 0;
  }

  /// True when the customer has fully paid for this sale.
  bool get isPaidInFull => amountDue <= 0.000001;

  /// Number of distinct products on this sale (deduplicated by `productId`).
  /// Two line items for the same product sold in different packages count as
  /// one product, while `items.length` counts every line separately.
  int get totalProducts =>
      items.map((item) => item.productId).toSet().length;

  static const Object _keep = Object();

  /// Whether this sale was paid in full at the till (not through later
  /// repayments): not Pay Later, no repayment recorded against it
  /// ([repaid], from the payment log), and for Cash the cash handed over
  /// covered the total (a part-cash checkout that was repaid later looks
  /// paid in full but was not paid up front).
  bool paidInFullAtCheckout({bool repaid = false}) {
    if (!isPaidInFull || repaid || paymentMethod == kPaymentPayLater) {
      return false;
    }
    final cash = cashReceived;
    if (paymentMethod == kPaymentCash &&
        cash != null &&
        cash + 0.000001 < total) {
      return false;
    }
    return true;
  }

  /// This sale with its lines replaced (a receipt edit), keeping the money
  /// consistent: applied credit is capped at the new subtotal, the total
  /// is subtotal minus credit, a sale paid in full at the till
  /// ([paidInFullAtCheckout]) stays paid in full, and any other sale
  /// (Pay Later, part-paid, or settled through repayments, [repaid]) keeps
  /// what was paid, capped at the new total, so added items are booked as
  /// due. Cash change follows the new total.
  Sale withEditedItems(List<SaleItem> newItems, {bool repaid = false}) {
    final subtotal =
        newItems.fold<double>(0.0, (sum, item) => sum + item.subtotal);
    final credit = creditApplied > subtotal ? subtotal : creditApplied;
    final newTotal = subtotal - credit;
    final wasPaidInFull = paidInFullAtCheckout(repaid: repaid);
    final paid = wasPaidInFull
        ? newTotal
        : (amountPaid < newTotal ? amountPaid : newTotal);
    final cash = paymentMethod == kPaymentCash ? cashReceived : null;
    return copyWith(
      items: newItems,
      total: newTotal,
      creditApplied: credit,
      amountPaid: paid,
      cashReceived: cash,
      change: cash != null && cash >= newTotal ? cash - newTotal : null,
    );
  }

  /// Methods this receipt may be switched to in the details editor.
  ///
  /// * While money is still due the method is locked: a payment has to be
  ///   recorded first (the amount due belongs to the payment log, and
  ///   relabelling it as Card or Cash would hide it).
  /// * A sale paid in full may move between the paid methods, never to
  ///   Pay Later: that would book money already collected as due again.
  ///   Whether a "paid" sale was really paid at checkout cannot be proven
  ///   (older versions raised `amountPaid` on repayment without writing a
  ///   payment log entry, and let any method be relabelled), so a sale
  ///   rung up with the wrong method is deleted and rung up again.
  ///
  /// The current method is always included, so a legacy value ('Other')
  /// still shows.
  List<String> switchablePaymentMethods() {
    if (!isPaidInFull) return [paymentMethod];
    return <String>{
      for (final m in kPaymentMethods)
        if (m != kPaymentPayLater) m,
      paymentMethod,
    }.toList();
  }

  /// This sale relabelled as paid by [method] (see
  /// [switchablePaymentMethods]); what was paid is kept. Leaving Cash
  /// drops the cash and change figures.
  Sale withPaymentMethod(String method) {
    if (method == paymentMethod) return this;
    final keepCash = method == kPaymentCash && paymentMethod == kPaymentCash;
    return copyWith(
      paymentMethod: method,
      cashReceived: keepCash ? cashReceived : null,
      change: keepCash ? change : null,
    );
  }

  Sale copyWith({
    String? id,
    List<SaleItem>? items,
    double? total,
    String? paymentMethod,
    Object? customerId = _keep,
    Object? customerNameSnapshot = _keep,
    String? employeeId,
    Object? cashReceived = _keep,
    Object? change = _keep,
    double? creditApplied,
    double? bonusEarned,
    double? customerTotalSpentAfter,
    double? customerCreditBalanceAfter,
    double? amountPaid,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return Sale(
      id: id ?? this.id,
      items: items ?? this.items,
      total: total ?? this.total,
      paymentMethod: paymentMethod ?? this.paymentMethod,
      customerId: identical(customerId, _keep)
          ? this.customerId
          : customerId as String?,
      customerNameSnapshot: identical(customerNameSnapshot, _keep)
          ? this.customerNameSnapshot
          : customerNameSnapshot as String?,
      employeeId: employeeId ?? this.employeeId,
      cashReceived: identical(cashReceived, _keep)
          ? this.cashReceived
          : cashReceived as double?,
      change: identical(change, _keep) ? this.change : change as double?,
      creditApplied: creditApplied ?? this.creditApplied,
      bonusEarned: bonusEarned ?? this.bonusEarned,
      customerTotalSpentAfter:
          customerTotalSpentAfter ?? this.customerTotalSpentAfter,
      customerCreditBalanceAfter:
          customerCreditBalanceAfter ?? this.customerCreditBalanceAfter,
      amountPaid: amountPaid ?? this.amountPaid,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'items': items.map((item) => item.toMap()).toList(),
      'total': total,
      'paymentMethod': paymentMethod,
      'customerId': customerId,
      'customerNameSnapshot': customerNameSnapshot,
      'employeeId': employeeId,
      'cashReceived': cashReceived,
      'change': change,
      'creditApplied': creditApplied,
      'bonusEarned': bonusEarned,
      'customerTotalSpentAfter': customerTotalSpentAfter,
      'customerCreditBalanceAfter': customerCreditBalanceAfter,
      'amountPaid': amountPaid,
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
    };
  }

  factory Sale.fromMap(Map<String, dynamic> map) {
    return Sale(
      id: map['id'] as String,
      items: (map['items'] as List)
          .map((item) => SaleItem.fromMap(item as Map<String, dynamic>))
          .toList(),
      total: (map['total'] as num).toDouble(),
      paymentMethod: map['paymentMethod'] as String,
      customerId: map['customerId'] as String?,
      customerNameSnapshot: map['customerNameSnapshot'] as String?,
      employeeId: map['employeeId'] as String,
      cashReceived: map['cashReceived'] != null
          ? (map['cashReceived'] as num).toDouble()
          : null,
      change: map['change'] != null ? (map['change'] as num).toDouble() : null,
      creditApplied: (map['creditApplied'] as num?)?.toDouble() ?? 0.0,
      bonusEarned: (map['bonusEarned'] as num?)?.toDouble() ?? 0.0,
      customerTotalSpentAfter:
          (map['customerTotalSpentAfter'] as num?)?.toDouble() ?? 0.0,
      customerCreditBalanceAfter:
          (map['customerCreditBalanceAfter'] as num?)?.toDouble() ?? 0.0,
      amountPaid: (map['amountPaid'] as num?)?.toDouble() ??
          (map['total'] as num).toDouble(),
      createdAt: DateTime.parse(map['createdAt'] as String),
      updatedAt: map['updatedAt'] != null
          ? DateTime.parse(map['updatedAt'] as String)
          : DateTime.parse(map['createdAt'] as String),
    );
  }
}

class SaleItem {
  final String productId;
  final String productName;
  final int quantity;
  final double price; // Price per unit or per package (for display)
  final double? discount; // Discount amount per item
  final double subtotal;
  final String? packageId;
  final String? packageName;
  final int? unitsPerPackage;
  final double? costPrice; // Per base-unit cost at time of sale

  SaleItem({
    required this.productId,
    required this.productName,
    required this.quantity,
    required this.price,
    this.discount,
    this.packageId,
    this.packageName,
    this.unitsPerPackage,
    this.costPrice,
  }) : subtotal = quantity * (price - (discount ?? 0));

  /// This line at another [price]; quantity, discount and cost stay.
  SaleItem withPrice(double price) => SaleItem(
        productId: productId,
        productName: productName,
        quantity: quantity,
        price: price,
        discount: discount,
        packageId: packageId,
        packageName: packageName,
        unitsPerPackage: unitsPerPackage,
        costPrice: costPrice,
      );

  /// Base units consumed for stock deduction. When sold by package: quantity * unitsPerPackage; otherwise quantity.
  int get baseUnitsSold =>
      unitsPerPackage != null ? quantity * unitsPerPackage! : quantity;

  /// Profit for this line item (null when costPrice is unknown).
  double? get profit =>
      costPrice != null ? subtotal - costPrice! * baseUnitsSold : null;

  Map<String, dynamic> toMap() {
    return {
      'productId': productId,
      'productName': productName,
      'quantity': quantity,
      'price': price,
      'discount': discount,
      'packageId': packageId,
      'packageName': packageName,
      'unitsPerPackage': unitsPerPackage,
      'costPrice': costPrice,
      'subtotal': subtotal,
    };
  }

  factory SaleItem.fromMap(Map<String, dynamic> map) {
    return SaleItem(
      productId: map['productId'] as String,
      productName: map['productName'] as String,
      quantity: (map['quantity'] as num).toInt(),
      price: (map['price'] as num).toDouble(),
      discount:
          map['discount'] != null ? (map['discount'] as num).toDouble() : null,
      packageId: map['packageId'] as String?,
      packageName: map['packageName'] as String?,
      unitsPerPackage: map['unitsPerPackage'] != null
          ? (map['unitsPerPackage'] as num).toInt()
          : null,
      costPrice: map['costPrice'] != null
          ? (map['costPrice'] as num).toDouble()
          : null,
    );
  }
}
