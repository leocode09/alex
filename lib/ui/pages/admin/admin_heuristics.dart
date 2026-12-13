import 'package:intl/intl.dart';

import '../../../helpers/display_format.dart';
import '../../../models/account_state.dart';
import '../../../models/license_policy.dart';

/// Business approval state of a shop doc (missing field = legacy approved,
/// matching how the app's account gate reads it).
enum ShopApproval { approved, pending, rejected }

/// License state of an approved shop.
enum ShopLicense { active, expiringSoon, expired, disabled }

/// The one small set of helpers the admin pages share to derive labels
/// from raw Firestore maps.
class AdminHeuristics {
  const AdminHeuristics._();

  static const Duration expiringSoonWindow = Duration(days: 7);

  /// A device not seen for this long is shown as inactive.
  static const Duration inactiveWindow = Duration(days: 7);

  /// Usage amounts are in the shop's own currency, which the admin panel
  /// does not load, so they show as plain numbers without a symbol.
  static final NumberFormat _amount = NumberFormat('#,##0.00');

  static DateTime? parseTs(Object? raw) => LicensePolicy.parseTimestamp(raw);

  static String? str(Object? raw) {
    final v = raw is String ? raw.trim() : '';
    return v.isEmpty ? null : v;
  }

  static ShopApproval shopApproval(Map<String, dynamic> data) {
    switch (data[AccountApproval.fieldStatus]) {
      case AccountApproval.statusPendingSystemAdmin:
        return ShopApproval.pending;
      case AccountApproval.statusRejected:
        return ShopApproval.rejected;
      default:
        return ShopApproval.approved;
    }
  }

  static ShopLicense shopLicense(Map<String, dynamic> data, {DateTime? now}) {
    if (data['enabled'] == false) return ShopLicense.disabled;
    final expiry = parseTs(data['licenseExpiresAt']);
    if (expiry == null) return ShopLicense.active;
    final at = now ?? DateTime.now();
    if (expiry.isBefore(at)) return ShopLicense.expired;
    if (expiry.difference(at) <= expiringSoonWindow) {
      return ShopLicense.expiringSoon;
    }
    return ShopLicense.active;
  }

  static bool isDeleted(Map<String, dynamic> data) => data['deleted'] == true;

  static DateTime? lastSeen(Map<String, dynamic> data) =>
      parseTs(data['lastSeenAt']);

  static String deviceName(Map<String, dynamic> data) =>
      DisplayFormat.deviceName(data);

  /// Sorts most recently seen first; devices never seen go last.
  static int compareLastSeenDesc(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
  ) {
    final la = lastSeen(a);
    final lb = lastSeen(b);
    if (la == null && lb == null) return 0;
    if (la == null) return 1;
    if (lb == null) return -1;
    return lb.compareTo(la);
  }

  static String fmtDate(DateTime at) => DateFormat('yyyy-MM-dd').format(at);

  static String fmtDateTime(DateTime at) =>
      DateFormat('yyyy-MM-dd HH:mm').format(at);

  /// "just now", "5 min ago", "3 h ago", "4 d ago", or a date.
  static String relative(DateTime? at, {DateTime? now}) {
    if (at == null) return 'never';
    final diff = (now ?? DateTime.now()).difference(at);
    if (diff.inMinutes < 1) return 'just now';
    if (diff.inHours < 1) return '${diff.inMinutes} min ago';
    if (diff.inDays < 1) return '${diff.inHours} h ago';
    if (diff.inDays < 30) return '${diff.inDays} d ago';
    return fmtDate(at);
  }

  static String fmtAmountFromCents(int cents) => _amount.format(cents / 100);
}
