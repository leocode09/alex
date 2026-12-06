import 'package:intl/intl.dart';

import '../../../helpers/identity_labels.dart';
import '../../../models/account_state.dart';
import '../../../models/license_policy.dart';

/// Business approval state of a shop doc (missing field = legacy approved,
/// matching how the app's account gate reads it).
enum ShopApproval { approved, pending, rejected }

/// Licence state of an approved shop.
enum ShopLicence { active, expiringSoon, expired, disabled }

/// The one small set of helpers the admin pages share to derive labels
/// from raw Firestore maps.
class AdminHeuristics {
  const AdminHeuristics._();

  static const Duration expiringSoonWindow = Duration(days: 7);

  /// A device not seen for this long is shown as inactive.
  static const Duration inactiveWindow = Duration(days: 7);

  static final NumberFormat _money =
      NumberFormat.currency(symbol: '\$', decimalDigits: 2);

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

  static ShopLicence shopLicence(Map<String, dynamic> data, {DateTime? now}) {
    if (data['enabled'] == false) return ShopLicence.disabled;
    final expiry = parseTs(data['licenseExpiresAt']);
    if (expiry == null) return ShopLicence.active;
    final at = now ?? DateTime.now();
    if (expiry.isBefore(at)) return ShopLicence.expired;
    if (expiry.difference(at) <= expiringSoonWindow) {
      return ShopLicence.expiringSoon;
    }
    return ShopLicence.active;
  }

  static bool isDeleted(Map<String, dynamic> data) => data['deleted'] == true;

  static DateTime? lastSeen(Map<String, dynamic> data) =>
      parseTs(data['lastSeenAt']) ?? parseTs(data['lastSeenAtIso']);

  static String deviceName(Map<String, dynamic> data) =>
      IdentityLabels.deviceDisplayName(data);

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

  static String fmtMoneyFromCents(int cents) => _money.format(cents / 100);
}
