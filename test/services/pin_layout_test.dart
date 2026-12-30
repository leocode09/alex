import 'dart:convert';

import 'package:alex/models/account_state.dart';
import 'package:alex/services/pin_layout.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/services/shop_pin_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Each phone gets its own PIN settings (1.0.32): staff phones follow the
/// staff settings unless the owner gave them their own, and the owner's
/// phone never follows the staff settings.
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

final _hideReports = {PinState.visibleKey(PinKeys.reports): false};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final service = PinService.instance;
  var account = AccountState.unknown;
  var deviceId = 'phone-a';

  Future<void> setUpPrefs(Map<String, Object> values) async {
    SharedPreferences.setMockInitialValues(values);
    service.resetForTest();
    service.debugAccountOverride = () => account;
    service.debugInstallId = () async => deviceId;
    ShopPinService().resetForTest();
    await service.load();
  }

  /// A restart: memory dropped, storage kept.
  Future<void> restart() async {
    service.resetForTest();
    service.debugAccountOverride = () => account;
    service.debugInstallId = () async => deviceId;
    await service.load();
  }

  Map<String, Object> storedPin(String pin, Map<String, bool> preferences) => {
        'user_pin': pin,
        'pin_is_set': true,
        'pin_shop_id': _shop,
        'pin_preferences': jsonEncode(preferences),
      };

  tearDown(() {
    service.resetForTest();
    account = AccountState.unknown;
    deviceId = 'phone-a';
  });

  // The owner hides Reports from staff, asks the PIN for every sale, and
  // gives phone-b (the manager's) its own settings.
  final config = ShopPinConfig(
    pin: '4321',
    preferences: {..._hideReports, PinKeys.createSale: true},
    devices: const {
      'phone-b': DevicePinSettings(
        name: 'Aline · SM-A155F',
        preferences: {PinKeys.createSale: false},
      ),
      'owner-phone': DevicePinSettings(
        preferences: {PinKeys.login: false},
      ),
    },
  );

  group('stock receipts (1.2.1)', () {
    const stock = [
      PinKeys.countStock,
      PinKeys.receiveStock,
      PinKeys.editStockReceipt,
      PinKeys.deleteStockReceipt,
    ];

    test('settings from before keep what they locked', () {
      final locked = completePinPreferences({PinKeys.adjustStock: true});
      for (final key in stock) {
        expect(locked[key], isTrue, reason: key);
      }
      expect(locked[PinKeys.viewStockReceipts], isFalse);
      expect(locked[PinKeys.viewDaySales], isFalse);

      final deletes = completePinPreferences({PinKeys.deleteReceipt: true});
      expect(deletes[PinKeys.deleteStockReceipt], isTrue);
      expect(deletes[PinKeys.editStockReceipt], isTrue);
      expect(deletes[PinKeys.receiveStock], isFalse);
      expect(
          completePinPreferences(
              {PinKeys.viewSalesHistory: true})[PinKeys.viewDaySales],
          isTrue);
    });

    test('nothing locked before, nothing locked now', () {
      final open = completePinPreferences(const {});
      for (final key in [...stock, PinKeys.viewDaySales]) {
        expect(open[key], isFalse, reason: key);
        expect(open[PinState.visibleKey(key)], isTrue, reason: key);
      }
    });

    test("the owner's own choice wins over the old one", () {
      final chosen = completePinPreferences({
        PinKeys.adjustStock: true,
        PinKeys.receiveStock: false,
      });
      expect(chosen[PinKeys.receiveStock], isFalse);
      expect(chosen[PinKeys.countStock], isTrue);
    });
  });

  group('staff phones', () {
    test('follow the staff settings when they have none of their own',
        () async {
      account = _staff;
      deviceId = 'phone-a';
      await setUpPrefs(const {});
      await service.applyRemoteShopPin(
          _staff, ShopPinFetchResult.found(config));
      expect(service.current.isFeatureVisible(PinKeys.reports), isFalse);
      expect(service.current.preferences[PinKeys.createSale], isTrue);
    });

    test('use their own settings when the owner gave them some', () async {
      account = _staff;
      deviceId = 'phone-b';
      await setUpPrefs(const {});
      await service.applyRemoteShopPin(
          _staff, ShopPinFetchResult.found(config));
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
      expect(service.current.preferences[PinKeys.createSale], isFalse);
      expect(await service.getStoredPin(), '4321');
    });

    test('a phone sent back to the default follows the staff settings again',
        () async {
      account = _staff;
      deviceId = 'phone-b';
      await setUpPrefs(const {});
      await service.applyRemoteShopPin(
          _staff, ShopPinFetchResult.found(config));
      final back = ShopPinConfig(
        pin: config.pin,
        preferences: config.preferences,
        devices: config.layout.withDevice('phone-b', null).devices,
      );
      await service.applyRemoteShopPin(_staff, ShopPinFetchResult.found(back));
      expect(service.current.isFeatureVisible(PinKeys.reports), isFalse);
      expect(service.current.preferences[PinKeys.createSale], isTrue);
    });

    test('the cached shop PIN carries their own settings offline', () async {
      account = _staff;
      deviceId = 'phone-b';
      await setUpPrefs({'shop_pin_config_$_shop': jsonEncode(config.toJson())});
      expect(await service.ensurePinReady(account: _staff), isTrue);
      expect(service.current.preferences[PinKeys.createSale], isFalse);
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
    });
  });

  group("the owner's phone", () {
    test('never follows the staff settings', () async {
      account = _owner;
      deviceId = 'other-owner-phone';
      await setUpPrefs(const {});
      await service.applyRemoteShopPin(
          _owner, ShopPinFetchResult.found(config));
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
      expect(service.current.preferences[PinKeys.createSale], isFalse);
      // The staff settings are kept for editing and publishing.
      expect(service.layout, config.layout);
    });

    test('uses its own settings when it has some', () async {
      account = _owner;
      deviceId = 'owner-phone';
      await setUpPrefs(const {});
      await service.applyRemoteShopPin(
          _owner, ShopPinFetchResult.found(config));
      expect(service.current.requireLoginPin, isFalse);
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
    });

    test('changing the staff settings leaves it alone', () async {
      account = _owner;
      deviceId = 'owner-phone';
      await setUpPrefs(storedPin('1234', const {}));
      expect(await service.verifyPin('1234'), isTrue);

      final staff = service.layout.withStaffDefault({
        ...completePinPreferences(service.layout.staffDefault),
        ..._hideReports,
        PinKeys.deleteReceipt: true,
      });
      expect(await service.updatePinLayout(staff), isTrue);
      expect(service.layout.staffDefault[PinKeys.deleteReceipt], isTrue);
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
      expect(service.current.preferences[PinKeys.deleteReceipt], isFalse);
      expect(service.current.sessionVerified, isTrue);
      // Published with the PIN (retried until the server confirms).
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('pin_publish_pending_shop'), _shop);

      // Survives a restart.
      await restart();
      expect(service.layout.staffDefault[PinKeys.deleteReceipt], isTrue);
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
    });

    test('takes the settings the owner gives it, and back', () async {
      account = _owner;
      deviceId = 'owner-phone';
      await setUpPrefs(storedPin('1234', const {}));

      final own = service.layout.withDevice(
        'owner-phone',
        DevicePinSettings(
          preferences: {...PinLayout.ownerDefault, ..._hideReports},
        ),
      );
      expect(await service.updatePinLayout(own), isTrue);
      expect(service.current.isFeatureVisible(PinKeys.reports), isFalse);

      expect(
        await service.updatePinLayout(own.withDevice('owner-phone', null)),
        isTrue,
      );
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
    });

    test("updatePinPreferences changes only this phone's own settings",
        () async {
      account = _owner;
      deviceId = 'owner-phone';
      await setUpPrefs(storedPin('1234', const {}));
      final before = service.layout.staffDefault;
      expect(
        await service.updatePinPreferences({
          ...service.current.preferences,
          ..._hideReports,
        }),
        isTrue,
      );
      expect(service.current.isFeatureVisible(PinKeys.reports), isFalse);
      expect(service.layout.hasOwn('owner-phone'), isTrue);
      expect(service.layout.staffDefault, before);
    });

    test(
        'an owner phone updated from 1.0.31 moves to full access and keeps '
        'the old shared settings for staff', () async {
      account = _owner;
      deviceId = 'owner-phone';
      // 1.0.31 stored the one shared map, the owner phone included.
      final shared = {
        PinKeys.login: true,
        ..._hideReports,
        PinKeys.createSale: true,
      };
      await setUpPrefs(storedPin('1234', shared));
      expect(service.current.isFeatureVisible(PinKeys.reports), isFalse);

      expect(await service.ensurePinReady(account: _owner), isTrue);
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
      expect(service.current.preferences[PinKeys.createSale], isFalse);
      expect(service.current.requireLoginPin, isTrue);
      expect(service.layout.staffDefault, completePinPreferences(shared));

      // Nothing is lost on the next start.
      await restart();
      expect(service.layout.staffDefault, completePinPreferences(shared));
      await service.ensurePinReady(account: _owner);
      expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
    });

    test('a staff phone updated from 1.0.31 keeps the shared settings',
        () async {
      account = _staff;
      final shared = {PinKeys.login: true, ..._hideReports};
      await setUpPrefs({
        ...storedPin('1234', shared),
        'pin_uses_shop_owner': true,
      });
      expect(await service.ensurePinReady(account: _staff), isTrue);
      expect(service.current.isFeatureVisible(PinKeys.reports), isFalse);
    });
  });

  test('staff cannot change the layout', () async {
    account = _staff;
    await setUpPrefs(const {});
    expect(
      await service.updatePinLayout(
        const PinLayout().withStaffDefault(_hideReports),
      ),
      isFalse,
    );
  });

  test('leaving the shop drops the layout with the PIN', () async {
    account = _staff;
    deviceId = 'phone-b';
    await setUpPrefs(const {});
    await service.applyRemoteShopPin(_staff, ShopPinFetchResult.found(config));
    await service.clearShopOwnerPinMode();
    expect(service.layout, const PinLayout());
    await restart();
    expect(service.layout, const PinLayout());
  });

  group('shop PIN doc', () {
    test('devices round-trip and malformed entries are dropped', () {
      final parsed = ShopPinService.parseConfig({
        'pin': '4321',
        'preferences': {PinKeys.login: true, 'bad': 'yes'},
        'devices': {
          'phone-b': {
            'name': ' Aline ',
            'preferences': {PinKeys.createSale: false, 'odd': 3},
          },
          'broken': 'not a map',
        },
      })!;
      expect(parsed.preferences, {PinKeys.login: true});
      expect(parsed.devices.keys, ['phone-b']);
      expect(parsed.devices['phone-b']!.name, 'Aline');
      expect(
          parsed.devices['phone-b']!.preferences, {PinKeys.createSale: false});
      expect(ShopPinService.parseConfig(parsed.toJson()), parsed);
    });

    test('a doc from before 1.0.32 has no phones of its own', () {
      final parsed = ShopPinService.parseConfig({
        'pin': '4321',
        'preferences': {PinKeys.login: false},
      })!;
      expect(parsed.devices, isEmpty);
      expect(
        parsed.layout.effectiveFor('any', owner: false)[PinKeys.login],
        isFalse,
      );
      expect(
        parsed.layout.effectiveFor('any', owner: true)[PinKeys.login],
        isTrue,
      );
    });
  });
}
