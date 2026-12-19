import 'dart:convert';

import 'package:alex/models/license_policy.dart';
import 'package:alex/models/account_state.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/services/pin_state.dart';
import 'package:alex/services/shop_pin_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _shop = 'shop-1';
const _owner = AccountState(
  stage: AccountStage.approved,
  shopId: _shop,
  role: AccountRole.owner,
);
const _staff = AccountState(
  stage: AccountStage.approved,
  shopId: _shop,
  role: AccountRole.staff,
);
const _staffPending = AccountState(
  stage: AccountStage.staffPending,
  shopId: _shop,
  role: AccountRole.staff,
);

Map<String, Object> _storedPin(
  String pin, {
  bool inherited = false,
  String? shopId,
  Map<String, bool> preferences = const {'login': true},
}) {
  return {
    'user_pin': pin,
    'pin_is_set': true,
    'pin_uses_shop_owner': inherited,
    if (shopId != null) 'pin_shop_id': shopId,
    'pin_preferences': jsonEncode(preferences),
  };
}

Map<String, Object> _cachedShopConfig(
  String pin, {
  Map<String, bool> preferences = const {'login': true},
}) {
  return {
    'shop_pin_config_$_shop': jsonEncode({
      'pin': pin,
      'preferences': preferences,
    }),
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final service = PinService.instance;
  var account = AccountState.unknown;

  Future<void> setUpPrefs(Map<String, Object> values) async {
    SharedPreferences.setMockInitialValues(values);
    service.resetForTest();
    service.debugAccountOverride = () => account;
    ShopPinService().resetForTest();
    await service.load();
  }

  tearDown(() {
    service.resetForTest();
    account = AccountState.unknown;
  });

  test('loads stored PIN state into memory once', () async {
    await setUpPrefs(_storedPin('1234', preferences: {
      'login': false,
      PinState.visibleKey('reports'): false,
    }));
    final s = service.current;
    expect(s.loaded, isTrue);
    expect(s.isPinSet, isTrue);
    expect(s.requireLoginPin, isFalse);
    expect(s.isFeatureVisible('reports'), isFalse);
    expect(s.isFeatureVisible('sales'), isTrue);
    expect(await service.getStoredPin(), '1234');
  });

  test('a malformed stored PIN is treated as no PIN', () async {
    await setUpPrefs({'user_pin': '12', 'pin_is_set': true});
    expect(service.current.isPinSet, isFalse);
  });

  test('verifyPin marks the session and notifies', () async {
    await setUpPrefs(_storedPin('1234'));
    var notified = 0;
    void listener() => notified++;
    service.state.addListener(listener);
    addTearDown(() => service.state.removeListener(listener));

    expect(await service.verifyPin('0000'), isFalse);
    expect(service.current.sessionVerified, isFalse);
    expect(await service.verifyPin('1234'), isTrue);
    expect(service.current.sessionVerified, isTrue);
    expect(notified, 1);
    // Verifying again changes nothing.
    await service.verifyPin('1234');
    expect(notified, 1);
  });

  group('ensurePinReady (local only)', () {
    test('staff import the cached owner PIN', () async {
      await setUpPrefs(_cachedShopConfig('4321'));
      expect(await service.ensurePinReady(account: _staff), isTrue);
      final s = service.current;
      expect(s.isPinSet, isTrue);
      expect(s.usesShopOwnerPin, isTrue);
      expect(s.shopId, _shop);
      expect(isShopPinReadyFor(_staff, s), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('user_pin'), '4321');
      expect(prefs.getString('pin_shop_id'), _shop);
    });

    test('staff without any cached PIN are not ready', () async {
      await setUpPrefs(const {});
      expect(await service.ensurePinReady(account: _staff), isFalse);
      expect(service.current.isPinSet, isFalse);
    });

    test('staff holding another shop PIN are not ready', () async {
      await setUpPrefs(_storedPin('1111', inherited: true, shopId: 'shop-2'));
      expect(await service.ensurePinReady(account: _staff), isFalse);
    });

    test('pending staff never import a shop PIN', () async {
      await setUpPrefs(_cachedShopConfig('4321'));
      expect(await service.ensurePinReady(account: _staffPending), isFalse);
      expect(service.current.isPinSet, isFalse);
    });

    test('owners keep their local PIN (no rewrite from cache)', () async {
      await setUpPrefs({
        ..._storedPin('1234', shopId: _shop),
        ..._cachedShopConfig('9999'),
      });
      await service.verifyPin('1234');
      expect(await service.ensurePinReady(account: _owner), isTrue);
      expect(await service.getStoredPin(), '1234');
      // No write happened: the session stays verified.
      expect(service.current.sessionVerified, isTrue);
    });

    test('owner on a fresh device adopts the cached shop PIN', () async {
      await setUpPrefs(_cachedShopConfig('9999'));
      expect(await service.ensurePinReady(account: _owner), isTrue);
      expect(await service.getStoredPin(), '9999');
      expect(service.current.usesShopOwnerPin, isFalse);
    });

    test("another owner's PIN left on the phone never gates or unlocks",
        () async {
      // Owner A (shop-2) logged out; B now owns shop-1 / waits as staff.
      await setUpPrefs(_storedPin('1111', shopId: 'shop-2'));
      expect(await service.ensurePinReady(account: _owner), isFalse);
      expect(service.current.isPinSet, isFalse);

      await setUpPrefs(_storedPin('1111', shopId: 'shop-2'));
      await service.ensurePinReady(account: _staffPending);
      expect(service.current.isPinSet, isFalse);
    });

    test('owner drops a PIN inherited from staff days', () async {
      await setUpPrefs(_storedPin('1111', inherited: true, shopId: 'shop-2'));
      expect(await service.ensurePinReady(account: _owner), isFalse);
      expect(service.current.isPinSet, isFalse);
      expect(service.current.usesShopOwnerPin, isFalse);
    });
  });

  group('applyRemoteShopPin', () {
    const found = ShopPinFetchResult.found(
      ShopPinConfig(pin: '4321', preferences: {'login': true}),
    );

    test('staff import a found PIN once', () async {
      await setUpPrefs(const {});
      await service.applyRemoteShopPin(_staff, found);
      expect(await service.getStoredPin(), '4321');
      expect(service.current.usesShopOwnerPin, isTrue);

      await service.verifyPin('4321');
      await service.applyRemoteShopPin(_staff, found);
      // Identical config: nothing rewritten, session kept.
      expect(service.current.sessionVerified, isTrue);
    });

    test('errors and "missing" keep the last-known PIN', () async {
      await setUpPrefs(_storedPin('4321', inherited: true, shopId: _shop));
      await service.applyRemoteShopPin(
        _staff,
        const ShopPinFetchResult.error('unavailable'),
      );
      await service.applyRemoteShopPin(
        _staff,
        const ShopPinFetchResult.missing(),
      );
      expect(await service.getStoredPin(), '4321');
      expect(service.current.isPinSet, isTrue);
    });

    test('pending staff are ignored', () async {
      await setUpPrefs(const {});
      await service.applyRemoteShopPin(_staffPending, found);
      expect(service.current.isPinSet, isFalse);
    });

    test('owner adopts a cloud PIN changed elsewhere', () async {
      await setUpPrefs(_storedPin('1234', shopId: _shop));
      await service.applyRemoteShopPin(_owner, found);
      expect(await service.getStoredPin(), '4321');
      expect(service.current.usesShopOwnerPin, isFalse);
    });

    test('owner unpublished change wins over the cloud copy', () async {
      await setUpPrefs(_storedPin('1234', shopId: _shop));
      account = _owner;
      expect(await service.updatePin('5555'), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('pin_publish_pending_shop'), _shop);

      await service.applyRemoteShopPin(_owner, found);
      expect(await service.getStoredPin(), '5555');
    });
  });

  group('owner / local writes', () {
    test('staff cannot set or change the PIN', () async {
      await setUpPrefs(_storedPin('4321', inherited: true, shopId: _shop));
      account = _staff;
      expect(await service.setPin('1111'), isFalse);
      expect(await service.updatePin('1111'), isFalse);
      expect(await service.getStoredPin(), '4321');
    });

    test('owner setPin saves locally without waiting for the network',
        () async {
      await setUpPrefs(const {});
      account = _owner;
      expect(await service.setPin('2468', preferences: {PinKeys.login: false}),
          isTrue);
      final s = service.current;
      expect(s.isPinSet, isTrue);
      expect(s.shopId, _shop);
      expect(isShopPinReadyFor(_owner, s), isTrue);
      // The first-run choices are the staff settings: the owner's own
      // phone keeps asking for the PIN when ALEX starts.
      expect(service.layout.staffDefault[PinKeys.login], isFalse);
      expect(s.requireLoginPin, isTrue);
    });

    test('local-only install manages its own PIN', () async {
      await setUpPrefs(const {});
      account = AccountState.firebaseDown;
      expect(await service.canManagePinSettings(), isTrue);
      expect(await service.setPin('1357'), isTrue);
      expect(await service.verifyPin('1357'), isTrue);
    });

    test('preference updates notify only on change', () async {
      await setUpPrefs(_storedPin('1234'));
      account = AccountState.firebaseDown;
      var notified = 0;
      void listener() => notified++;
      service.state.addListener(listener);
      addTearDown(() => service.state.removeListener(listener));
      final prefs = await service.getPinPreferences();
      expect(await service.updatePinPreferences(prefs), isTrue);
      expect(notified, 0);
      await service.updatePinPreferences({
        ...prefs,
        PinState.visibleKey('reports'): false,
      });
      expect(notified, 1);
      expect(service.current.isFeatureVisible('reports'), isFalse);
    });

    test('keys unknown to this version survive a save', () async {
      await setUpPrefs(_storedPin('1234'));
      account = AccountState.firebaseDown;
      final prefs = await service.getPinPreferences();
      await service.updatePinPreferences({...prefs, 'futureKey': true});
      expect(await service.setPin('4321'), isTrue);
      expect(service.current.preferences['futureKey'], isTrue);
    });

    test('clearShopOwnerPinMode drops shop PINs, keeps local ones', () async {
      await setUpPrefs(_storedPin('4321', inherited: true, shopId: _shop));
      await service.clearShopOwnerPinMode();
      expect(service.current.isPinSet, isFalse);

      // An owner's published shop PIN comes back from the cloud on login.
      await setUpPrefs(_storedPin('4321', shopId: _shop));
      await service.clearShopOwnerPinMode();
      expect(service.current.isPinSet, isFalse);

      await setUpPrefs(_storedPin('1234'));
      await service.clearShopOwnerPinMode();
      expect(service.current.isPinSet, isTrue);
    });
  });

  test('refreshShopPin is a silent no-op without Firebase', () async {
    await setUpPrefs(const {});
    await service.refreshShopPin(_staff, force: true);
    expect(service.current.isPinSet, isFalse);
  });

  test('canManagePinFor rules', () {
    const pin = PinState(loaded: true);
    const inherited = PinState(loaded: true, usesShopOwnerPin: true);
    expect(canManagePinFor(_owner, pin), isTrue);
    expect(canManagePinFor(_owner, inherited), isTrue);
    expect(canManagePinFor(_staff, pin), isFalse);
    expect(canManagePinFor(_staffPending, pin), isFalse);
    expect(canManagePinFor(AccountState.firebaseDown, pin), isTrue);
    expect(canManagePinFor(AccountState.firebaseDown, inherited), isFalse);
  });

  group('wrong-PIN lockout', () {
    test('free attempts, then escalating waits', () {
      expect(
          PinService.lockoutAfter(PinService.freeAttempts - 1), Duration.zero);
      expect(PinService.lockoutAfter(PinService.freeAttempts),
          const Duration(seconds: 30));
      expect(PinService.lockoutAfter(PinService.freeAttempts + 1),
          const Duration(minutes: 1));
      expect(PinService.lockoutAfter(PinService.freeAttempts + 10),
          const Duration(minutes: 15));
    });

    test(
        'locks after repeated failures, survives a restart, resets on '
        'success', () async {
      await setUpPrefs(_storedPin('1234'));
      account = AccountState.firebaseDown;
      var now = DateTime(2026, 12, 10, 9);
      service.debugNow = () => now;
      for (var i = 0; i < PinService.freeAttempts; i++) {
        expect(await service.verifyPin('0000'), isFalse);
      }
      expect(service.lockedFor(), const Duration(seconds: 30));
      // Even the right PIN is refused while locked.
      expect(await service.verifyPin('1234'), isFalse);

      // A restart keeps the lock.
      service.resetForTest();
      account = AccountState.firebaseDown;
      service.debugNow = () => now;
      await service.load();
      expect(service.lockedFor(), greaterThan(Duration.zero));

      now = now.add(const Duration(seconds: 31));
      expect(service.lockedFor(), Duration.zero);
      expect(await service.verifyPin('1234'), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('pin_failed_count'), isNull);
    });

    test('a clock moved back restarts the wait from the step length', () async {
      await setUpPrefs(_storedPin('1234'));
      account = AccountState.firebaseDown;
      var now = DateTime(2026, 12, 10, 9);
      service.debugNow = () => now;
      for (var i = 0; i < PinService.freeAttempts; i++) {
        expect(await service.verifyPin('0000'), isFalse);
      }
      expect(service.lockedFor(), const Duration(seconds: 30));

      // The network corrects a clock that ran 6 hours ahead.
      now = now.subtract(const Duration(hours: 6));
      expect(service.lockedFor(), const Duration(seconds: 30));
      now = now.add(const Duration(seconds: 10));
      expect(service.lockedFor(), const Duration(seconds: 20));
      now = now.add(const Duration(seconds: 21));
      expect(service.lockedFor(), Duration.zero);
      expect(await service.verifyPin('1234'), isTrue);
    });
  });

  group('a PIN change keeps an unlocked session', () {
    const changed = ShopPinFetchResult.found(
      ShopPinConfig(pin: '9999', preferences: {'login': true}),
    );

    test('owner changing the PIN stays unlocked', () async {
      await setUpPrefs(_storedPin('1234', shopId: _shop));
      account = _owner;
      expect(await service.verifyPin('1234'), isTrue);
      expect(await service.updatePin('5555'), isTrue);
      expect(service.current.sessionVerified, isTrue);
      expect(await service.getStoredPin(), '5555');
    });

    test('staff importing a changed PIN mid-sale stay unlocked', () async {
      await setUpPrefs(_storedPin('4321', inherited: true, shopId: _shop));
      account = _staff;
      expect(await service.verifyPin('4321'), isTrue);
      await service.applyRemoteShopPin(_staff, changed);
      expect(await service.getStoredPin(), '9999');
      expect(service.current.sessionVerified, isTrue);
    });

    test('another owner phone adopting the cloud PIN stays unlocked', () async {
      await setUpPrefs(_storedPin('1234', shopId: _shop));
      account = _owner;
      expect(await service.verifyPin('1234'), isTrue);
      await service.applyRemoteShopPin(_owner, changed);
      expect(await service.getStoredPin(), '9999');
      expect(service.current.sessionVerified, isTrue);
    });

    test('a locked device stays locked and needs the new PIN', () async {
      await setUpPrefs(_storedPin('4321', inherited: true, shopId: _shop));
      account = _staff;
      await service.applyRemoteShopPin(_staff, changed);
      expect(service.current.sessionVerified, isFalse);
      expect(await service.verifyPin('4321'), isFalse);
      expect(await service.verifyPin('9999'), isTrue);
    });
  });

  group('PinFeatures catalogue', () {
    test('every key is unique and has a default', () {
      final keys = [
        for (final g in PinFeatures.groups) ...g.keys,
      ];
      expect(keys.toSet().length, keys.length);
      expect(PinFeatures.defaults.keys.toSet(), keys.toSet());
    });

    test('Settings, Change PIN and Clear All Data can never be hidden', () {
      for (final key in [
        PinKeys.settings,
        PinKeys.changePin,
        PinKeys.clearAllData,
      ]) {
        expect(PinFeatures.groupOf(key).canHide, isFalse, reason: key);
      }
    });

    test('admin can force only features with guarded actions', () {
      expect(PinService.forceableFeatures, {
        FeatureKey.sales,
        FeatureKey.inventoryEdit,
        FeatureKey.reports,
        FeatureKey.cloudSync,
      });
    });
  });
}
