import 'dart:convert';

import 'package:alex/models/license_policy.dart';
import 'package:alex/providers/license_provider.dart';
import 'package:alex/routing/gate.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:alex/ui/widgets/main_scaffold.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> loadPin({Map<String, bool> hidden = const {}}) async {
    SharedPreferences.setMockInitialValues({
      'user_pin': '1234',
      'pin_is_set': true,
      'pin_preferences': jsonEncode({
        'login': false,
        for (final key in hidden.keys) PinState.visibleKey(key): !hidden[key]!,
      }),
    });
    PinService.instance.resetForTest();
    await PinService.instance.load();
  }

  tearDown(() => PinService.instance.resetForTest());

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    ShellTab tab = ShellTab.sales,
    LicensePolicy policy = LicensePolicy.unrestricted,
    ThemeData? theme,
  }) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(size);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [currentLicensePolicyProvider.overrideWithValue(policy)],
        child: MaterialApp(
          theme: theme ?? AppTheme.lightTheme,
          home: MainScaffold(
            currentTab: tab,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
  }

  List<String> labels(WidgetTester tester) => tester
      .widget<NavigationBar>(find.byType(NavigationBar))
      .destinations
      .map((d) => (d as NavigationDestination).label)
      .toList();

  testWidgets('uses bottom navigation on compact widths', (tester) async {
    await pump(tester);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
    expect(labels(tester), ['Sales', 'Inventory', 'Reports', 'More']);
  });

  testWidgets('uses compact rail on medium widths', (tester) async {
    await pump(tester, size: const Size(900, 900));
    final rail = tester.widget<NavigationRail>(find.byType(NavigationRail));
    expect(rail.extended, isFalse);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('uses extended rail on large widths', (tester) async {
    await pump(tester, size: const Size(1280, 900), theme: AppTheme.darkTheme);
    final rail = tester.widget<NavigationRail>(find.byType(NavigationRail));
    expect(rail.extended, isTrue);
    expect(find.byType(NavigationBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hides Reports when the license policy disables it',
      (tester) async {
    await pump(
      tester,
      policy: const LicensePolicy(
        shopFlags: {FeatureKey.reports: false},
      ),
    );
    expect(labels(tester), ['Sales', 'Inventory', 'More']);
  });

  testWidgets('hidden tabs never show, not even on the first frame',
      (tester) async {
    await loadPin(hidden: {'reports': true, 'viewFinancialReports': true, 'viewInventoryReports': true});
    await pump(tester);
    // No pumpAndSettle: the first frame already reflects the preferences.
    expect(labels(tester), ['Sales', 'Inventory', 'More']);
  });

  testWidgets('drops the bar when only one tab is left', (tester) async {
    // Sales and Inventory hidden by preferences, Reports off by policy:
    // only More remains (it can never be hidden), and a one-item
    // NavigationBar would assert.
    await loadPin(hidden: {
      for (final key in [
        'createSale',
        'viewSalesHistory',
        'editReceipt',
        'deleteReceipt',
        'applyDiscount',
        'addProduct',
        'editProduct',
        'deleteProduct',
        'viewProductDetails',
        'scanBarcode',
        'adjustStock',
      ])
        key: true,
    });
    const policy = LicensePolicy(shopFlags: {FeatureKey.reports: false});
    for (final size in const [Size(390, 844), Size(1280, 900)]) {
      await pump(tester, size: size, policy: policy);
      expect(tester.takeException(), isNull);
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.byType(NavigationRail), findsNothing);
    }
  });

  testWidgets('highlights the tab of the current route', (tester) async {
    await pump(tester, tab: ShellTab.inventory);
    final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(bar.selectedIndex, 1);
  });

  testWidgets('highlights nothing when the current tab is hidden',
      (tester) async {
    await loadPin(hidden: {'reports': true, 'viewFinancialReports': true, 'viewInventoryReports': true});
    await pump(tester, size: const Size(900, 900), tab: ShellTab.reports);
    final rail = tester.widget<NavigationRail>(find.byType(NavigationRail));
    expect(rail.selectedIndex, isNull);
  });
}
