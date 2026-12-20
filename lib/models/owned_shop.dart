import 'package:flutter/foundation.dart';

/// A shop the signed-in account owns (for the shop switch).
@immutable
class OwnedShop {
  const OwnedShop({
    required this.id,
    required this.name,
    this.code,
    this.approved = true,
  });

  final String id;
  final String name;
  final String? code;

  /// Approved by the system administrator (only approved shops sync).
  final bool approved;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        if (code != null) 'code': code,
        'approved': approved,
      };

  static OwnedShop? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    if (id is! String || id.isEmpty) return null;
    return OwnedShop(
      id: id,
      name: name is String && name.trim().isNotEmpty ? name.trim() : 'Shop',
      code: raw['code'] is String ? raw['code'] as String : null,
      approved: raw['approved'] != false,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OwnedShop &&
      other.id == id &&
      other.name == name &&
      other.code == code &&
      other.approved == approved;

  @override
  int get hashCode => Object.hash(id, name, code, approved);
}
