import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/account_state.dart';
import 'package:alex/models/license_policy.dart';
import 'package:alex/services/lan_sync_service.dart';
import 'package:alex/services/shop_peer_gate.dart';
import 'package:alex/services/sync_coordinator.dart';

void main() {
  const owner = AccountState(
    stage: AccountStage.approved,
    shopId: 'shop-a',
    role: AccountRole.owner,
  );
  const pendingStaff = AccountState(
    stage: AccountStage.staffPending,
    shopId: 'shop-a',
    role: AccountRole.staff,
  );

  SyncPlan plan(
    AccountState account, {
    LicensePolicy policy = LicensePolicy.unrestricted,
    bool lanEnabled = true,
  }) =>
      SyncPlan.decide(account: account, policy: policy, lanEnabled: lanEnabled);

  test('approved member runs cloud, LAN and PIN refresh for the shop', () {
    final p = plan(owner);
    expect(p.cloudShopId, 'shop-a');
    expect(p.lanShopId, 'shop-a');
    expect(p.pinShopId, 'shop-a');
  });

  test('pending staff share over LAN only', () {
    final p = plan(pendingStaff);
    expect(p.cloudShopId, isNull);
    expect(p.pinShopId, isNull);
    expect(p.lanShopId, 'shop-a');
  });

  test('logout stops everything and asks to log in', () {
    final p = plan(AccountState.signedOut);
    expect(p.cloudShopId, isNull);
    expect(p.lanShopId, isNull);
    expect(p.pinShopId, isNull);
    expect(p.lanStatus, ShopPeerGate.statusSignInRequired);
  });

  test('removed / rejected members stop everything', () {
    for (final account in [
      AccountState.noAccount,
      const AccountState(stage: AccountStage.staffRejected, shopId: 'shop-a'),
      const AccountState(stage: AccountStage.businessPending, shopId: 'shop-a'),
    ]) {
      final p = plan(account);
      expect(p.cloudShopId, isNull, reason: account.toString());
      expect(p.lanShopId, isNull, reason: account.toString());
    }
  });

  test('shop change moves both transports to the new shop', () {
    final before = plan(owner);
    final after = plan(const AccountState(
      stage: AccountStage.approved,
      shopId: 'shop-b',
      role: AccountRole.owner,
    ));
    expect(before, isNot(after));
    expect(after.cloudShopId, 'shop-b');
    expect(after.lanShopId, 'shop-b');
  });

  test('turning LAN off on this phone keeps cloud running', () {
    final p = plan(owner, lanEnabled: false);
    expect(p.lanShopId, isNull);
    expect(p.lanStatus, LanSyncStatus.paused);
    expect(p.cloudShopId, 'shop-a');
  });

  test('admin feature flags stop only the matching transport', () {
    final noLan = plan(
      owner,
      policy: const LicensePolicy(shopFlags: {FeatureKey.lanSync: false}),
    );
    expect(noLan.lanShopId, isNull);
    expect(noLan.lanStatus, LanSyncStatus.disabledByAdmin);
    expect(noLan.cloudShopId, 'shop-a');

    final noCloud = plan(
      owner,
      policy: const LicensePolicy(shopFlags: {FeatureKey.cloudSync: false}),
    );
    expect(noCloud.cloudShopId, isNull);
    expect(noCloud.lanShopId, 'shop-a');
  });

  test('a blocked license stops both transports', () {
    final p = plan(owner, policy: const LicensePolicy(enabled: false));
    expect(p.cloudShopId, isNull);
    expect(p.lanShopId, isNull);
    expect(p.lanStatus, LanSyncStatus.disabledByAdmin);
  });

  test('equal inputs give equal plans (no redundant restarts)', () {
    expect(plan(owner), plan(owner));
    expect(plan(owner).hashCode, plan(owner).hashCode);
  });
}
