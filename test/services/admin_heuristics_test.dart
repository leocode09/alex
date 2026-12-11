import 'package:alex/models/account_state.dart';
import 'package:alex/ui/pages/admin/admin_heuristics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 10, 12);

  test('shop approval: missing status is legacy-approved', () {
    expect(AdminHeuristics.shopApproval({}), ShopApproval.approved);
    expect(
      AdminHeuristics.shopApproval({
        AccountApproval.fieldStatus: AccountApproval.statusPendingSystemAdmin,
      }),
      ShopApproval.pending,
    );
    expect(
      AdminHeuristics.shopApproval({
        AccountApproval.fieldStatus: AccountApproval.statusRejected,
      }),
      ShopApproval.rejected,
    );
  });

  test('shop license states', () {
    ShopLicense of(Map<String, dynamic> d) =>
        AdminHeuristics.shopLicense(d, now: now);
    expect(of({}), ShopLicense.active);
    expect(of({'enabled': false}), ShopLicense.disabled);
    expect(
      of({'licenseExpiresAt': now.subtract(const Duration(days: 1)).toIso8601String()}),
      ShopLicense.expired,
    );
    expect(
      of({'licenseExpiresAt': now.add(const Duration(days: 3)).toIso8601String()}),
      ShopLicense.expiringSoon,
    );
    expect(
      of({'licenseExpiresAt': now.add(const Duration(days: 30)).toIso8601String()}),
      ShopLicense.active,
    );
  });

  test('devices never seen sort last', () {
    final devices = <Map<String, dynamic>>[
      {'id': 'never'},
      {'id': 'old', 'lastSeenAt': DateTime(2026, 1, 1).toIso8601String()},
      {'id': 'new', 'lastSeenAt': DateTime(2026, 12, 1).toIso8601String()},
    ]..sort(AdminHeuristics.compareLastSeenDesc);
    expect(devices.map((d) => d['id']), ['new', 'old', 'never']);
  });

  test('relative times', () {
    expect(AdminHeuristics.relative(null, now: now), 'never');
    expect(AdminHeuristics.relative(now, now: now), 'just now');
    expect(
      AdminHeuristics.relative(now.subtract(const Duration(minutes: 5)), now: now),
      '5 min ago',
    );
    expect(
      AdminHeuristics.relative(now.subtract(const Duration(hours: 3)), now: now),
      '3 h ago',
    );
    expect(
      AdminHeuristics.relative(now.subtract(const Duration(days: 40)), now: now),
      '2026-10-31',
    );
  });
}
