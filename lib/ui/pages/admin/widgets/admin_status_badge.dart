import 'package:flutter/material.dart';

import '../../../design_system/widgets/app_badge.dart';
import '../admin_heuristics.dart';

/// Status pill for a shop (approval first, then licence) or a device
/// (blocked / inactive).
class AdminStatusBadge extends StatelessWidget {
  final Map<String, dynamic> data;
  final bool isDevice;

  const AdminStatusBadge({
    super.key,
    required this.data,
    this.isDevice = false,
  });

  @override
  Widget build(BuildContext context) {
    final (label, tone) = isDevice ? _device() : _shop();
    return AppBadge(label: label, tone: tone);
  }

  (String, AppBadgeTone) _shop() {
    switch (AdminHeuristics.shopApproval(data)) {
      case ShopApproval.pending:
        return ('Pending review', AppBadgeTone.warning);
      case ShopApproval.rejected:
        return ('Rejected', AppBadgeTone.danger);
      case ShopApproval.approved:
        break;
    }
    switch (AdminHeuristics.shopLicence(data)) {
      case ShopLicence.active:
        return ('Active', AppBadgeTone.success);
      case ShopLicence.expiringSoon:
        return ('Expiring soon', AppBadgeTone.warning);
      case ShopLicence.expired:
        return ('Expired', AppBadgeTone.danger);
      case ShopLicence.disabled:
        return ('Disabled', AppBadgeTone.danger);
    }
  }

  (String, AppBadgeTone) _device() {
    if (data['blocked'] == true) {
      return ('Blocked', AppBadgeTone.danger);
    }
    final seen = AdminHeuristics.lastSeen(data);
    if (seen == null) {
      return ('Never seen', AppBadgeTone.neutral);
    }
    if (DateTime.now().difference(seen) > AdminHeuristics.inactiveWindow) {
      return ('Inactive', AppBadgeTone.neutral);
    }
    return ('Active', AppBadgeTone.success);
  }
}
