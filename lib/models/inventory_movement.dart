class InventoryMovement {
  static const String varianceReasonPrefix = 'variance_';

  final String id;
  final String productId;
  final String productName;
  final int delta;
  final int stockBefore;
  final int stockAfter;
  final String reason;
  final String? referenceId;
  final String? note;
  final double? unitPrice;
  final double? unitCost;
  final DateTime createdAt;

  /// When the change counts on the daily stock sheet, for one recorded
  /// for an earlier day (a count, sale or delivery typed into a past
  /// column, or a change to such an entry). Null: [createdAt]. The
  /// movement itself is dated when it was recorded, so every phone's
  /// StockReconciler applies it like any other change and today's stock
  /// follows; only the sheet places it on its own day.
  final DateTime? effectiveAt;

  InventoryMovement({
    required this.id,
    required this.productId,
    required this.productName,
    required this.delta,
    required this.stockBefore,
    required this.stockAfter,
    required this.reason,
    this.referenceId,
    this.note,
    this.unitPrice,
    this.unitCost,
    DateTime? createdAt,
    this.effectiveAt,
  }) : createdAt = createdAt ?? DateTime.now();

  /// The time the daily stock sheet places this movement at.
  DateTime get sheetTime => effectiveAt ?? createdAt;

  bool get isStockIn => delta > 0;
  bool get isStockOut => delta < 0;
  bool get isVariance => reason.startsWith(varianceReasonPrefix);
  bool get isVarianceMatch => isVariance && delta == 0;
  String? get varianceCode =>
      isVariance ? reason.substring(varianceReasonPrefix.length) : null;
  double get retailValueImpact => (unitPrice ?? 0) * delta;
  double get costValueImpact => (unitCost ?? 0) * delta;

  static bool isVarianceReason(String reason) =>
      reason.startsWith(varianceReasonPrefix);

  /// Reasons a person can pick when recording a variance (stock count), as
  /// `code → label`; stored as `variance_<code>`.
  static const Map<String, String> varianceReasons = {
    'count': 'Cycle Count',
    'damage': 'Damage',
    'theft': 'Theft',
    'expired': 'Expired',
    'found': 'Found Stock',
    'correction': 'Correction',
    'other': 'Other',
  };

  /// Human label for a stored movement [reason] — one wording for every
  /// page (product details, inventory, reports). Unknown reasons are
  /// title-cased (`bulk_restock` → `Bulk Restock`).
  static String reasonLabel(String reason) {
    if (isVarianceReason(reason)) {
      final code = reason.substring(varianceReasonPrefix.length);
      final label = varianceReasons[code] ?? _titleCase(code);
      return code == 'count' ? label : 'Variance - $label';
    }
    switch (reason) {
      case 'sale':
        return 'Sale';
      case 'sale_receipt_edit':
        return 'Receipt Edit';
      case 'sale_delete':
        return 'Receipt Deleted';
      case 'sale_rollback':
        return 'Sale Not Saved';
      case 'restock':
        return 'Restock';
      case 'bulk_restock':
        return 'Bulk Restock';
      case 'delivery':
        return 'Delivery';
      case 'stock_set':
        return 'Manual Stock Set';
      case 'stock_adjustment':
        return 'Stock Adjustment';
      default:
        return _titleCase(reason);
    }
  }

  static String _titleCase(String value) => value
      .split('_')
      .where((word) => word.isNotEmpty)
      .map((word) => '${word[0].toUpperCase()}${word.substring(1)}')
      .join(' ');

  /// [reasonLabel] of this movement.
  String get reasonText => reasonLabel(reason);

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'productId': productId,
      'productName': productName,
      'delta': delta,
      'stockBefore': stockBefore,
      'stockAfter': stockAfter,
      'reason': reason,
      'referenceId': referenceId,
      'note': note,
      'unitPrice': unitPrice,
      'unitCost': unitCost,
      'createdAt': createdAt.toIso8601String(),
      if (effectiveAt != null) 'effectiveAt': effectiveAt!.toIso8601String(),
    };
  }

  factory InventoryMovement.fromMap(Map<String, dynamic> map) {
    return InventoryMovement(
      id: map['id'] as String,
      productId: map['productId'] as String,
      productName: map['productName'] as String? ?? '',
      delta: (map['delta'] as num?)?.toInt() ?? 0,
      stockBefore: (map['stockBefore'] as num?)?.toInt() ?? 0,
      stockAfter: (map['stockAfter'] as num?)?.toInt() ?? 0,
      reason: map['reason'] as String? ?? 'stock_adjustment',
      referenceId: map['referenceId'] as String?,
      note: map['note'] as String?,
      unitPrice: (map['unitPrice'] as num?)?.toDouble(),
      unitCost: (map['unitCost'] as num?)?.toDouble(),
      createdAt: map['createdAt'] != null
          ? DateTime.parse(map['createdAt'] as String)
          : DateTime.now(),
      effectiveAt: map['effectiveAt'] is String
          ? DateTime.tryParse(map['effectiveAt'] as String)
          : null,
    );
  }
}
