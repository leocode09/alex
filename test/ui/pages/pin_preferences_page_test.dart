import 'package:alex/models/account_state.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/services/shop_device_registry.dart';
import 'package:alex/ui/pages/auth/pin_preferences_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The owner picks whose PIN settings to edit; the staff settings never
/// reach the owner's phone.
void main() {
  const owner = AccountState(
    stage: AccountStage.approved,
    shopId: 'shop-1',
    role: AccountRole.owner,
  );
  final service = PinService.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    service.resetForTest();
    service.debugAccountOverride = () => owner;
    service.debugInstallId = () async => 'owner-phone';
    ShopDeviceRegistry.debugLoad = (_) async => [
          const ShopDevice(
            id: 'owner-phone',
            memberName: 'Leo',
            owner: true,
            model: 'samsung SM-F926N (Android 14)',
          ),
          ShopDevice(
            id: 'phone-b',
            memberName: 'Aline',
            model: 'samsung SM-A155F (Android 14)',
            lastSeenAt: DateTime.now(),
          ),
          const ShopDevice(id: 'gone', memberName: 'Removed', member: false),
        ];
  });

  tearDown(() {
    service.resetForTest();
    ShopDeviceRegistry.debugLoad = null;
  });

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: const PinPreferencesPage(),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    final f = find.widgetWithText(SwitchListTile, text);
    await tester.ensureVisible(f);
    await tester.pumpAndSettle();
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, String id) async {
    await tester.tap(find.byKey(const ValueKey('pin-target')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('pin-target-$id')));
    await tester.pumpAndSettle();
  }

  testWidgets('opens on the staff settings, which never change this phone',
      (tester) async {
    await pumpPage(tester);
    expect(find.text('All staff phones'), findsOneWidget);

    await tapText(tester, 'Show the Reports tab');
    await save(tester);

    expect(
      service.layout.staffDefault[PinState.visibleKey(PinKeys.reports)],
      isFalse,
    );
    expect(service.current.isFeatureVisible(PinKeys.reports), isTrue);
  });

  testWidgets('the owner decides each stock receipt action for staff',
      (tester) async {
    await pumpPage(tester);
    await tapText(tester, 'Edit stock receipts');
    await tapText(tester, 'Add Came in');
    await save(tester);

    final staff = service.layout.staffDefault;
    expect(staff[PinKeys.editStockReceipt], isTrue);
    expect(staff[PinKeys.receiveStock], isTrue);
    for (final key in [
      PinKeys.viewStockReceipts,
      PinKeys.countStock,
      PinKeys.deleteStockReceipt,
      PinKeys.viewDaySales,
    ]) {
      expect(staff[key], isFalse, reason: key);
    }
    expect(service.current.preferences[PinKeys.editStockReceipt], isFalse);
  });

  testWidgets('lists the shop phones and gives one its own settings',
      (tester) async {
    await pumpPage(tester);
    await tester.tap(find.byKey(const ValueKey('pin-target')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pin-target-phone-b')), findsOneWidget);
    // A removed member's phone without settings of its own is left out.
    expect(find.byKey(const ValueKey('pin-target-gone')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('pin-target-phone-b')));
    await tester.pumpAndSettle();
    expect(find.text('Aline'), findsOneWidget);

    // Following the staff settings: nothing to change until it has its own.
    final deleteTile = find.widgetWithText(SwitchListTile, 'Delete receipts');
    expect(tester.widget<SwitchListTile>(deleteTile).onChanged, isNull);

    await tapText(tester, 'Own settings');
    await tapText(tester, 'Delete receipts');
    await save(tester);

    final own = service.layout.devices['phone-b'];
    expect(own, isNotNull);
    expect(own!.preferences[PinKeys.deleteReceipt], isTrue);
    expect(own.name, 'Aline · samsung SM-A155F (Android 14)');
    expect(service.layout.staffDefault[PinKeys.deleteReceipt], isNot(true));
    expect(service.current.preferences[PinKeys.deleteReceipt], isFalse);
  });

  testWidgets('this phone takes only the settings chosen for it',
      (tester) async {
    await pumpPage(tester);
    await choose(tester, 'owner-phone');
    expect(find.text('This phone'), findsOneWidget);

    await tapText(tester, 'Own settings');
    await tapText(tester, 'Show the Reports tab');
    await save(tester);

    expect(service.current.isFeatureVisible(PinKeys.reports), isFalse);
    expect(service.layout.hasOwn('owner-phone'), isTrue);
    expect(
      service.layout.staffDefault[PinState.visibleKey(PinKeys.reports)],
      isNot(false),
    );
  });
}
