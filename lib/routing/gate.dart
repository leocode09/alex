import '../models/account_state.dart';
import '../services/pin_state.dart';

/// Everything the router gate looks at, captured synchronously from
/// in-memory state (account, license, PIN, session, time tamper).
///
/// Building one must never await or touch the network.
class GateSnapshot {
  const GateSnapshot({
    required this.account,
    required this.pin,
    this.licenseBlocked = false,
    this.reportsEnabled = true,
    this.cloudSyncEnabled = true,
    this.sessionUnlocked = false,
    this.timeTampered = false,
  });

  final AccountState account;
  final PinState pin;

  /// `LicensePolicy.blockReason() != null`.
  final bool licenseBlocked;

  /// `LicensePolicy.isFeatureEnabled(FeatureKey.reports)`.
  final bool reportsEnabled;

  /// `LicensePolicy.isFeatureEnabled(FeatureKey.cloudSync)`.
  final bool cloudSyncEnabled;

  /// The PIN was entered on the login PIN screen this session.
  final bool sessionUnlocked;

  /// A device clock / time-zone change is flagged and not cleared yet.
  final bool timeTampered;

  bool get unlocked => sessionUnlocked || pin.sessionVerified;
  bool get canManagePin => canManagePinFor(account, pin);
  bool get isShopPinReady => isShopPinReadyFor(account, pin);

  GateSnapshot copyWith({
    AccountState? account,
    PinState? pin,
    bool? licenseBlocked,
    bool? reportsEnabled,
    bool? cloudSyncEnabled,
    bool? sessionUnlocked,
    bool? timeTampered,
  }) {
    return GateSnapshot(
      account: account ?? this.account,
      pin: pin ?? this.pin,
      licenseBlocked: licenseBlocked ?? this.licenseBlocked,
      reportsEnabled: reportsEnabled ?? this.reportsEnabled,
      cloudSyncEnabled: cloudSyncEnabled ?? this.cloudSyncEnabled,
      sessionUnlocked: sessionUnlocked ?? this.sessionUnlocked,
      timeTampered: timeTampered ?? this.timeTampered,
    );
  }

  @override
  String toString() => 'GateSnapshot($account, $pin, '
      'blocked: $licenseBlocked, reports: $reportsEnabled, '
      'cloudSync: $cloudSyncEnabled, unlocked: $sessionUnlocked, '
      'tampered: $timeTampered)';
}

/// Route paths the gate redirects to.
class GatePaths {
  const GatePaths._();

  static const String welcome = '/';
  static const String splash = '/splash';
  static const String accountLogin = '/account-login';
  static const String accountRegister = '/account-register';
  static const String onboarding = '/onboarding';
  static const String pendingApproval = '/pending-approval';
  static const String licenseLocked = '/license-locked';
  static const String timeLock = '/time-lock';
  static const String pinSetup = '/pin-setup';
  static const String pinEntry = '/pin-entry';
  static const String pinPreferences = '/pin-preferences';
  static const String shopPinWaiting = '/shop-pin-waiting';
  static const String sales = '/sales';
  static const String about = '/about';
}

/// The router redirect: a pure, synchronous function of [s] and the
/// requested [location]. Returns the location to go to instead, or null
/// to allow [location].
///
/// Order: admin escape hatch → license lock → boot (splash) → account
/// gate → shop PIN → leave boot/account pages → PIN management rights →
/// time tamper → no-PIN flow → login PIN → content visibility / policy.
String? resolveRedirect(GateSnapshot s, Uri location) {
  final path = location.path.isEmpty ? GatePaths.welcome : location.path;

  // The admin panel is a standalone, credential-gated escape hatch (its
  // own email + password sign-in): always reachable, even when the
  // install is locked, signed out, PIN- or time-locked.
  if (_isAdminPath(path)) {
    return null;
  }

  // License lock (admin disabled / expired / blocked device).
  if (s.licenseBlocked) {
    return path == GatePaths.licenseLocked ? null : GatePaths.licenseLocked;
  }
  if (path == GatePaths.licenseLocked) {
    return GatePaths.sales;
  }

  // Boot: local PIN state not read yet, or the account is still being
  // resolved (no cached state). Neutral splash, never the login form.
  final account = s.account;
  final accountLoading =
      account.stage == AccountStage.unknown && !account.firebaseUnavailable;
  if (!s.pin.loaded || accountLoading) {
    return path == GatePaths.splash ? null : _splashFor(location);
  }

  // Account gate.
  if (!account.allowsAppAccess) {
    switch (account.stage) {
      case AccountStage.signedOut:
        return _isAccountLoginPath(path) ? null : GatePaths.accountLogin;
      case AccountStage.noAccount:
        return _isOnboardingPath(path) ? null : GatePaths.onboarding;
      case AccountStage.businessPending:
      case AccountStage.businessRejected:
      case AccountStage.staffRejected:
        return path == GatePaths.pendingApproval
            ? null
            : GatePaths.pendingApproval;
      case AccountStage.unknown:
      case AccountStage.staffPending:
      case AccountStage.approved:
        // Not reachable (handled above / allowsAppAccess); stay neutral.
        return path == GatePaths.splash ? null : GatePaths.splash;
    }
  }

  // From here on the user may use the app: approved, staff awaiting
  // owner approval, or a local-only install without Firebase.
  final pin = s.pin;
  final isChangingPin = path == GatePaths.pinSetup &&
      location.queryParameters['mode'] == 'change';

  // An approved cloud shop has one owner-published PIN. Owners create
  // it; staff wait for it (they never create one).
  if (isShopPinGated(account) && !s.isShopPinReady) {
    if (account.isStaff) {
      return path == GatePaths.shopPinWaiting ? null : GatePaths.shopPinWaiting;
    }
    if (account.isOwner) {
      return path == GatePaths.pinSetup && !isChangingPin
          ? null
          : GatePaths.pinSetup;
    }
  }
  if (path == GatePaths.shopPinWaiting) {
    return GatePaths.welcome;
  }

  // Never strand a user with app access on boot / account pages.
  if (path == GatePaths.splash) {
    return _splashTarget(location);
  }
  if (_isAccountGatePath(path)) {
    // Staff awaiting approval may open the pending page (from Settings) to
    // check on or cancel their join request.
    if (account.isAwaitingOwnerApproval && path == GatePaths.pendingApproval) {
      return null;
    }
    return GatePaths.sales;
  }

  // Only owners / local-only installs create or configure the PIN.
  final canManagePin = s.canManagePin;
  if (!canManagePin &&
      (path == GatePaths.pinSetup || path == GatePaths.pinPreferences)) {
    return pin.isPinSet ? GatePaths.sales : GatePaths.welcome;
  }

  // Time tamper lock. With a PIN the lock page asks for it; without one
  // (e.g. staff awaiting approval) it asks to fix the clock instead.
  if (s.timeTampered) {
    return path == GatePaths.timeLock ? null : GatePaths.timeLock;
  }
  if (path == GatePaths.timeLock) {
    return GatePaths.sales;
  }

  // No PIN on this device.
  if (!pin.isPinSet) {
    if (path == GatePaths.welcome) {
      return null;
    }
    if (path == GatePaths.pinSetup) {
      // First-run setup (managers only — others were bounced above).
      return isChangingPin ? GatePaths.pinSetup : null;
    }
    if (path == GatePaths.pinEntry || path == GatePaths.pinPreferences) {
      return GatePaths.welcome;
    }
    if (!account.isAwaitingOwnerApproval) {
      // Welcome page first; it leads to PIN setup.
      return GatePaths.welcome;
    }
    // Staff awaiting owner approval use the POS without a PIN until the
    // owner's PIN is imported on approval.
    return _contentRedirect(s, path);
  }

  // PIN set.
  if (!s.unlocked) {
    if (pin.requireLoginPin) {
      return path == GatePaths.pinEntry ? null : GatePaths.pinEntry;
    }
    if (path == GatePaths.pinSetup && !isChangingPin) {
      // A PIN already exists; first-run setup is over.
      return GatePaths.welcome;
    }
  } else if (path == GatePaths.welcome ||
      path == GatePaths.pinEntry ||
      (path == GatePaths.pinSetup && !isChangingPin)) {
    return firstVisibleRoute(s);
  }

  return _contentRedirect(s, path);
}

/// Hidden-by-preference and policy-disabled routes fall back to the
/// first route that is visible and enabled.
String? _contentRedirect(GateSnapshot s, String path) {
  if (!_isPathVisibilityExempt(path) && isRouteHiddenByPreferences(path, s)) {
    return firstVisibleRoute(s);
  }
  if (isRouteDisabledByPolicy(path, s)) {
    return firstVisibleRoute(s);
  }
  return null;
}

// ---------------------------------------------------------------------------
// Visibility / policy
// ---------------------------------------------------------------------------

const List<String> _salesFeatureKeys = [
  'createSale',
  'viewSalesHistory',
  'editReceipt',
  'deleteReceipt',
  'applyDiscount',
  'issueRefund',
];

const List<String> _productFeatureKeys = [
  'addProduct',
  'editProduct',
  'deleteProduct',
  'viewProductDetails',
  'scanBarcode',
  'adjustStock',
];

const List<String> _categoryFeatureKeys = [
  'viewCategories',
  'addCategory',
  'editCategory',
  'deleteCategory',
];

const List<String> _customerFeatureKeys = [
  'viewCustomers',
  'addCustomer',
  'editCustomer',
  'deleteCustomer',
];

const List<String> _employeeFeatureKeys = [
  'viewEmployees',
  'addEmployee',
  'editEmployee',
  'deleteEmployee',
];

const List<String> _storeFeatureKeys = [
  'viewStores',
  'addStore',
  'editStore',
  'deleteStore',
];

const List<String> _reportFeatureKeys = [
  'reports',
  'viewFinancialReports',
  'viewInventoryReports',
  'exportReports',
];

bool _anyVisible(PinState pin, List<String> keys) =>
    keys.any(pin.isFeatureVisible);

bool _isPathVisibilityExempt(String path) {
  return path == GatePaths.welcome ||
      path == GatePaths.pinEntry ||
      path == GatePaths.pinSetup ||
      path == GatePaths.pinPreferences ||
      path == GatePaths.timeLock ||
      path == '/share-app' ||
      path == '/help' ||
      path == GatePaths.about;
}

/// Routes an admin switched off in the license policy.
bool isRouteDisabledByPolicy(String path, GateSnapshot s) {
  if (path.startsWith('/reports')) {
    return !s.reportsEnabled;
  }
  if (path.startsWith('/cloud-sync')) {
    return !s.cloudSyncEnabled;
  }
  return false;
}

/// Routes the owner hid from navigation in the PIN preferences.
bool isRouteHiddenByPreferences(String path, GateSnapshot s) {
  final pin = s.pin;
  if (path.startsWith('/sales')) {
    return !_anyVisible(pin, _salesFeatureKeys);
  }
  if (path.startsWith('/products') || path.startsWith('/product')) {
    return !_anyVisible(pin, _productFeatureKeys);
  }
  if (path.startsWith('/reports')) {
    return !_anyVisible(pin, _reportFeatureKeys);
  }
  if (path.startsWith('/settings')) {
    return !pin.isFeatureVisible('settings');
  }
  if (path.startsWith('/inventory')) {
    return !pin.isFeatureVisible('adjustStock');
  }
  if (path.startsWith('/categories')) {
    return !_anyVisible(pin, _categoryFeatureKeys);
  }
  if (path.startsWith('/customers') || path.startsWith('/customer')) {
    return !_anyVisible(pin, _customerFeatureKeys);
  }
  if (path.startsWith('/employees') || path.startsWith('/employee')) {
    return !_anyVisible(pin, _employeeFeatureKeys);
  }
  if (path.startsWith('/stores') || path.startsWith('/store')) {
    return !_anyVisible(pin, _storeFeatureKeys);
  }
  if (path.startsWith('/hardware')) {
    return !pin.isFeatureVisible('hardwareSetup');
  }
  if (path.startsWith('/lan') || path.startsWith('/cloud-sync')) {
    return !pin.isFeatureVisible('dataSync');
  }
  if (path.startsWith('/promotions')) {
    return !pin.isFeatureVisible('managePromotions');
  }
  if (path.startsWith('/notifications')) {
    return !pin.isFeatureVisible('viewNotifications');
  }
  return false;
}

const List<String> _landingCandidates = [
  '/sales',
  '/products',
  '/reports',
  '/settings',
  '/stores',
  '/employees',
  '/customers',
  '/categories',
  '/inventory',
  '/hardware',
  '/lan',
  '/promotions',
  '/notifications',
];

/// First route that is neither hidden by preferences nor disabled by the
/// license policy. Falls back to the PIN preferences (so a manager can
/// re-enable something) or the always-available About page.
String firstVisibleRoute(GateSnapshot s) {
  for (final route in _landingCandidates) {
    if (!isRouteHiddenByPreferences(route, s) &&
        !isRouteDisabledByPolicy(route, s)) {
      return route;
    }
  }
  return s.canManagePin && s.pin.isPinSet
      ? GatePaths.pinPreferences
      : GatePaths.about;
}

// ---------------------------------------------------------------------------
// Path helpers
// ---------------------------------------------------------------------------

bool _isAdminPath(String path) => path.startsWith('/admin');

bool _isAccountLoginPath(String path) =>
    path == GatePaths.accountLogin || path == GatePaths.accountRegister;

bool _isOnboardingPath(String path) =>
    path == GatePaths.onboarding || path.startsWith('${GatePaths.onboarding}/');

bool _isAccountGatePath(String path) =>
    _isAccountLoginPath(path) ||
    _isOnboardingPath(path) ||
    path == GatePaths.pendingApproval;

/// Splash location that remembers where the user was going.
String _splashFor(Uri location) {
  final target = location.toString();
  if (location.path.isEmpty || location.path == GatePaths.welcome) {
    return GatePaths.splash;
  }
  return Uri(
    path: GatePaths.splash,
    queryParameters: {'from': target},
  ).toString();
}

/// Where to continue after the splash page (the remembered location, or
/// the welcome page).
String _splashTarget(Uri location) {
  final from = location.queryParameters['from'];
  if (from == null || !from.startsWith('/') || from.startsWith('//')) {
    return GatePaths.welcome;
  }
  final parsed = Uri.tryParse(from);
  if (parsed == null || parsed.path == GatePaths.splash) {
    return GatePaths.welcome;
  }
  return from;
}
