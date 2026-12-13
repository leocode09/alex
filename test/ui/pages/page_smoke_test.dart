import 'package:alex/models/account_state.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/providers/account_provider.dart';
import 'package:alex/providers/expense_provider.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/providers/sale_provider.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/ui/pages/auth/pin_entry_page.dart';
import 'package:alex/ui/pages/auth/pin_preferences_page.dart';
import 'package:alex/ui/pages/auth/pin_setup_page.dart';
import 'package:alex/ui/pages/auth/shop_pin_waiting_page.dart';
import 'package:alex/ui/pages/categories/category_management_page.dart';
import 'package:alex/ui/pages/customers/customers_page.dart';
import 'package:alex/ui/pages/customers/customer_profile_page.dart';
import 'package:alex/ui/pages/hardware/printer_page.dart';
import 'package:alex/ui/pages/inventory/inventory_page.dart';
import 'package:alex/ui/pages/products/add_edit_product_page.dart';
import 'package:alex/ui/pages/onboarding/account_login_page.dart';
import 'package:alex/ui/pages/products/product_catalog_page.dart';
import 'package:alex/ui/pages/products/product_details_page.dart';
import 'package:alex/ui/pages/reports/reports_page.dart';
import 'package:alex/ui/pages/sales/receipt_preview_page.dart';
import 'package:alex/ui/pages/sales/sales_page.dart';
import 'package:alex/ui/pages/security/time_lock_page.dart';
import 'package:alex/ui/pages/settings/bonus_rule_page.dart';
import 'package:alex/ui/pages/settings/help_center_page.dart';
import 'package:alex/ui/pages/settings/settings_page.dart';
import 'package:alex/ui/pages/team/team_management_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Every real page renders in both themes without throwing. Each page is
/// pumped in its own test with a fresh ProviderScope over empty local
/// storage (no Firebase: the account has no shop).
void main() {
  final pages = <String, Widget Function()>{
    'Settings': () => const SettingsPage(),
    'Product catalog': () => const ProductCatalogPage(),
    'Add product': () => const AddEditProductPage(),
    'Product details': () => const ProductDetailsPage(productId: 'missing'),
    'Restock & Variance': () => const InventoryPage(),
    'Categories': () => const CategoryManagementPage(),
    'Customers': () => const CustomersPage(),
    'Customer profile': () => const CustomerProfilePage(customerId: '1'),
    'Reports': () => const ReportsPage(),
    'Bonus rule': () => const BonusRulePage(),
    'Help center': () => const HelpCenterPage(),
    'Printer and receipt': () => const PrinterPage(),
    'PIN entry': () => const PinEntryPage(),
    'PIN setup': () => const PinSetupPage(),
    'PIN preferences': () => const PinPreferencesPage(),
    'Time tamper': () => const TimeLockPage(hasPin: true),
    'Sales': () => const SalesPage(),
    'Receipt (cloud archive)': () => ReceiptPreviewPage(
          readOnly: true,
          sale: Sale(
            id: 'sale-0001',
            items: [
              SaleItem(
                productId: 'p1',
                productName: 'Rice',
                quantity: 2,
                price: 3,
                costPrice: 2,
              ),
            ],
            total: 6,
            paymentMethod: kPaymentPayLater,
            amountPaid: 0,
            customerId: 'c1',
            customerNameSnapshot: 'Aline',
            employeeId: 'till',
            createdAt: DateTime(2026, 12, 1),
          ),
        ),
    // Account pages: with no linked shop they render their local states
    // and never attach Firestore listeners.
    'Account login': () => const AccountLoginPage(),
    'Shop PIN waiting': () => const ShopPinWaitingPage(),
    'Team management': () => const TeamManagementPage(),
  };

  const owner = AccountState(
    stage: AccountStage.approved,
    role: AccountRole.owner,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PinService.instance.resetForTest();
    // PIN pages check management rights against the account service.
    PinService.instance.debugAccountOverride = () => owner;
  });
  tearDown(() {
    PinService.instance.resetForTest();
    PinService.instance.debugAccountOverride = null;
  });

  for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
    for (final entry in pages.entries) {
      testWidgets('${entry.key} renders (${theme.brightness.name})',
          (tester) async {
        await tester.binding.setSurfaceSize(const Size(1200, 2400));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              currentAccountStateProvider.overrideWithValue(owner),
              salesProvider.overrideWith((ref) async => const []),
              productsProvider.overrideWith((ref) async => const []),
              expensesProvider.overrideWith((ref) async => const []),
            ],
            child: MaterialApp(theme: theme, home: entry.value()),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 300));

        expect(tester.takeException(), isNull);
        expect(find.byType(Scaffold), findsWidgets);

        // Unmount so page timers and listeners are disposed in this test.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      });
    }
  }
}
