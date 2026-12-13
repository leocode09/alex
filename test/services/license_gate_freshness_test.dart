import 'package:alex/models/account_state.dart';
import 'package:alex/models/license_policy.dart';
import 'package:alex/routing/gate.dart';
import 'package:alex/services/admin/license_service.dart';
import 'package:alex/services/pin_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _owner = AccountState(
  stage: AccountStage.approved,
  shopId: 'shop-1',
  role: AccountRole.owner,
);
const _pin = PinState(
  loaded: true,
  isPinSet: true,
  preferences: {'login': true},
  sessionVerified: true,
);

/// What the router computes at a policy tick (see `snapshot()` in
/// lib/routes.dart): the policy is read from the service.
String? _redirectAtTick(String path) => resolveRedirect(
      GateSnapshot.withPolicy(
        account: _owner,
        pin: _pin,
        policy: LicenseService().current,
      ),
      Uri.parse(path),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('the policy snapshot drives the license lock and feature routes', () {
    String? go(LicensePolicy policy, String path) => resolveRedirect(
          GateSnapshot.withPolicy(account: _owner, pin: _pin, policy: policy),
          Uri.parse(path),
        );
    expect(go(LicensePolicy.unrestricted, '/sales'), isNull);
    expect(go(const LicensePolicy(enabled: false), '/sales'),
        GatePaths.licenseLocked);
    expect(go(const LicensePolicy(deviceBlocked: true), '/sales'),
        GatePaths.licenseLocked);
    expect(
      go(const LicensePolicy(shopFlags: {FeatureKey.reports: false}),
          '/reports'),
      '/sales',
    );
    expect(
      go(const LicensePolicy(shopFlags: {FeatureKey.cloudSync: false}),
          '/cloud-sync'),
      '/sales',
    );
  });

  test('a policy tick already sees the new policy (blocked shop locks at '
      'once, without another navigation)', () async {
    final service = LicenseService();
    final redirects = <String?>[];
    // Subscribed first, like the router: listeners run in subscription
    // order, before any provider built on the same stream has updated.
    final sub = service.watch().listen((_) {
      redirects.add(_redirectAtTick('/sales'));
    });
    addTearDown(sub.cancel);
    await pumpEventQueue();
    redirects.clear();

    service.debugEmit(const LicensePolicy(enabled: false));
    await pumpEventQueue();
    expect(redirects, isNotEmpty);
    expect(redirects.last, GatePaths.licenseLocked);

    service.debugEmit(LicensePolicy.unrestricted);
    await pumpEventQueue();
    expect(redirects.last, isNull);
  });
}
