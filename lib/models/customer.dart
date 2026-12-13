class Customer {
  final String id;
  final String name;
  final String? phone;
  final String? email;
  final String? address;
  final String? notes;
  final int totalPurchases;
  final double totalSpent;
  final double creditBalance;
  final double totalBonusEarned;
  final double totalCreditRedeemed;
  final DateTime joinDate;
  final DateTime updatedAt;

  Customer({
    required this.id,
    required this.name,
    this.phone,
    this.email,
    this.address,
    this.notes,
    this.totalPurchases = 0,
    this.totalSpent = 0.0,
    this.creditBalance = 0.0,
    this.totalBonusEarned = 0.0,
    this.totalCreditRedeemed = 0.0,
    DateTime? joinDate,
    DateTime? updatedAt,
  })  : joinDate = joinDate ?? DateTime.now(),
        updatedAt = updatedAt ?? joinDate ?? DateTime.now();

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'phone': phone,
      'email': email,
      'address': address,
      'notes': notes,
      'totalPurchases': totalPurchases,
      'totalSpent': totalSpent,
      'creditBalance': creditBalance,
      'totalBonusEarned': totalBonusEarned,
      'totalCreditRedeemed': totalCreditRedeemed,
      'joinDate': joinDate.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
    };
  }

  factory Customer.fromMap(Map<String, dynamic> map) {
    final rawUpdatedAt = map['updatedAt'];
    final parsedUpdatedAt =
        rawUpdatedAt is String ? DateTime.tryParse(rawUpdatedAt) : null;
    // A record without a usable joinDate is kept (never "now": that would
    // make it look freshly edited on every read and re-sync it forever).
    final rawJoinDate = map['joinDate'];
    final joinDate =
        (rawJoinDate is String ? DateTime.tryParse(rawJoinDate) : null) ??
            parsedUpdatedAt ??
            DateTime.fromMillisecondsSinceEpoch(0);
    final updatedAt = parsedUpdatedAt ?? joinDate;
    return Customer(
      id: map['id'] as String,
      name: map['name'] as String,
      phone: map['phone'] as String?,
      email: map['email'] as String?,
      address: map['address'] as String?,
      notes: map['notes'] as String?,
      totalPurchases: (map['totalPurchases'] as num?)?.toInt() ?? 0,
      totalSpent: (map['totalSpent'] as num?)?.toDouble() ?? 0.0,
      creditBalance: (map['creditBalance'] as num?)?.toDouble() ?? 0.0,
      totalBonusEarned: (map['totalBonusEarned'] as num?)?.toDouble() ?? 0.0,
      totalCreditRedeemed:
          (map['totalCreditRedeemed'] as num?)?.toDouble() ?? 0.0,
      joinDate: joinDate,
      updatedAt: updatedAt,
    );
  }

  static const Object _keep = Object();

  /// Copy with changes. Pass `null` for [phone], [email], [address] or
  /// [notes] to clear them; leave them out to keep the current value.
  Customer copyWith({
    String? id,
    String? name,
    Object? phone = _keep,
    Object? email = _keep,
    Object? address = _keep,
    Object? notes = _keep,
    int? totalPurchases,
    double? totalSpent,
    double? creditBalance,
    double? totalBonusEarned,
    double? totalCreditRedeemed,
    DateTime? joinDate,
    DateTime? updatedAt,
  }) {
    return Customer(
      id: id ?? this.id,
      name: name ?? this.name,
      phone: identical(phone, _keep) ? this.phone : phone as String?,
      email: identical(email, _keep) ? this.email : email as String?,
      address: identical(address, _keep) ? this.address : address as String?,
      notes: identical(notes, _keep) ? this.notes : notes as String?,
      totalPurchases: totalPurchases ?? this.totalPurchases,
      totalSpent: totalSpent ?? this.totalSpent,
      creditBalance: creditBalance ?? this.creditBalance,
      totalBonusEarned: totalBonusEarned ?? this.totalBonusEarned,
      totalCreditRedeemed: totalCreditRedeemed ?? this.totalCreditRedeemed,
      joinDate: joinDate ?? this.joinDate,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}
