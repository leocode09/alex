import 'services/admin/license_service.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'routing/gate.dart';
import 'ui/design_system/app_route_transitions.dart';

// Widgets
import 'ui/widgets/main_scaffold.dart';

// Auth
import 'ui/pages/auth/clock_check_page.dart';
import 'ui/pages/auth/login_page.dart';
import 'ui/pages/auth/pin_setup_page.dart';
import 'ui/pages/auth/pin_entry_page.dart';
import 'ui/pages/auth/pin_preferences_page.dart';
import 'ui/pages/auth/shop_pin_waiting_page.dart';
import 'ui/pages/auth/splash_page.dart';
import 'providers/pin_unlock_provider.dart';
import 'providers/license_provider.dart';
import 'providers/account_provider.dart';
import 'services/pin_service.dart';
import 'models/license_policy.dart';
import 'models/account_state.dart';
import 'providers/time_tamper_provider.dart';
import 'ui/pages/security/time_tamper_page.dart';
import 'ui/pages/security/license_locked_page.dart';

// Onboarding (business approval)
import 'ui/pages/onboarding/account_login_page.dart';
import 'ui/pages/onboarding/account_register_page.dart';
import 'ui/pages/onboarding/onboarding_page.dart';
import 'ui/pages/onboarding/create_business_page.dart';
import 'ui/pages/onboarding/join_business_page.dart';
import 'ui/pages/onboarding/pending_approval_page.dart';
import 'ui/pages/team/team_management_page.dart';

// Admin
import 'ui/pages/admin/admin_login_page.dart';
import 'ui/pages/admin/admin_shell_page.dart';
import 'ui/pages/admin/admin_shop_detail_page.dart';
import 'ui/pages/admin/admin_device_detail_page.dart';

// Sales
import 'ui/pages/sales/sales_page.dart';

// Products
import 'ui/pages/products/product_catalog_page.dart';
import 'ui/pages/products/product_details_page.dart';
import 'ui/pages/products/add_edit_product_page.dart';

// Categories
import 'ui/pages/categories/category_management_page.dart';

// Inventory
import 'ui/pages/inventory/inventory_page.dart';
import 'ui/pages/inventory/stock_sheet_page.dart';

// Customers
import 'ui/pages/customers/customer_list_page.dart';
import 'ui/pages/customers/customer_management_page.dart';
import 'ui/pages/customers/customer_profile_page.dart';

// Reports
import 'ui/pages/reports/reports_page.dart';

// Employees
import 'ui/pages/employees/employee_list_page.dart';
import 'ui/pages/employees/employee_profile_page.dart';

// Stores
import 'ui/pages/stores/stores_page.dart';
import 'ui/pages/stores/store_details_page.dart';

// Settings
import 'ui/pages/settings/settings_page.dart';
import 'ui/pages/settings/help_center_page.dart';
import 'ui/pages/settings/about_page.dart';
import 'ui/pages/settings/bonus_rule_page.dart';
import 'ui/pages/lan/lan_manager_page.dart';
import 'ui/pages/cloud/cloud_sync_page.dart';

// Hardware
import 'ui/pages/hardware/hardware_setup_page.dart';

// Promotions
import 'ui/pages/promotions/promotions_page.dart';

// Notifications
import 'ui/pages/notifications/notifications_page.dart';

// Share App (download QR)
import 'ui/pages/share/share_app_page.dart';

// Navigation state key
final _rootNavigatorKey = GlobalKey<NavigatorState>();
final _shellNavigatorKey = GlobalKey<NavigatorState>();

GoRoute _animatedRoute({
  required String path,
  String? name,
  GoRouterRedirect? redirect,
  Widget Function(BuildContext context, GoRouterState state)? builder,
  List<RouteBase> routes = const <RouteBase>[],
}) {
  return GoRoute(
    path: path,
    name: name,
    redirect: redirect,
    routes: routes,
    pageBuilder: builder == null
        ? null
        : (context, state) => AppRouteTransitions.build(
              state: state,
              child: builder(context, state),
            ),
  );
}

// Helper to get current index based on location
int _getCurrentIndex(String location) {
  if (location.startsWith('/sales')) return 0;
  if (location.startsWith('/products') || location.startsWith('/product')) {
    return 1;
  }
  if (location.startsWith('/reports')) return 2;
  if (location.startsWith('/settings') ||
      location.startsWith('/lan') ||
      location.startsWith('/cloud-sync') ||
      location.startsWith('/inventory') ||
      location.startsWith('/customers') ||
      location.startsWith('/customer') ||
      location.startsWith('/employees') ||
      location.startsWith('/employee') ||
      location.startsWith('/stores') ||
      location.startsWith('/store') ||
      location.startsWith('/hardware') ||
      location.startsWith('/promotions') ||
      location.startsWith('/notifications') ||
      location.startsWith('/share-app') ||
      location.startsWith('/help') ||
      location.startsWith('/about')) {
    return 3;
  }
  return 0;
}

/// The app router. Built once: every gate input is read synchronously at
/// redirect time (see [resolveRedirect]) and changes re-run the redirect
/// through [GoRouter.refreshListenable] instead of rebuilding the router
/// (which would reset navigation to the initial location).
final routerProvider = Provider<GoRouter>((ref) {
  final pinService = PinService();

  final gateInputs = ValueNotifier<int>(0);
  void refreshGate() => gateInputs.value = gateInputs.value + 1;

  ref.listen<AccountState>(currentAccountStateProvider, (prev, next) {
    // A different (or no) user: the previous user's PIN unlock must not
    // carry over (e.g. Firebase signed the session out by itself).
    if (prev != null &&
        (prev.uid != next.uid || next.stage == AccountStage.signedOut)) {
      pinService.clearSessionVerified();
      // Deferred: never modify another provider while one is notifying.
      Future.microtask(() {
        if (ref.read(pinUnlockedProvider)) {
          ref.read(pinUnlockedProvider.notifier).state = false;
        }
      });
    }
    refreshGate();
    // Local-only reconciliation (adopt a cached shop PIN, drop a PIN
    // inherited from another shop). The network part is the sync
    // coordinator's PinService.refreshShopPin.
    unawaited(pinService.ensurePinReady(account: next));
  });
  ref.listen<LicensePolicy>(currentLicensePolicyProvider, (_, __) {
    refreshGate();
  });
  // The service re-emits an unchanged policy when a licence expiry passes
  // (the value provider above would swallow it); re-run the gate then too.
  final policyTicks = LicenseService().watch().listen((_) => refreshGate());
  ref.onDispose(policyTicks.cancel);
  ref.listen<bool>(pinUnlockedProvider, (_, __) => refreshGate());
  ref.listen<TimeTamperStatus?>(timeTamperProvider, (_, __) => refreshGate());

  // Read the stored PIN state into memory once; the gate shows the
  // splash page until it is loaded (PinService.state then notifies).
  unawaited(pinService.ensurePinReady(
    account: ref.read(currentAccountStateProvider),
  ));

  GateSnapshot snapshot() {
    final policy = ref.read(currentLicensePolicyProvider);
    return GateSnapshot(
      account: ref.read(currentAccountStateProvider),
      pin: pinService.current,
      licenseBlocked: policy.blockReason() != null,
      reportsEnabled: policy.isFeatureEnabled(FeatureKey.reports),
      cloudSyncEnabled: policy.isFeatureEnabled(FeatureKey.cloudSync),
      sessionUnlocked: ref.read(pinUnlockedProvider),
      timeTampered: ref.read(timeTamperProvider) != null,
    );
  }

  final router = GoRouter(
    navigatorKey: _rootNavigatorKey,
    initialLocation: '/',
    refreshListenable: Listenable.merge([gateInputs, pinService.state]),
    redirect: (context, state) => resolveRedirect(snapshot(), state.uri),
    routes: [
      // Neutral boot screen while account / PIN state is restored.
      _animatedRoute(
        path: '/splash',
        name: 'splash',
        builder: (context, state) => const SplashPage(),
      ),

      // Time tamper lock: PIN verification when this device has a PIN,
      // otherwise "fix the clock and continue".
      _animatedRoute(
        path: '/time-lock',
        name: 'time-lock',
        builder: (context, state) => ValueListenableBuilder<PinState>(
          valueListenable: PinService().state,
          builder: (context, pin, _) =>
              pin.isPinSet ? const TimeTamperPage() : const ClockCheckPage(),
        ),
      ),

      // License lock (admin remotely disabled / expired / blocked).
      _animatedRoute(
        path: '/license-locked',
        name: 'license-locked',
        builder: (context, state) => const LicenseLockedPage(),
      ),

      // Account login / register (phone + password identity).
      _animatedRoute(
        path: '/account-login',
        name: 'account-login',
        builder: (context, state) => const AccountLoginPage(),
      ),
      _animatedRoute(
        path: '/account-register',
        name: 'account-register',
        builder: (context, state) => const AccountRegisterPage(),
      ),

      // Business approval workflow (account onboarding).
      _animatedRoute(
        path: '/onboarding',
        name: 'onboarding',
        builder: (context, state) => const OnboardingPage(),
        routes: [
          _animatedRoute(
            path: 'create-business',
            name: 'onboarding-create-business',
            builder: (context, state) => const CreateBusinessPage(),
          ),
          _animatedRoute(
            path: 'join-business',
            name: 'onboarding-join-business',
            builder: (context, state) => const JoinBusinessPage(),
          ),
        ],
      ),
      _animatedRoute(
        path: '/pending-approval',
        name: 'pending-approval',
        builder: (context, state) => const PendingApprovalPage(),
      ),

      // Admin login (hidden entry from settings long-press).
      _animatedRoute(
        path: '/admin-login',
        name: 'admin-login',
        builder: (context, state) => const AdminLoginPage(),
      ),

      // Admin shell (Shops + Devices tabs) + detail pages.
      _animatedRoute(
        path: '/admin',
        name: 'admin',
        redirect: (context, state) => '/admin/shops',
      ),
      // Legacy dashboard link.
      _animatedRoute(
        path: '/admin/dashboard',
        redirect: (context, state) => '/admin/shops',
      ),
      _animatedRoute(
        path: '/admin/shops',
        name: 'admin-shops',
        builder: (context, state) => AdminShellPage(
          section: AdminShellSection.shops,
          filter: state.uri.queryParameters['filter'],
        ),
      ),
      _animatedRoute(
        path: '/admin/shops/:id',
        name: 'admin-shop-detail',
        builder: (context, state) {
          final id = state.pathParameters['id']!;
          return AdminShopDetailPage(shopId: id);
        },
      ),
      _animatedRoute(
        path: '/admin/devices',
        name: 'admin-devices',
        builder: (context, state) => AdminShellPage(
          section: AdminShellSection.devices,
          filter: state.uri.queryParameters['filter'],
        ),
      ),
      _animatedRoute(
        path: '/admin/devices/:id',
        name: 'admin-device-detail',
        builder: (context, state) {
          final id = state.pathParameters['id']!;
          return AdminDeviceDetailPage(installId: id);
        },
      ),

      // PIN Setup (first time)
      _animatedRoute(
        path: '/pin-setup',
        name: 'pin-setup',
        builder: (context, state) => PinSetupPage(
          isChangingPin: state.uri.queryParameters['mode'] == 'change',
        ),
      ),

      _animatedRoute(
        path: '/shop-pin-waiting',
        name: 'shop-pin-waiting',
        builder: (context, state) => const ShopPinWaitingPage(),
      ),

      // PIN Preferences
      _animatedRoute(
        path: '/pin-preferences',
        name: 'pin-preferences',
        builder: (context, state) => const PinPreferencesPage(),
      ),

      // PIN Entry
      _animatedRoute(
        path: '/pin-entry',
        name: 'pin-entry',
        builder: (context, state) => PinEntryPage(
          title: 'Welcome Back',
          subtitle: 'Enter your PIN to continue',
          canGoBack: false,
          popOnSuccess: false,
          onSuccess: () async {
            ref.read(pinUnlockedProvider.notifier).state = true;
            if (context.mounted) {
              context.go('/sales');
            }
          },
        ),
      ),

      // Auth (no bottom bar)
      _animatedRoute(
        path: '/',
        name: 'login',
        builder: (context, state) => const LoginPage(),
      ),

      // Main app with persistent bottom navigation
      ShellRoute(
        navigatorKey: _shellNavigatorKey,
        builder: (context, state, child) {
          return MainScaffold(
            currentIndex: _getCurrentIndex(state.uri.path),
            child: child,
          );
        },
        routes: [
          // Legacy Money / Dashboard routes → Sales
          _animatedRoute(
            path: '/money',
            redirect: (context, state) => '/sales',
          ),
          _animatedRoute(
            path: '/dashboard',
            redirect: (context, state) => '/sales',
          ),

          // Sales
          _animatedRoute(
            path: '/sales',
            name: 'sales',
            builder: (context, state) => const SalesPage(),
          ),

          // Products
          _animatedRoute(
            path: '/products',
            name: 'products',
            builder: (context, state) => const ProductCatalogPage(),
            routes: [
              _animatedRoute(
                path: 'add',
                name: 'add-product',
                builder: (context, state) {
                  final initialName = state.uri.queryParameters['name'];
                  return AddEditProductPage(initialName: initialName);
                },
              ),
              _animatedRoute(
                path: ':id',
                name: 'product-details',
                builder: (context, state) {
                  final id = state.pathParameters['id']!;
                  return ProductDetailsPage(productId: id);
                },
              ),
              _animatedRoute(
                path: 'edit/:id',
                name: 'edit-product',
                builder: (context, state) {
                  final id = state.pathParameters['id']!;
                  return AddEditProductPage(productId: id);
                },
              ),
            ],
          ),

          // Product routes (singular for compatibility)
          // Note: Literal paths must come before parameterized paths
          _animatedRoute(
            path: '/product/add',
            name: 'add-product-alt',
            builder: (context, state) {
              final initialName = state.uri.queryParameters['name'];
              return AddEditProductPage(initialName: initialName);
            },
          ),
          _animatedRoute(
            path: '/product/edit/:id',
            name: 'edit-product-alt',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              return AddEditProductPage(productId: id);
            },
          ),
          _animatedRoute(
            path: '/product/:id',
            name: 'product-details-alt',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              return ProductDetailsPage(productId: id);
            },
          ),

          // Reports
          _animatedRoute(
            path: '/reports',
            name: 'reports',
            builder: (context, state) => const ReportsPage(),
          ),

          // Settings & More
          _animatedRoute(
            path: '/settings',
            name: 'settings',
            builder: (context, state) => const SettingsPage(),
            routes: [
              _animatedRoute(
                path: 'bonus-rule',
                name: 'settings-bonus-rule',
                builder: (context, state) => const BonusRulePage(),
              ),
            ],
          ),

          // Team / staff management (owner-only view of pending and
          // approved staff requests for the current business).
          _animatedRoute(
            path: '/team',
            name: 'team',
            builder: (context, state) => const TeamManagementPage(),
          ),

          // LAN Manager
          _animatedRoute(
            path: '/lan',
            name: 'lan',
            builder: (context, state) => const LanManagerPage(),
          ),

          // Cloud sync (Firestore backup + live two-way sync)
          _animatedRoute(
            path: '/cloud-sync',
            name: 'cloud-sync',
            builder: (context, state) => const CloudSyncPage(),
          ),

          // Inventory
          _animatedRoute(
            path: '/inventory',
            name: 'inventory',
            builder: (context, state) => const InventoryPage(),
          ),
          _animatedRoute(
            path: '/inventory/stock-sheet',
            name: 'stock-sheet',
            builder: (context, state) => const StockSheetPage(),
          ),

          // Categories Management
          _animatedRoute(
            path: '/categories',
            name: 'categories',
            builder: (context, state) => const CategoryManagementPage(),
          ),

          // Customers
          _animatedRoute(
            path: '/customers',
            name: 'customers',
            builder: (context, state) => const CustomerListPage(),
            routes: [
              _animatedRoute(
                path: 'manage',
                name: 'customer-management',
                builder: (context, state) => const CustomerManagementPage(),
              ),
              _animatedRoute(
                path: ':id',
                name: 'customer-profile',
                builder: (context, state) {
                  final id = state.pathParameters['id']!;
                  return CustomerProfilePage(customerId: id);
                },
              ),
            ],
          ),
          _animatedRoute(
            path: '/customer/:id',
            name: 'customer-profile-alt',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              return CustomerProfilePage(customerId: id);
            },
          ),

          // Employees
          _animatedRoute(
            path: '/employees',
            name: 'employees',
            builder: (context, state) => const EmployeeListPage(),
            routes: [
              _animatedRoute(
                path: ':id',
                name: 'employee-profile',
                builder: (context, state) {
                  final id = state.pathParameters['id']!;
                  return EmployeeProfilePage(employeeId: id);
                },
              ),
            ],
          ),
          _animatedRoute(
            path: '/employee/:id',
            name: 'employee-profile-alt',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              return EmployeeProfilePage(employeeId: id);
            },
          ),

          // Stores
          _animatedRoute(
            path: '/stores',
            name: 'stores',
            builder: (context, state) => const StoresPage(),
            routes: [
              _animatedRoute(
                path: ':id',
                name: 'store-details',
                builder: (context, state) {
                  final id = state.pathParameters['id']!;
                  return StoreDetailsPage(storeId: id);
                },
              ),
            ],
          ),
          _animatedRoute(
            path: '/store/:id',
            name: 'store-details-alt',
            builder: (context, state) {
              final id = state.pathParameters['id']!;
              return StoreDetailsPage(storeId: id);
            },
          ),

          // Hardware
          _animatedRoute(
            path: '/hardware',
            name: 'hardware',
            builder: (context, state) => const HardwareSetupPage(),
          ),

          // Promotions
          _animatedRoute(
            path: '/promotions',
            name: 'promotions',
            builder: (context, state) => const PromotionsPage(),
          ),

          // Notifications
          _animatedRoute(
            path: '/notifications',
            name: 'notifications',
            builder: (context, state) => const NotificationsPage(),
          ),

          // Share App (QR code to download on another device)
          _animatedRoute(
            path: '/share-app',
            name: 'share-app',
            builder: (context, state) => const ShareAppPage(),
          ),

          // Help Center and About (under "More")
          _animatedRoute(
            path: '/help',
            name: 'help',
            builder: (context, state) => const HelpCenterPage(),
          ),
          _animatedRoute(
            path: '/about',
            name: 'about',
            builder: (context, state) => const AboutPage(),
          ),
        ],
      ),
    ],
  );
  // The router listens to the long-lived PinService state; detach it
  // before the local notifier goes away.
  ref.onDispose(() {
    router.dispose();
    gateInputs.dispose();
  });
  return router;
});
