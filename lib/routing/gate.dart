import '../models/account_state.dart';
import '../models/license_policy.dart';
import '../services/pin_state.dart';
import '../services/pin_features.dart';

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
    this.timeTampered = false,
  });

  /// The snapshot for [policy]: the license block and the Reports / Cloud
  /// Sync feature flags come from it.
  factory GateSnapshot.withPolicy({
    required AccountState account,
    required PinState pin,
    required LicensePolicy policy,
    bool timeTampered = false,
  }) {
    return GateSnapshot(
      account: account,
      pin: pin,
      licenseBlocked: policy.blockReason() != null,
      reportsEnabled: policy.isFeatureEnabled(FeatureKey.reports),
      cloudSyncEnabled: policy.isFeatureEnabled(FeatureKey.cloudSync),
      timeTampered: timeTampered,
    );
  }

  final AccountState account;
  final PinState pin;

  /// `LicensePolicy.blockReason() != null`.
  final bool licenseBlocked;

  /// `LicensePolicy.isFeatureEnabled(FeatureKey.reports)`.
  final bool reportsEnabled;

  /// `LicensePolicy.isFeatureEnabled(FeatureKey.cloudSync)`.
  final bool cloudSyncEnabled;

  /// A device clock / time-zone change is flagged and not cleared yet.
  final bool timeTampered;

  /// The PIN was entered correctly this session.
  bool get unlocked => pin.sessionVerified;
  bool get canManagePin => canManagePinFor(account, pin);
  bool get isShopPinReady => isShopPinReadyFor(account, pin);

  GateSnapshot copyWith({
    AccountState? account,
    PinState? pin,
    bool? licenseBlocked,
    bool? reportsEnabled,
    bool? cloudSyncEnabled,
    bool? timeTampered,
  }) {
    return GateSnapshot(
      account: account ?? this.account,
      pin: pin ?? this.pin,
      licenseBlocked: licenseBlocked ?? this.licenseBlocked,
      reportsEnabled: reportsEnabled ?? this.reportsEnabled,
      cloudSyncEnabled: cloudSyncEnabled ?? this.cloudSyncEnabled,
      timeTampered: timeTampered ?? this.timeTampered,
    );
  }

  @override
  String toString() => 'GateSnapshot($account, $pin, '
      'blocked: $licenseBlocked, reports: $reportsEnabled, '
      'cloudSync: $cloudSyncEnabled, unlocked: $unlocked, '
      'tampered: $timeTampered)';
}

/// Route paths the gate redirects to.
class GatePaths {
  const GatePaths._();

  /// The root location. Redirect-only: the gate sends it to [landingFor].
  static const String root = '/';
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
  static const String products = '/products';
  static const String reports = '/reports';
  static const String settings = '/settings';
  static const String about = '/about';
  static const String stockReceipts = '/inventory/stock-sheet';
}

/// The router redirect: a pure, synchronous function of [s] and the
/// requested [location]. Returns the location to go to instead, or null
/// to allow [location].
///
/// Order: admin escape hatch → license lock → boot (splash) → account
/// gate → shop PIN → leave boot/account pages → PIN management rights →
/// time tamper → root → no-PIN flow → login PIN → content visibility /
/// policy.
///
/// The root location `/` has no page: it always resolves to
/// [landingFor], the screen this user should see right now.
String? resolveRedirect(GateSnapshot s, Uri location) {
  final path = location.path.isEmpty ? GatePaths.root : location.path;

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
    return GatePaths.root;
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
  // it; everyone else waits for it (they never create one).
  if (isShopPinGated(account) && !s.isShopPinReady) {
    if (account.isOwner) {
      return path == GatePaths.pinSetup && !isChangingPin
          ? null
          : GatePaths.pinSetup;
    }
    return path == GatePaths.shopPinWaiting ? null : GatePaths.shopPinWaiting;
  }
  if (path == GatePaths.shopPinWaiting) {
    return landingFor(s);
  }

  // Never strand a user with app access on boot / account pages.
  if (path == GatePaths.splash) {
    return _splashTarget(location) ?? landingFor(s);
  }
  if (_isAccountGatePath(path)) {
    // Staff awaiting approval may open the pending page (from Settings) to
    // check on or cancel their join request.
    if (account.isAwaitingOwnerApproval && path == GatePaths.pendingApproval) {
      return null;
    }
    return landingFor(s);
  }

  // Only owners / local-only installs create or configure the PIN.
  if (!s.canManagePin &&
      (path == GatePaths.pinSetup || path == GatePaths.pinPreferences)) {
    return landingFor(s);
  }

  // Time tamper lock. With a PIN the lock page asks for it; without one
  // (e.g. staff awaiting approval) it asks to fix the clock instead.
  if (s.timeTampered) {
    return path == GatePaths.timeLock ? null : GatePaths.timeLock;
  }
  if (path == GatePaths.timeLock) {
    return landingFor(s);
  }

  // The root has no page of its own.
  if (path == GatePaths.root) {
    return landingFor(s);
  }

  // No PIN on this device.
  if (!pin.isPinSet) {
    if (path == GatePaths.pinSetup) {
      // First-run setup (managers only — others were bounced above).
      return isChangingPin ? GatePaths.pinSetup : null;
    }
    if (path == GatePaths.pinEntry || path == GatePaths.pinPreferences) {
      return landingFor(s);
    }
    if (_mustCreatePin(s)) {
      return GatePaths.pinSetup;
    }
    // Staff awaiting owner approval (and installs that cannot get a PIN)
    // use the POS without one until the owner's PIN is imported.
    return _contentRedirect(s, path);
  }

  // PIN set.
  if (!s.unlocked && pin.requireLoginPin) {
    return path == GatePaths.pinEntry ? null : GatePaths.pinEntry;
  }
  if (path == GatePaths.pinEntry ||
      (path == GatePaths.pinSetup && !isChangingPin)) {
    // Unlocked (or no login PIN): nothing to enter, and first-run setup
    // is over once a PIN exists.
    return landingFor(s);
  }

  return _contentRedirect(s, path);
}

/// The screen a user with app access should see when no particular page
/// was asked for (cold start, the root location, leaving a lock or
/// account page). Never returns [GatePaths.root].
///
/// Only meaningful once the license, boot and account gates passed.
String landingFor(GateSnapshot s) {
  final account = s.account;
  if (isShopPinGated(account) && !s.isShopPinReady) {
    return account.isOwner ? GatePaths.pinSetup : GatePaths.shopPinWaiting;
  }
  if (s.timeTampered) {
    return GatePaths.timeLock;
  }
  if (!s.pin.isPinSet) {
    return _mustCreatePin(s) ? GatePaths.pinSetup : firstVisibleRoute(s);
  }
  if (!s.unlocked && s.pin.requireLoginPin) {
    return GatePaths.pinEntry;
  }
  return firstVisibleRoute(s);
}

/// A device without a PIN that may create one does so before using the
/// app (owners, local-only installs). Staff awaiting approval never do.
bool _mustCreatePin(GateSnapshot s) =>
    !s.pin.isPinSet && s.canManagePin && !s.account.isAwaitingOwnerApproval;

/// Hidden-by-preference and policy-disabled routes fall back to the
/// first route that is visible and enabled.
String? _contentRedirect(GateSnapshot s, String path) {
  if (_isPathVisibilityExempt(path)) {
    return null;
  }
  if (!isRouteAvailable(
    path,
    s.pin,
    reportsEnabled: s.reportsEnabled,
    cloudSyncEnabled: s.cloudSyncEnabled,
  )) {
    return firstVisibleRoute(s);
  }
  return null;
}

// ---------------------------------------------------------------------------
// Visibility / policy
// ---------------------------------------------------------------------------

// Each page group hides together: the editor writes the `visible_*` flag
// of every key in a group (see PinFeatures).
List<String> _groupKeys(String key) =>
    PinFeatures.groupOf(key).keys.toList(growable: false);

final List<String> _salesFeatureKeys = _groupKeys(PinKeys.createSale);
final List<String> _productFeatureKeys = _groupKeys(PinKeys.addProduct);
final List<String> _stockReceiptKeys =
    _groupKeys(PinKeys.viewStockReceipts);
final List<String> _categoryFeatureKeys = _groupKeys(PinKeys.viewCategories);
final List<String> _customerFeatureKeys = _groupKeys(PinKeys.viewCustomers);
final List<String> _reportFeatureKeys = _groupKeys(PinKeys.reports);

bool _anyVisible(PinState pin, List<String> keys) =>
    keys.any(pin.isFeatureVisible);

/// Whether [path] is [prefix] itself or one of its sub-routes.
bool _under(String path, String prefix) =>
    path == prefix || path.startsWith('$prefix/');

bool _isPathVisibilityExempt(String path) {
  return path == GatePaths.root ||
      path == GatePaths.pinEntry ||
      path == GatePaths.pinSetup ||
      path == GatePaths.pinPreferences ||
      path == GatePaths.timeLock ||
      path == '/share-app' ||
      path == '/help' ||
      path == GatePaths.about;
}

/// Routes an admin switched off in the license policy.
bool _isDisabledByPolicy(
  String path, {
  required bool reportsEnabled,
  required bool cloudSyncEnabled,
}) {
  if (_under(path, GatePaths.reports)) {
    return !reportsEnabled;
  }
  if (_under(path, '/cloud-sync')) {
    return !cloudSyncEnabled;
  }
  return false;
}

/// Routes the owner hid from navigation in the PIN preferences.
bool _isHiddenByPreferences(String path, PinState pin) {
  if (_under(path, GatePaths.sales)) {
    return !_anyVisible(pin, _salesFeatureKeys);
  }
  if (_under(path, GatePaths.products)) {
    return !_anyVisible(pin, _productFeatureKeys);
  }
  if (_under(path, GatePaths.reports)) {
    return !_anyVisible(pin, _reportFeatureKeys);
  }
  // Settings is never hidden: it holds Security, Log Out and Updates.
  if (_under(path, GatePaths.stockReceipts)) {
    // Part of Inventory: hidden with it, or alone.
    return !_anyVisible(pin, _productFeatureKeys) ||
        !_anyVisible(pin, _stockReceiptKeys);
  }
  if (_under(path, '/inventory')) {
    return !_anyVisible(pin, _productFeatureKeys);
  }
  if (_under(path, '/categories')) {
    return !_anyVisible(pin, _categoryFeatureKeys);
  }
  if (_under(path, '/customers')) {
    return !_anyVisible(pin, _customerFeatureKeys);
  }
  if (_under(path, '/hardware')) {
    return !pin.isFeatureVisible('hardwareSetup');
  }
  if (_under(path, '/lan') ||
      _under(path, '/bluetooth-sync') ||
      _under(path, '/cloud-sync')) {
    return !pin.isFeatureVisible('dataSync');
  }
  return false;
}

/// Whether [path] is neither hidden by the owner's preferences nor
/// disabled by the license policy. One implementation shared by the
/// router gate and the shell's navigation bar, over in-memory state only.
bool isRouteAvailable(
  String path,
  PinState pin, {
  bool reportsEnabled = true,
  bool cloudSyncEnabled = true,
}) {
  return !_isHiddenByPreferences(path, pin) &&
      !_isDisabledByPolicy(
        path,
        reportsEnabled: reportsEnabled,
        cloudSyncEnabled: cloudSyncEnabled,
      );
}

const List<String> _landingCandidates = [
  GatePaths.sales,
  GatePaths.products,
  GatePaths.reports,
  GatePaths.settings,
  '/customers',
  '/categories',
  '/inventory',
  '/lan',
];

/// First route that is neither hidden by preferences nor disabled by the
/// license policy. Falls back to the PIN preferences (so a manager can
/// re-enable something) or the always-available About page.
String firstVisibleRoute(GateSnapshot s) {
  for (final route in _landingCandidates) {
    if (isRouteAvailable(
      route,
      s.pin,
      reportsEnabled: s.reportsEnabled,
      cloudSyncEnabled: s.cloudSyncEnabled,
    )) {
      return route;
    }
  }
  return s.canManagePin && s.pin.isPinSet
      ? GatePaths.pinPreferences
      : GatePaths.about;
}

// ---------------------------------------------------------------------------
// Shell navigation
// ---------------------------------------------------------------------------

/// The destinations of the main navigation bar, in display order.
enum ShellTab {
  sales(GatePaths.sales),
  inventory(GatePaths.products),
  reports(GatePaths.reports),
  more(GatePaths.settings);

  const ShellTab(this.route);

  /// Where tapping the tab goes.
  final String route;
}

/// Shell routes opened from the Inventory tab: the catalog, categories,
/// the stock overview and the stock invoices.
const List<String> _inventoryTabPrefixes = [
  GatePaths.products,
  '/categories',
  '/inventory',
];

/// The tab a shell [path] belongs to, so the bar keeps highlighting the
/// tab the user came from. Everything that is not Sales, Inventory or
/// Reports is opened from More (Settings).
ShellTab shellTabFor(String path) {
  if (_under(path, GatePaths.sales)) return ShellTab.sales;
  if (_inventoryTabPrefixes.any((prefix) => _under(path, prefix))) {
    return ShellTab.inventory;
  }
  if (_under(path, GatePaths.reports)) return ShellTab.reports;
  return ShellTab.more;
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
  if (location.path.isEmpty || location.path == GatePaths.root) {
    return GatePaths.splash;
  }
  return Uri(
    path: GatePaths.splash,
    queryParameters: {'from': target},
  ).toString();
}

/// The remembered location to continue to after the splash page, or null
/// when there is none (or it is unsafe), meaning "the landing screen".
String? _splashTarget(Uri location) {
  final from = location.queryParameters['from'];
  if (from == null || !from.startsWith('/') || from.startsWith('//')) {
    return null;
  }
  final parsed = Uri.tryParse(from);
  if (parsed == null ||
      parsed.path == GatePaths.splash ||
      parsed.path == GatePaths.root) {
    return null;
  }
  return from;
}
