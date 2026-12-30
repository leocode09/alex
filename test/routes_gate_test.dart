import 'package:alex/models/account_state.dart';
import 'package:alex/routing/gate.dart';
import 'package:alex/services/pin_state.dart';
import 'package:flutter_test/flutter_test.dart';

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

const _shop = 'shop-1';

const _signedOut = AccountState.signedOut;
const _unknown = AccountState.unknown;
const _firebaseDown = AccountState.firebaseDown;
const _noAccount = AccountState(stage: AccountStage.noAccount, uid: 'u1');
const _businessPending = AccountState(
  stage: AccountStage.businessPending,
  shopId: _shop,
  role: AccountRole.owner,
);
const _businessRejected = AccountState(
  stage: AccountStage.businessRejected,
  shopId: _shop,
  role: AccountRole.owner,
);
const _staffRejected = AccountState(
  stage: AccountStage.staffRejected,
  shopId: _shop,
  role: AccountRole.staff,
);
const _staffPending = AccountState(
  stage: AccountStage.staffPending,
  shopId: _shop,
  role: AccountRole.staff,
);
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

Map<String, bool> _prefs({
  bool login = true,
  Map<String, bool> hidden = const {},
}) {
  return {
    'login': login,
    for (final key in hidden.keys) PinState.visibleKey(key): !hidden[key]!,
  };
}

const _allSales = [
  'createSale',
  'viewSalesHistory',
  'editReceipt',
  'deleteReceipt',
  'applyDiscount',
  'issueRefund',
];
const _allProducts = [
  'addProduct',
  'editProduct',
  'deleteProduct',
  'viewProductDetails',
  'scanBarcode',
  'adjustStock',
];

const _allReports = [
  'reports',
  'viewFinancialReports',
  'viewInventoryReports',
  'exportReports',
];

const _noPin = PinState(loaded: true);
final _ownPin = PinState(loaded: true, isPinSet: true, preferences: _prefs());
final _ownPinNoLogin = PinState(
  loaded: true,
  isPinSet: true,
  preferences: _prefs(login: false),
);
final _shopPin = PinState(
  loaded: true,
  isPinSet: true,
  usesShopOwnerPin: true,
  shopId: _shop,
  preferences: _prefs(),
);
final _otherShopPin = PinState(
  loaded: true,
  isPinSet: true,
  usesShopOwnerPin: true,
  shopId: 'shop-2',
  preferences: _prefs(),
);
final _legacyShopPin = PinState(
  loaded: true,
  isPinSet: true,
  usesShopOwnerPin: true,
  preferences: _prefs(),
);

GateSnapshot _s(
  AccountState account,
  PinState pin, {
  bool unlocked = false,
  bool tampered = false,
  bool blocked = false,
  bool reports = true,
  bool cloudSync = true,
}) {
  return GateSnapshot(
    account: account,
    pin: unlocked ? pin.copyWith(sessionVerified: true) : pin,
    timeTampered: tampered,
    licenseBlocked: blocked,
    reportsEnabled: reports,
    cloudSyncEnabled: cloudSync,
  );
}

String? _go(GateSnapshot s, String location) =>
    resolveRedirect(s, Uri.parse(location));

/// Follows redirects like go_router does (it re-runs the redirect on the
/// new location), failing on loops or chains longer than its limit.
String _settle(GateSnapshot s, String location) {
  var current = location;
  final seen = <String>{current};
  // go_router allows 5 redirects; the gate needs at most 3.
  for (var hop = 0; hop < 3; hop++) {
    final next = _go(s, current);
    if (next == null) return current;
    if (!seen.add(next)) {
      fail('redirect loop for $s: ${[...seen, next].join(' -> ')}');
    }
    current = next;
  }
  fail('redirect chain too long for $s from $location: ${seen.join(' -> ')}');
}

class _Case {
  const _Case(this.name, this.snapshot, this.location, this.expected);
  final String name;
  final GateSnapshot snapshot;
  final String location;

  /// Expected redirect; null = allowed.
  final String? expected;
}

void main() {
  final cases = <_Case>[
    // --- Admin escape hatch -------------------------------------------------
    _Case('admin login reachable when signed out', _s(_signedOut, _noPin),
        '/admin-login', null),
    _Case('admin reachable when license blocked',
        _s(_owner, _ownPin, blocked: true), '/admin/shops', null),
    _Case('admin reachable while booting', _s(_unknown, PinState.initial),
        '/admin/devices/x', null),
    _Case('admin reachable when time tampered',
        _s(_owner, _ownPin, tampered: true), '/admin/shops/s1', null),
    _Case('admin reachable while PIN locked', _s(_owner, _ownPin),
        '/admin-login', null),

    // --- License lock -------------------------------------------------------
    _Case('blocked -> license-locked', _s(_owner, _ownPin, blocked: true),
        '/sales', '/license-locked'),
    _Case('blocked beats sign-in', _s(_signedOut, _noPin, blocked: true),
        '/account-login', '/license-locked'),
    _Case('blocked stays', _s(_owner, _ownPin, blocked: true),
        '/license-locked', null),
    _Case('unblocked leaves license-locked',
        _s(_owner, _ownPin, unlocked: true), '/license-locked', '/'),

    // --- Boot / splash (B2) -------------------------------------------------
    _Case(
        'unknown -> splash (not login)', _s(_unknown, _noPin), '/', '/splash'),
    _Case('unknown keeps the target', _s(_unknown, _ownPin), '/products',
        '/splash?from=%2Fproducts'),
    _Case('unknown stays on splash', _s(_unknown, _ownPin), '/splash', null),
    _Case('unknown never shows login form', _s(_unknown, _noPin),
        '/account-login', '/splash?from=%2Faccount-login'),
    _Case('PIN state not loaded -> splash', _s(_owner, PinState.initial),
        '/sales', '/splash?from=%2Fsales'),
    _Case('firebase down + unknown is local-only app',
        _s(_firebaseDown, _ownPin, unlocked: true), '/sales', null),
    _Case(
        'splash continues to remembered target',
        _s(_owner, _ownPin, unlocked: true),
        '/splash?from=%2Fproducts',
        '/products'),
    _Case('splash without target continues to the landing page',
        _s(_owner, _ownPin, unlocked: true), '/splash', '/sales'),
    _Case('splash without target asks for the PIN when locked',
        _s(_owner, _ownPin), '/splash', '/pin-entry'),
    _Case(
        'splash ignores external targets',
        _s(_owner, _ownPin, unlocked: true),
        '/splash?from=%2F%2Fevil.com',
        '/sales'),
    _Case('splash -> login when signed out', _s(_signedOut, _noPin), '/splash',
        '/account-login'),

    // --- Account gate -------------------------------------------------------
    _Case('signed out -> login', _s(_signedOut, _noPin), '/sales',
        '/account-login'),
    _Case('signed out may register', _s(_signedOut, _noPin),
        '/account-register', null),
    _Case(
        'signed out on login', _s(_signedOut, _ownPin), '/account-login', null),
    _Case('no account -> onboarding', _s(_noAccount, _noPin), '/sales',
        '/onboarding'),
    _Case('no account may create business', _s(_noAccount, _noPin),
        '/onboarding/create-business', null),
    _Case('no account may join business', _s(_noAccount, _noPin),
        '/onboarding/join-business', null),
    _Case('business pending -> pending page', _s(_businessPending, _ownPin),
        '/sales', '/pending-approval'),
    _Case('business rejected -> pending page', _s(_businessRejected, _noPin),
        '/', '/pending-approval'),
    _Case('staff rejected -> pending page', _s(_staffRejected, _shopPin),
        '/sales', '/pending-approval'),
    _Case('business pending stays', _s(_businessPending, _noPin),
        '/pending-approval', null),
    _Case('approved not stranded on login', _s(_owner, _ownPin),
        '/account-login', '/pin-entry'),
    _Case('approved not stranded on onboarding', _s(_owner, _ownPin),
        '/onboarding/join-business', '/pin-entry'),
    _Case('approved not stranded on pending',
        _s(_owner, _ownPin, unlocked: true), '/pending-approval', '/sales'),
    _Case('staff pending may view their pending request',
        _s(_staffPending, _noPin), '/pending-approval', null),
    _Case('staff pending not stranded on onboarding', _s(_staffPending, _noPin),
        '/onboarding', '/sales'),
    _Case('firebase down not stranded on onboarding',
        _s(_firebaseDown, _ownPin), '/onboarding', '/pin-entry'),

    // --- Shop PIN -----------------------------------------------------------
    _Case('approved staff without PIN waits', _s(_staff, _noPin), '/sales',
        '/shop-pin-waiting'),
    _Case('approved staff with own (non-shop) PIN waits', _s(_staff, _ownPin),
        '/', '/shop-pin-waiting'),
    _Case('approved staff with other shop PIN waits', _s(_staff, _otherShopPin),
        '/sales', '/shop-pin-waiting'),
    _Case('approved staff stays on waiting', _s(_staff, _noPin),
        '/shop-pin-waiting', null),
    _Case('approved staff with shop PIN leaves waiting', _s(_staff, _shopPin),
        '/shop-pin-waiting', '/pin-entry'),
    _Case(
        'approved member without a role waits for the shop PIN',
        _s(const AccountState(stage: AccountStage.approved, shopId: _shop),
            _noPin),
        '/',
        '/shop-pin-waiting'),
    _Case('legacy imported PIN (no shop id) counts', _s(_staff, _legacyShopPin),
        '/', '/pin-entry'),
    _Case('staff waiting beats onboarding pages', _s(_staff, _noPin),
        '/onboarding', '/shop-pin-waiting'),
    _Case('owner without PIN -> setup', _s(_owner, _noPin), '/sales',
        '/pin-setup'),
    _Case('owner without PIN stays on setup', _s(_owner, _noPin), '/pin-setup',
        null),
    _Case('owner without PIN: change mode -> first-run setup',
        _s(_owner, _noPin), '/pin-setup?mode=change', '/pin-setup'),
    _Case('owner with inherited PIN must create own', _s(_owner, _shopPin),
        '/sales', '/pin-setup'),
    _Case('owner setup beats time lock', _s(_owner, _noPin, tampered: true),
        '/sales', '/pin-setup'),
    _Case('staff pending never waits for shop PIN', _s(_staffPending, _noPin),
        '/shop-pin-waiting', '/sales'),

    // --- PIN management rights ----------------------------------------------
    _Case('staff never creates a PIN', _s(_staff, _shopPin, unlocked: true),
        '/pin-setup', '/sales'),
    _Case('staff never changes the PIN', _s(_staff, _shopPin, unlocked: true),
        '/pin-setup?mode=change', '/sales'),
    _Case('staff never sees PIN preferences',
        _s(_staff, _shopPin, unlocked: true), '/pin-preferences', '/sales'),
    _Case('pending staff without PIN cannot create one',
        _s(_staffPending, _noPin), '/pin-setup', '/sales'),
    _Case('owner may change PIN', _s(_owner, _ownPin, unlocked: true),
        '/pin-setup?mode=change', null),
    _Case('owner may edit preferences', _s(_owner, _ownPin, unlocked: true),
        '/pin-preferences', null),

    // --- Time tamper (B7) ---------------------------------------------------
    _Case('not tampered: unlocked app allowed',
        _s(_owner, _ownPin, unlocked: true), '/sales', null),
    _Case('tampered with PIN -> time lock (locked)',
        _s(_owner, _ownPin, tampered: true), '/sales', '/time-lock'),
    _Case('tampered beats PIN entry', _s(_owner, _ownPin, tampered: true),
        '/pin-entry', '/time-lock'),
    _Case('time lock stays', _s(_staff, _shopPin, tampered: true), '/time-lock',
        null),
    _Case('pending staff without PIN is time locked too',
        _s(_staffPending, _noPin, tampered: true), '/sales', '/time-lock'),
    _Case('local-only without PIN is time locked',
        _s(_firebaseDown, _noPin, tampered: true), '/', '/time-lock'),
    _Case('not tampered leaves time lock', _s(_owner, _ownPin, unlocked: true),
        '/time-lock', '/sales'),

    // --- No PIN flows -------------------------------------------------------
    _Case('pending staff without PIN uses the POS', _s(_staffPending, _noPin),
        '/sales', null),
    _Case('root lands pending staff without PIN on the POS',
        _s(_staffPending, _noPin), '/', '/sales'),
    _Case('pending staff without PIN: no PIN entry', _s(_staffPending, _noPin),
        '/pin-entry', '/sales'),
    _Case('local-only without PIN sets one up first', _s(_firebaseDown, _noPin),
        '/sales', '/pin-setup'),
    _Case('root sends local-only without PIN to setup',
        _s(_firebaseDown, _noPin), '/', '/pin-setup'),
    _Case(
        'local-only staff without PIN (cannot get one) uses the POS',
        _s(
            const AccountState(
              stage: AccountStage.approved,
              firebaseUnavailable: true,
              role: AccountRole.staff,
              shopId: _shop,
            ),
            _noPin),
        '/',
        '/sales'),
    _Case('local-only without PIN may set up', _s(_firebaseDown, _noPin),
        '/pin-setup', null),
    _Case('pending staff with old local PIN must enter it',
        _s(_staffPending, _ownPin), '/sales', '/pin-entry'),

    // --- Login PIN ----------------------------------------------------------
    _Case('PIN required -> entry', _s(_owner, _ownPin), '/sales', '/pin-entry'),
    _Case('PIN required -> entry from welcome', _s(_owner, _ownPin), '/',
        '/pin-entry'),
    _Case('PIN entry stays', _s(_owner, _ownPin), '/pin-entry', null),
    _Case('staff with shop PIN -> entry', _s(_staff, _shopPin), '/sales',
        '/pin-entry'),
    _Case('PIN not required: root lands on the first page',
        _s(_owner, _ownPinNoLogin), '/', '/sales'),
    _Case('PIN not required: app allowed', _s(_owner, _ownPinNoLogin),
        '/products', null),
    _Case('PIN not required: nothing to enter', _s(_owner, _ownPinNoLogin),
        '/pin-entry', '/sales'),
    _Case('PIN exists: first-run setup is over', _s(_owner, _ownPinNoLogin),
        '/pin-setup', '/sales'),
    _Case('unlocked leaves the root', _s(_owner, _ownPin, unlocked: true), '/',
        '/sales'),
    _Case('unlocked leaves PIN entry', _s(_owner, _ownPin, unlocked: true),
        '/pin-entry', '/sales'),
    _Case('verified session counts as unlocked',
        _s(_owner, _ownPin.copyWith(sessionVerified: true)), '/', '/sales'),
    _Case('unlocked leaves first-run setup',
        _s(_owner, _ownPin, unlocked: true), '/pin-setup', '/sales'),

    // --- Visibility + policy ------------------------------------------------
    _Case(
        'hidden sales -> first visible',
        _s(
            _owner,
            PinState(
              loaded: true,
              isPinSet: true,
              preferences: _prefs(hidden: {for (final k in _allSales) k: true}),
            ),
            unlocked: true),
        '/sales',
        '/products'),
    _Case(
        'settings can never be hidden',
        _s(
            _owner,
            PinState(
              loaded: true,
              isPinSet: true,
              preferences: _prefs(hidden: {'settings': true}),
            ),
            unlocked: true),
        '/settings/bonus-rule',
        null),
    _Case(
        'visibility-exempt pages stay reachable',
        _s(
            _owner,
            PinState(
              loaded: true,
              isPinSet: true,
              preferences: _prefs(hidden: {'settings': true}),
            ),
            unlocked: true),
        '/about',
        null),
    _Case(
        'visibility applies without login PIN too',
        _s(
            _owner,
            PinState(
              loaded: true,
              isPinSet: true,
              preferences: _prefs(
                login: false,
                hidden: {'dataSync': true},
              ),
            )),
        '/lan',
        '/sales'),
    _Case(
        'reports disabled by policy',
        _s(_owner, _ownPin, unlocked: true, reports: false),
        '/reports',
        '/sales'),
    _Case(
        'cloud sync disabled by policy',
        _s(_owner, _ownPin, unlocked: true, cloudSync: false),
        '/cloud-sync',
        '/sales'),
    _Case('policy applies to pending staff without PIN',
        _s(_staffPending, _noPin, reports: false), '/reports', '/sales'),
    _Case(
        'first visible skips policy-disabled routes',
        _s(
            _owner,
            PinState(
              loaded: true,
              isPinSet: true,
              preferences: _prefs(hidden: {
                for (final k in [..._allSales, ..._allProducts]) k: true,
              }),
            ),
            unlocked: true,
            reports: false),
        '/',
        '/settings'),
    _Case(
        'hidden main tabs land on settings',
        _s(
            _owner,
            PinState(
              loaded: true,
              isPinSet: true,
              preferences: _prefs(hidden: {
                for (final k in [
                  ..._allSales,
                  ..._allProducts,
                  ..._allReports,
                  'settings',
                ])
                  k: true,
              }),
            ),
            unlocked: true),
        '/',
        '/settings'),
    _Case(
        'customer profile follows customer visibility',
        _s(
            _owner,
            PinState(
              loaded: true,
              isPinSet: true,
              preferences: _prefs(hidden: {
                for (final k in [
                  'viewCustomers',
                  'addCustomer',
                  'editCustomer',
                  'deleteCustomer',
                ])
                  k: true,
              }),
            ),
            unlocked: true),
        '/customers/c1',
        '/sales'),
    _Case('team page allowed', _s(_owner, _ownPin, unlocked: true), '/team',
        null),
    _Case('product deep link allowed', _s(_staff, _shopPin, unlocked: true),
        '/products/edit/p1', null),
  ];

  group('resolveRedirect table', () {
    for (final c in cases) {
      test(c.name, () {
        expect(_go(c.snapshot, c.location), c.expected,
            reason: '${c.snapshot} @ ${c.location}');
      });
    }
  });

  test('tampered with PIN, unlocked -> time lock', () {
    expect(
      _go(_s(_owner, _ownPin, unlocked: true, tampered: true), '/sales'),
      '/time-lock',
    );
  });

  test('stock receipts hide alone, or with Inventory', () {
    const stock = [
      'viewStockReceipts',
      'countStock',
      'receiveStock',
      'editStockReceipt',
      'deleteStockReceipt',
      'viewDaySales',
    ];
    PinState pin(List<String> hidden) => PinState(
        loaded: true,
        isPinSet: true,
        preferences: _prefs(hidden: {for (final k in hidden) k: true}));
    expect(isRouteAvailable('/inventory/stock-sheet', pin(const [])), isTrue);
    expect(isRouteAvailable('/inventory/stock-sheet', pin(stock)), isFalse);
    expect(isRouteAvailable('/inventory', pin(stock)), isTrue);
    expect(isRouteAvailable('/products', pin(stock)), isTrue);
    expect(
        isRouteAvailable('/inventory/stock-sheet', pin(_allProducts)), isFalse);
  });

  test('everything hidden falls back without looping', () {
    final allHidden = <String, bool>{
      for (final k in [
        ..._allSales,
        ..._allProducts,
        'reports',
        'viewFinancialReports',
        'viewInventoryReports',
        'exportReports',
        'settings',
        'viewCustomers',
        'addCustomer',
        'editCustomer',
        'deleteCustomer',
        'viewCategories',
        'addCategory',
        'editCategory',
        'deleteCategory',
        'dataSync',
      ])
        k: true,
    };
    final ownerPin = PinState(
      loaded: true,
      isPinSet: true,
      preferences: _prefs(hidden: allHidden),
    );
    // Settings is never hidden, so nobody is ever stranded.
    expect(_settle(_s(_owner, ownerPin, unlocked: true), '/'), '/settings');
    final staffPin = ownerPin.copyWith(usesShopOwnerPin: true, shopId: _shop);
    expect(_settle(_s(_staff, staffPin, unlocked: true), '/'), '/settings');
  });

  test('typical journeys settle where expected', () {
    // Cold start of a signed-in owner whose account is still loading.
    expect(_settle(_s(_unknown, PinState.initial), '/'), '/splash');
    // ...then the cached state arrives.
    expect(_settle(_s(_owner, _ownPin), '/splash'), '/pin-entry');
    expect(_settle(_s(_owner, _ownPin, unlocked: true), '/splash'), '/sales');
    expect(
      _settle(_s(_owner, _ownPin, unlocked: true), '/splash?from=%2Freports'),
      '/reports',
    );
    // Pending staff after sending a join request.
    expect(_settle(_s(_staffPending, _noPin), '/pending-approval'),
        '/pending-approval');
    expect(_settle(_s(_staffPending, _noPin), '/account-login'), '/sales');
    // Staff approved before the owner's PIN arrived.
    expect(_settle(_s(_staff, _noPin), '/sales'), '/shop-pin-waiting');
    // ...PIN imported.
    expect(_settle(_s(_staff, _shopPin), '/shop-pin-waiting'), '/pin-entry');
    // Owner's first launch after approval.
    expect(_settle(_s(_owner, _noPin), '/pending-approval'), '/pin-setup');
    // Local-only install, first launch.
    expect(_settle(_s(_firebaseDown, _noPin), '/sales'), '/pin-setup');
    // Cold start without a login PIN goes straight to the app.
    expect(_settle(_s(_owner, _ownPinNoLogin), '/'), '/sales');
    // License unblocked while on the lock page, PIN required.
    expect(_settle(_s(_owner, _ownPin), '/license-locked'), '/pin-entry');
  });

  test('every state and location settles without loops', () {
    const accounts = <AccountState>[
      _unknown,
      _signedOut,
      _noAccount,
      _businessPending,
      _businessRejected,
      _staffRejected,
      _staffPending,
      _owner,
      _staff,
      _firebaseDown,
      AccountState(
        stage: AccountStage.approved,
        firebaseUnavailable: true,
        role: AccountRole.staff,
        shopId: _shop,
      ),
      AccountState(stage: AccountStage.approved, shopId: _shop),
    ];
    final hiddenVariants = <Map<String, bool>>[
      const {},
      {for (final k in _allSales) k: true},
      {
        for (final k in [..._allSales, ..._allProducts, 'settings']) k: true,
      },
    ];
    final pins = <PinState>[
      PinState.initial,
      _noPin,
      for (final login in [true, false])
        for (final hidden in hiddenVariants)
          for (final inherited in [false, true])
            for (final shopId in [null, _shop, 'shop-2'])
              PinState(
                loaded: true,
                isPinSet: true,
                usesShopOwnerPin: inherited,
                shopId: shopId,
                preferences: _prefs(login: login, hidden: hidden),
              ),
    ];
    const locations = [
      '/',
      '/splash',
      '/splash?from=%2Freports',
      '/account-login',
      '/account-register',
      '/onboarding',
      '/onboarding/join-business',
      '/pending-approval',
      '/license-locked',
      '/time-lock',
      '/pin-setup',
      '/pin-setup?mode=change',
      '/pin-entry',
      '/pin-preferences',
      '/shop-pin-waiting',
      '/sales',
      '/products/p1',
      '/inventory/stock-sheet',
      '/categories',
      '/customers/c1',
      '/reports',
      '/settings',
      '/lan',
      '/cloud-sync',
      '/team',
      '/about',
      '/admin/shops',
    ];
    var checked = 0;
    for (final account in accounts) {
      for (final pin in pins) {
        for (final unlocked in [false, true]) {
          for (final tampered in [false, true]) {
            for (final blocked in [false, true]) {
              for (final policyOff in [false, true]) {
                final s = _s(
                  account,
                  pin.copyWith(sessionVerified: unlocked),
                  tampered: tampered,
                  blocked: blocked,
                  reports: !policyOff,
                  cloudSync: !policyOff,
                );
                expect(landingFor(s), isNot('/'), reason: '$s');
                for (final location in locations) {
                  _settle(s, location);
                  checked++;
                }
              }
            }
          }
        }
      }
    }
    expect(checked, greaterThan(100000));
  });

  group('shell tab for each route', () {
    const table = <String, ShellTab>{
      '/sales': ShellTab.sales,
      '/products': ShellTab.inventory,
      '/products/add': ShellTab.inventory,
      '/products/p1': ShellTab.inventory,
      '/products/edit/p1': ShellTab.inventory,
      '/categories': ShellTab.inventory,
      '/inventory': ShellTab.inventory,
      '/inventory/stock-sheet': ShellTab.inventory,
      '/reports': ShellTab.reports,
      '/settings': ShellTab.more,
      '/settings/bonus-rule': ShellTab.more,
      '/team': ShellTab.more,
      '/lan': ShellTab.more,
      '/cloud-sync': ShellTab.more,
      '/customers': ShellTab.more,
      '/customers/manage': ShellTab.more,
      '/customers/c1': ShellTab.more,
      '/hardware': ShellTab.more,
      '/share-app': ShellTab.more,
      '/help': ShellTab.more,
      '/about': ShellTab.more,
    };
    for (final entry in table.entries) {
      test(entry.key, () => expect(shellTabFor(entry.key), entry.value));
    }
    test('prefixes match whole segments only', () {
      expect(shellTabFor('/salesman'), ShellTab.more);
      expect(shellTabFor('/inventory-old'), ShellTab.more);
    });
  });

  group('isRouteAvailable', () {
    test('every tab is available by default', () {
      for (final tab in ShellTab.values) {
        expect(isRouteAvailable(tab.route, _noPin), isTrue, reason: tab.name);
      }
    });
    test('policy disables reports and cloud sync', () {
      expect(
          isRouteAvailable('/reports', _noPin, reportsEnabled: false), isFalse);
      expect(isRouteAvailable('/cloud-sync', _noPin, cloudSyncEnabled: false),
          isFalse);
      expect(isRouteAvailable('/sales', _noPin, reportsEnabled: false), isTrue);
    });
    test('preferences hide a tab only when all its features are hidden', () {
      final someSales = PinState(
        loaded: true,
        preferences: _prefs(hidden: {'createSale': true}),
      );
      expect(isRouteAvailable('/sales', someSales), isTrue);
      final noSales = PinState(
        loaded: true,
        preferences: _prefs(hidden: {for (final k in _allSales) k: true}),
      );
      expect(isRouteAvailable('/sales', noSales), isFalse);
      expect(isRouteAvailable('/sales/anything', noSales), isFalse);
    });
  });
}
