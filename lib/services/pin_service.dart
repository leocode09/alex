import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/account_state.dart';
import '../models/license_policy.dart';
import 'admin/license_service.dart';
import 'cloud/account_service.dart';
import 'cloud/firebase_init.dart';
import 'pin_state.dart';
import 'shop_pin_service.dart';

export 'pin_state.dart' show PinState;

/// Local PIN storage + the owner→staff shop PIN hand-off.
///
/// Everything the router gate needs is held in memory ([current] /
/// [state]): it is loaded once from SharedPreferences ([load]) and updated
/// synchronously by every write, so the redirect never awaits anything.
///
/// Network work is isolated in [refreshShopPin] (called by the sync
/// coordinator) and [applyRemoteShopPin] (used by the shop-PIN waiting
/// page's live listener). [ensurePinReady] is local-only.
class PinService {
  PinService._();
  static final PinService instance = PinService._();
  factory PinService() => instance;

  static const String _pinKey = 'user_pin';
  static const String _pinSetKey = 'pin_is_set';
  static const String _pinPreferencesKey = 'pin_preferences';
  static const String _usesShopPinKey = 'pin_uses_shop_owner';
  static const String _pinShopIdKey = 'pin_shop_id';

  /// Shop id whose PIN was changed locally by the owner but whose
  /// Firestore copy has not been acknowledged yet. While set, the local
  /// PIN wins over the cloud copy (and is re-published on refresh).
  static const String _publishPendingKey = 'pin_publish_pending_shop';

  /// Bumped whenever the stored PIN or its preferences change so UI that
  /// shows preference-derived state (e.g. the nav bar) can refresh.
  static final ValueNotifier<int> preferencesRevision = ValueNotifier<int>(0);

  /// Successful shop-PIN refreshes are not repeated within this window
  /// unless forced (app resumes are frequent; each refresh is a read).
  static const Duration _refreshMinInterval = Duration(minutes: 5);

  /// Mapping from a PIN preference key to the [FeatureKey] the super
  /// admin can force behind a PIN. A missing entry means the admin
  /// cannot force PIN for that action; the local preference is used.
  static const Map<String, FeatureKey> _pinKeyToFeature = {
    // Sales
    'createSale': FeatureKey.sales,
    'viewSalesHistory': FeatureKey.sales,
    'editReceipt': FeatureKey.sales,
    'deleteReceipt': FeatureKey.sales,
    'applyDiscount': FeatureKey.sales,
    'issueRefund': FeatureKey.sales,
    // Products / inventory
    'addProduct': FeatureKey.inventoryEdit,
    'editProduct': FeatureKey.inventoryEdit,
    'deleteProduct': FeatureKey.inventoryEdit,
    'viewProductDetails': FeatureKey.inventoryEdit,
    'adjustStock': FeatureKey.inventoryEdit,
    'scanBarcode': FeatureKey.inventoryEdit,
    // Reports
    'reports': FeatureKey.reports,
    'viewFinancialReports': FeatureKey.reports,
    'viewInventoryReports': FeatureKey.reports,
    'exportReports': FeatureKey.reports,
    // Sync
    'dataSync': FeatureKey.cloudSync,
  };

  /// Features an admin's "Force PIN" flag actually affects: those with at
  /// least one PIN-guarded action.
  static Set<FeatureKey> get forceableFeatures =>
      _pinKeyToFeature.values.toSet();

  static const Map<String, bool> _defaultRequirements = {
    'login': true,
    'settings': false,
    'addProduct': false,
    'editProduct': false,
    'deleteProduct': false,
    'viewProductDetails': false,
    'scanBarcode': false,
    'adjustStock': false,
    'createSale': false,
    'viewSalesHistory': false,
    'editReceipt': false,
    'deleteReceipt': false,
    'applyDiscount': false,
    'issueRefund': false,
    'addCategory': false,
    'editCategory': false,
    'deleteCategory': false,
    'viewCategories': false,
    'viewCustomers': false,
    'addCustomer': false,
    'editCustomer': false,
    'deleteCustomer': false,
    'viewEmployees': false,
    'addEmployee': false,
    'editEmployee': false,
    'deleteEmployee': false,
    'viewStores': false,
    'addStore': false,
    'editStore': false,
    'deleteStore': false,
    'reports': false,
    'viewFinancialReports': false,
    'viewInventoryReports': false,
    'exportReports': false,
    'hardwareSetup': false,
    'dataSync': false,
    'clearAllData': true,
    'managePromotions': false,
    'viewNotifications': false,
    'taxSettings': false,
    'receiptSettings': false,
    'changePin': true,
  };

  final ValueNotifier<PinState> _state = ValueNotifier(PinState.initial);
  String? _pin;
  String? _publishPendingShopId;
  Future<void>? _loading;
  int _localRevision = 0;
  final Map<String, Future<void>> _refreshInFlight = {};
  final Map<String, DateTime> _lastRefreshAt = {};

  /// Test hook replacing `AccountService().current`.
  @visibleForTesting
  AccountState Function()? debugAccountOverride;

  AccountState get _account =>
      debugAccountOverride?.call() ?? AccountService().current;

  /// Live PIN state for the router gate and UI.
  ValueListenable<PinState> get state => _state;

  /// Current PIN state (synchronous; `loaded` is false until [load]).
  PinState get current => _state.value;

  static String visiblePreferenceKey(String preferenceKey) =>
      PinState.visibleKey(preferenceKey);

  // ---------------------------------------------------------------------
  // Loading
  // ---------------------------------------------------------------------

  /// Reads the stored PIN state into memory once. Safe to call often.
  Future<void> load() {
    if (_state.value.loaded) {
      return Future.value();
    }
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final storedPin = prefs.getString(_pinKey);
      final pinSetFlag = prefs.getBool(_pinSetKey) ?? false;
      final validPin = storedPin != null && storedPin.length == 4;
      _pin = validPin ? storedPin : null;
      _publishPendingShopId = prefs.getString(_publishPendingKey);
      final shopId = prefs.getString(_pinShopIdKey);
      _state.value = PinState(
        loaded: true,
        isPinSet: pinSetFlag && validPin,
        usesShopOwnerPin: prefs.getBool(_usesShopPinKey) ?? false,
        shopId: shopId != null && shopId.isNotEmpty ? shopId : null,
        preferences: _decodeStoredPreferences(
          prefs.getString(_pinPreferencesKey),
        ),
        sessionVerified: _state.value.sessionVerified,
      );
    } catch (e) {
      _debug('load failed: $e');
      // Never leave the gate on the splash page: an unreadable store is
      // treated as "no PIN".
      _state.value = _state.value.copyWith(
        loaded: true,
        preferences: _withDefaultPreferences(const {}),
      );
    } finally {
      _loading = null;
    }
  }

  // ---------------------------------------------------------------------
  // Read API
  // ---------------------------------------------------------------------

  Future<bool> isPinSet() async {
    await load();
    return current.isPinSet;
  }

  Future<String?> getStoredPin() async {
    await load();
    return current.isPinSet ? _pin : null;
  }

  Future<bool> usesShopOwnerPin() async {
    await load();
    return current.usesShopOwnerPin;
  }

  /// True when this device may create or edit the shop PIN locally.
  /// Staff always inherit the owner-published shop PIN.
  Future<bool> canManagePinSettings() async {
    await load();
    return canManagePinFor(_account, current);
  }

  bool isSessionVerified() => current.sessionVerified;

  void clearSessionVerified() {
    _setState(current.copyWith(sessionVerified: false));
  }

  Future<bool> verifyPin(String pin) async {
    await load();
    final isValid = current.isPinSet && _pin != null && _pin == pin;
    if (isValid) {
      _setState(current.copyWith(sessionVerified: true));
    }
    return isValid;
  }

  Future<Map<String, bool>> getPinPreferences() async {
    await load();
    return Map<String, bool>.from(current.preferences);
  }

  Future<bool> isFeatureVisible(
    String featureKey, {
    bool defaultValue = true,
  }) async {
    await load();
    return current.preferences[visiblePreferenceKey(featureKey)] ??
        defaultValue;
  }

  // ---------------------------------------------------------------------
  // Shop PIN: local readiness (no network)
  // ---------------------------------------------------------------------

  /// LOCAL-ONLY. Makes the stored PIN consistent with [account] using
  /// what is already on this device and reports whether the shop PIN is
  /// in place (see [isShopPinReadyFor]).
  ///
  /// - Staff: imports the cached owner config for the current shop when
  ///   no matching imported PIN exists yet.
  /// - Owners: keep their own local PIN untouched; on a fresh device the
  ///   cached shop config is adopted; a PIN inherited from an earlier
  ///   staff membership is dropped.
  ///
  /// Fetching / publishing the cloud copy is [refreshShopPin]'s job.
  Future<bool> ensurePinReady({AccountState? account}) async {
    await load();
    final a = account ?? _account;
    await _dropForeignShopPin(a);
    if (!isShopPinGated(a)) {
      return current.isPinSet;
    }
    if (isShopPinReadyFor(a, current)) {
      return true;
    }
    final shopId = a.linkedShopId!;
    if (a.isStaff) {
      final cached = await ShopPinService().loadCachedForStaff(shopId);
      if (cached == null) {
        return isShopPinReadyFor(a, current);
      }
      await _storeShopPin(
        pin: cached.pin,
        preferences: cached.preferences,
        inherited: true,
        shopId: shopId,
      );
      return isShopPinReadyFor(a, current);
    }
    if (a.isOwner) {
      final cached = await ShopPinService().loadCachedForStaff(shopId);
      if (cached != null) {
        await _storeShopPin(
          pin: cached.pin,
          preferences: cached.preferences,
          inherited: false,
          shopId: shopId,
        );
      } else if (current.usesShopOwnerPin) {
        // Former staff device turned owner: the inherited PIN belongs to
        // another shop. The owner creates this shop's PIN instead.
        await clearShopOwnerPinMode();
      }
      return isShopPinReadyFor(a, current);
    }
    return current.isPinSet;
  }

  // ---------------------------------------------------------------------
  // Shop PIN: network (coordinator / waiting page)
  // ---------------------------------------------------------------------

  /// Network side of the shop PIN. Never throws and never waits for a
  /// Firestore write ack.
  ///
  /// - Approved staff: fetch the owner's PIN and import it when it
  ///   differs from the local copy.
  /// - Owners: publish the local PIN when it has unpublished changes or
  ///   the cloud has none; adopt the cloud PIN when another owner device
  ///   changed it (or this device has none).
  ///
  /// Does nothing for pending/unapproved members or local-only installs.
  /// Concurrent calls share one fetch; successful refreshes are not
  /// repeated within a few minutes unless [force] is set or the PIN is
  /// not ready on this device.
  Future<void> refreshShopPin(AccountState account,
      {bool force = false}) async {
    try {
      final shopId = account.linkedShopId;
      if (shopId == null ||
          !isShopPinGated(account) ||
          !FirebaseInit.available) {
        return;
      }
      await load();
      final inFlight = _refreshInFlight[shopId];
      if (inFlight != null) {
        await inFlight;
        return;
      }
      final last = _lastRefreshAt[shopId];
      final hasPendingPublish =
          account.isOwner && _publishPendingShopId == shopId;
      if (!force &&
          !hasPendingPublish &&
          last != null &&
          DateTime.now().difference(last) < _refreshMinInterval &&
          isShopPinReadyFor(account, current)) {
        return;
      }
      final future = _refresh(account, shopId);
      _refreshInFlight[shopId] = future;
      try {
        await future;
      } finally {
        _refreshInFlight.remove(shopId);
      }
    } catch (e) {
      _debug('refreshShopPin failed: $e');
    }
  }

  Future<void> _refresh(AccountState account, String shopId) async {
    if (account.isOwner &&
        _publishPendingShopId == shopId &&
        current.isPinSet &&
        !current.usesShopOwnerPin) {
      // Local edits win until acknowledged — no read needed.
      _publishInBackground(shopId);
      _lastRefreshAt[shopId] = DateTime.now();
      return;
    }
    final result = await ShopPinService().fetch(shopId);
    if (result.status != ShopPinLookup.error) {
      _lastRefreshAt[shopId] = DateTime.now();
    }
    await applyRemoteShopPin(account, result);
  }

  /// Applies a fetched / streamed shop PIN doc to local state (see
  /// [refreshShopPin] for the rules). Errors keep the last-known state.
  /// Never throws; never awaits a Firestore write.
  Future<void> applyRemoteShopPin(
    AccountState account,
    ShopPinFetchResult result,
  ) async {
    try {
      final shopId = account.linkedShopId;
      if (shopId == null || !isShopPinGated(account)) {
        return;
      }
      if (result.status == ShopPinLookup.error) {
        return;
      }
      await load();
      final config = result.config;
      if (account.isStaff) {
        if (config != null) {
          await _storeShopPin(
            pin: config.pin,
            preferences: config.preferences,
            inherited: true,
            shopId: shopId,
          );
        }
        // Missing: the owner has not published (yet). Keep whatever was
        // imported earlier rather than locking staff out.
        return;
      }
      if (!account.isOwner) {
        return;
      }
      final hasLocal = current.isPinSet &&
          !current.usesShopOwnerPin &&
          (current.shopId == null || current.shopId == shopId);
      if (_publishPendingShopId == shopId && hasLocal) {
        _publishInBackground(shopId);
        return;
      }
      if (config != null) {
        // Cloud is the shop's truth (another owner device may have
        // changed it). Writes only when something differs.
        await _storeShopPin(
          pin: config.pin,
          preferences: config.preferences,
          inherited: false,
          shopId: shopId,
        );
        return;
      }
      if (hasLocal && !result.fromCache) {
        // Server confirmed there is no shop PIN: publish ours.
        await _markPublishPending(shopId);
        _publishInBackground(shopId);
      }
    } catch (e) {
      _debug('applyRemoteShopPin failed: $e');
    }
  }

  /// Imports the owner's PIN on a staff device. No-op when unchanged.
  Future<void> importShopOwnerPin({
    required String pin,
    required Map<String, bool> preferences,
    String? shopId,
  }) async {
    await load();
    await _storeShopPin(
      pin: pin,
      preferences: preferences,
      inherited: true,
      shopId: shopId ?? _account.linkedShopId,
    );
  }

  /// A PIN bound to another shop (left over from a previous account on
  /// this phone) must never gate, unlock or be published for [account]'s
  /// shop. Kept only while its own publish is still pending.
  Future<void> _dropForeignShopPin(AccountState account) async {
    final shopId = account.linkedShopId;
    final pinShop = current.shopId;
    if (shopId == null || !current.isPinSet || pinShop == null) return;
    if (pinShop == shopId || _publishPendingShopId == pinShop) return;
    await clearShopOwnerPinMode();
  }

  /// Drops the shop's PIN from this device (leaving a shop / logging out):
  /// an imported staff PIN, and an owner PIN already published to the shop
  /// (it is restored from the cloud on the next login). A local-only PIN
  /// (no shop) and an owner PIN still waiting to publish are kept.
  Future<void> clearShopOwnerPinMode() async {
    await load();
    final prefs = await SharedPreferences.getInstance();
    final inherited = current.usesShopOwnerPin ||
        (current.shopId != null && _publishPendingShopId != current.shopId);
    await prefs.remove(_usesShopPinKey);
    if (inherited) {
      // A pending publish only ever refers to an owner's own PIN.
      await prefs.remove(_publishPendingKey);
      _publishPendingShopId = null;
      await prefs.remove(_pinKey);
      await prefs.setBool(_pinSetKey, false);
      await prefs.remove(_pinPreferencesKey);
      await prefs.remove(_pinShopIdKey);
      _pin = null;
      _setState(current.copyWith(
        isPinSet: false,
        usesShopOwnerPin: false,
        shopId: null,
        preferences: _withDefaultPreferences(const {}),
        sessionVerified: false,
      ));
    } else {
      _setState(current.copyWith(
        usesShopOwnerPin: false,
        sessionVerified: false,
      ));
    }
  }

  /// Writes an owner-published PIN locally. Only touches storage (and
  /// only resets the session) when something actually differs.
  Future<bool> _storeShopPin({
    required String pin,
    required Map<String, bool> preferences,
    required bool inherited,
    required String? shopId,
  }) async {
    if (pin.length != 4) {
      return false;
    }
    final merged = _withDefaultPreferences(preferences);
    final s = current;
    final pinChanged = !s.isPinSet || _pin != pin;
    if (!pinChanged &&
        s.usesShopOwnerPin == inherited &&
        s.shopId == shopId &&
        mapEquals(s.preferences, merged)) {
      return false;
    }
    final prefs = await SharedPreferences.getInstance();
    if (pinChanged) {
      await prefs.setString(_pinKey, pin);
      await prefs.setBool(_pinSetKey, true);
    }
    if (s.usesShopOwnerPin != inherited) {
      await prefs.setBool(_usesShopPinKey, inherited);
    }
    if (s.shopId != shopId) {
      if (shopId == null) {
        await prefs.remove(_pinShopIdKey);
      } else {
        await prefs.setString(_pinShopIdKey, shopId);
      }
    }
    if (!mapEquals(s.preferences, merged)) {
      await prefs.setString(_pinPreferencesKey, jsonEncode(merged));
    }
    _pin = pin;
    _setState(current.copyWith(
      isPinSet: true,
      usesShopOwnerPin: inherited,
      shopId: shopId,
      preferences: merged,
      sessionVerified: pinChanged ? false : null,
    ));
    return true;
  }

  // ---------------------------------------------------------------------
  // Owner / local writes
  // ---------------------------------------------------------------------

  /// Saves a new PIN with its preferences. Returns false only when this
  /// device may not manage the PIN; publishing to the shop happens in
  /// the background (retried by [refreshShopPin] until acknowledged).
  Future<bool> setPin(
    String pin, {
    // Auth & General
    bool requireOnLogin = true,
    bool requireOnSettings = false,

    // Products
    bool requireOnAddProduct = false,
    bool requireOnEditProduct = false,
    bool requireOnDeleteProduct = false,
    bool requireOnViewProductDetails = false,
    bool requireOnScanBarcode = false,
    bool requireOnAdjustStock = false,

    // Sales
    bool requireOnCreateSale = false,
    bool requireOnViewSalesHistory = false,
    bool requireOnEditReceipt = false,
    bool requireOnDeleteReceipt = false,
    bool requireOnApplyDiscount = false,
    bool requireOnIssueRefund = false,

    // Categories
    bool requireOnAddCategory = false,
    bool requireOnEditCategory = false,
    bool requireOnDeleteCategory = false,
    bool requireOnViewCategories = false,

    // Customers
    bool requireOnViewCustomers = false,
    bool requireOnAddCustomer = false,
    bool requireOnEditCustomer = false,
    bool requireOnDeleteCustomer = false,

    // Employees
    bool requireOnViewEmployees = false,
    bool requireOnAddEmployee = false,
    bool requireOnEditEmployee = false,
    bool requireOnDeleteEmployee = false,

    // Stores
    bool requireOnViewStores = false,
    bool requireOnAddStore = false,
    bool requireOnEditStore = false,
    bool requireOnDeleteStore = false,

    // Reports & Analytics
    bool requireOnReports = false,
    bool requireOnViewFinancialReports = false,
    bool requireOnViewInventoryReports = false,
    bool requireOnExportReports = false,

    // System & Data Management
    bool requireOnHardwareSetup = false,
    bool requireOnDataSync = false,
    bool requireOnClearAllData = true,
    bool requireOnManagePromotions = false,
    bool requireOnViewNotifications = false,

    // Settings Subsections
    bool requireOnTaxSettings = false,
    bool requireOnReceiptSettings = false,
    bool requireOnChangePin = true,
  }) async {
    if (pin.length != 4 || !await canManagePinSettings()) {
      return false;
    }
    // Keep existing visibility flags; replace the requirement flags.
    final preferences = <String, bool>{
      ...current.preferences,
      'login': requireOnLogin,
      'settings': requireOnSettings,
      'addProduct': requireOnAddProduct,
      'editProduct': requireOnEditProduct,
      'deleteProduct': requireOnDeleteProduct,
      'viewProductDetails': requireOnViewProductDetails,
      'scanBarcode': requireOnScanBarcode,
      'adjustStock': requireOnAdjustStock,
      'createSale': requireOnCreateSale,
      'viewSalesHistory': requireOnViewSalesHistory,
      'editReceipt': requireOnEditReceipt,
      'deleteReceipt': requireOnDeleteReceipt,
      'applyDiscount': requireOnApplyDiscount,
      'issueRefund': requireOnIssueRefund,
      'addCategory': requireOnAddCategory,
      'editCategory': requireOnEditCategory,
      'deleteCategory': requireOnDeleteCategory,
      'viewCategories': requireOnViewCategories,
      'viewCustomers': requireOnViewCustomers,
      'addCustomer': requireOnAddCustomer,
      'editCustomer': requireOnEditCustomer,
      'deleteCustomer': requireOnDeleteCustomer,
      'viewEmployees': requireOnViewEmployees,
      'addEmployee': requireOnAddEmployee,
      'editEmployee': requireOnEditEmployee,
      'deleteEmployee': requireOnDeleteEmployee,
      'viewStores': requireOnViewStores,
      'addStore': requireOnAddStore,
      'editStore': requireOnEditStore,
      'deleteStore': requireOnDeleteStore,
      'reports': requireOnReports,
      'viewFinancialReports': requireOnViewFinancialReports,
      'viewInventoryReports': requireOnViewInventoryReports,
      'exportReports': requireOnExportReports,
      'hardwareSetup': requireOnHardwareSetup,
      'dataSync': requireOnDataSync,
      'clearAllData': requireOnClearAllData,
      'managePromotions': requireOnManagePromotions,
      'viewNotifications': requireOnViewNotifications,
      'taxSettings': requireOnTaxSettings,
      'receiptSettings': requireOnReceiptSettings,
      'changePin': requireOnChangePin,
    };
    await _writeOwnPin(pin: pin, preferences: preferences);
    return true;
  }

  /// Changes the PIN, keeping preferences. See [setPin] for the return.
  Future<bool> updatePin(String pin) async {
    if (pin.length != 4 || !await canManagePinSettings()) {
      return false;
    }
    await _writeOwnPin(pin: pin, preferences: current.preferences);
    return true;
  }

  Future<void> updatePinPreferences(Map<String, bool> preferences) async {
    if (!await canManagePinSettings()) {
      return;
    }
    final pin = _pin;
    if (!current.isPinSet || pin == null) {
      // Preferences without a PIN: store locally only.
      final merged = _withDefaultPreferences(preferences);
      if (mapEquals(current.preferences, merged)) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_pinPreferencesKey, jsonEncode(merged));
      _setState(current.copyWith(preferences: merged));
      return;
    }
    await _writeOwnPin(pin: pin, preferences: preferences);
  }

  /// Stores a PIN the user manages themselves (owner / local-only) and,
  /// for an owner of a cloud shop, publishes it in the background.
  Future<void> _writeOwnPin({
    required String pin,
    required Map<String, bool> preferences,
  }) async {
    final account = _account;
    final shopId = account.isOwner ? account.linkedShopId : null;
    // Only an owner's PIN is bound to (and published for) a shop; any other
    // self-managed PIN is local to this device.
    final changed = await _storeShopPin(
      pin: pin,
      preferences: preferences,
      inherited: false,
      shopId: shopId,
    );
    if (shopId == null || account.firebaseUnavailable) {
      return;
    }
    if (changed || _publishPendingShopId == shopId) {
      await _markPublishPending(shopId);
      _publishInBackground(shopId);
    }
  }

  /// Records (locally, before any network) that [shopId]'s cloud copy is
  /// behind this device, so restarts and later refreshes re-publish.
  Future<void> _markPublishPending(String shopId) async {
    _localRevision++;
    if (_publishPendingShopId == shopId) return;
    _publishPendingShopId = shopId;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_publishPendingKey, shopId);
    } catch (e) {
      _debug('pending flag write failed: $e');
    }
  }

  /// Fire-and-forget publish of the local PIN. Clears the pending flag
  /// only when the server acknowledged the latest local revision.
  void _publishInBackground(String shopId) {
    final pin = _pin;
    if (!current.isPinSet || pin == null || current.usesShopOwnerPin) {
      return;
    }
    final revision = _localRevision;
    unawaited(ShopPinService()
        .publish(
      shopId: shopId,
      pin: pin,
      preferences: Map<String, bool>.from(current.preferences),
    )
        .then((ok) async {
      if (!ok ||
          revision != _localRevision ||
          _publishPendingShopId != shopId) {
        return;
      }
      _publishPendingShopId = null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_publishPendingKey);
    }).catchError((Object e) {
      _debug('background publish failed: $e');
    }));
  }

  Future<void> clearPin() async {
    if (!await canManagePinSettings()) {
      return;
    }
    final account = _account;
    if (FirebaseInit.available &&
        account.stage == AccountStage.approved &&
        account.shopId != null) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_pinKey);
    await prefs.setBool(_pinSetKey, false);
    await prefs.remove(_pinPreferencesKey);
    await prefs.remove(_usesShopPinKey);
    await prefs.remove(_pinShopIdKey);
    _pin = null;
    _setState(current.copyWith(
      isPinSet: false,
      usesShopOwnerPin: false,
      shopId: null,
      preferences: _withDefaultPreferences(const {}),
      sessionVerified: false,
    ));
  }

  // ---------------------------------------------------------------------
  // Requirement lookups
  // ---------------------------------------------------------------------

  /// Returns the final "PIN required" decision, honouring both the
  /// device's local preference and any admin-forced PIN.
  bool _applyPolicyOverride(String prefKey, bool localRequired) {
    if (localRequired) {
      return true;
    }
    final feature = _pinKeyToFeature[prefKey];
    if (feature == null) {
      return false;
    }
    return LicenseService().current.isPinForced(feature);
  }

  Future<bool> _required(String key, {bool policy = true}) async {
    await load();
    final local =
        current.preferences[key] ?? _defaultRequirements[key] ?? false;
    return policy ? _applyPolicyOverride(key, local) : local;
  }

  // Auth & General
  Future<bool> isPinRequiredForLogin() => _required('login');
  Future<bool> isPinRequiredForSettings() => _required('settings');

  // Products
  Future<bool> isPinRequiredForAddProduct() => _required('addProduct');
  Future<bool> isPinRequiredForEditProduct() => _required('editProduct');
  Future<bool> isPinRequiredForDeleteProduct() => _required('deleteProduct');
  Future<bool> isPinRequiredForViewProductDetails() =>
      _required('viewProductDetails');
  Future<bool> isPinRequiredForScanBarcode() => _required('scanBarcode');
  Future<bool> isPinRequiredForAdjustStock() => _required('adjustStock');

  // Sales
  Future<bool> isPinRequiredForCreateSale() => _required('createSale');
  Future<bool> isPinRequiredForViewSalesHistory() =>
      _required('viewSalesHistory');
  Future<bool> isPinRequiredForEditReceipt() => _required('editReceipt');
  Future<bool> isPinRequiredForDeleteReceipt() => _required('deleteReceipt');
  Future<bool> isPinRequiredForApplyDiscount() => _required('applyDiscount');
  Future<bool> isPinRequiredForIssueRefund() => _required('issueRefund');

  // Categories
  Future<bool> isPinRequiredForAddCategory() =>
      _required('addCategory', policy: false);
  Future<bool> isPinRequiredForEditCategory() =>
      _required('editCategory', policy: false);
  Future<bool> isPinRequiredForDeleteCategory() =>
      _required('deleteCategory', policy: false);
  Future<bool> isPinRequiredForViewCategories() =>
      _required('viewCategories', policy: false);

  // Customers
  Future<bool> isPinRequiredForViewCustomers() =>
      _required('viewCustomers', policy: false);
  Future<bool> isPinRequiredForAddCustomer() =>
      _required('addCustomer', policy: false);
  Future<bool> isPinRequiredForEditCustomer() =>
      _required('editCustomer', policy: false);
  Future<bool> isPinRequiredForDeleteCustomer() =>
      _required('deleteCustomer', policy: false);

  // Employees
  Future<bool> isPinRequiredForViewEmployees() =>
      _required('viewEmployees', policy: false);
  Future<bool> isPinRequiredForAddEmployee() =>
      _required('addEmployee', policy: false);
  Future<bool> isPinRequiredForEditEmployee() =>
      _required('editEmployee', policy: false);
  Future<bool> isPinRequiredForDeleteEmployee() =>
      _required('deleteEmployee', policy: false);

  // Stores
  Future<bool> isPinRequiredForViewStores() =>
      _required('viewStores', policy: false);
  Future<bool> isPinRequiredForAddStore() =>
      _required('addStore', policy: false);
  Future<bool> isPinRequiredForEditStore() =>
      _required('editStore', policy: false);
  Future<bool> isPinRequiredForDeleteStore() =>
      _required('deleteStore', policy: false);

  // Reports & Analytics
  Future<bool> isPinRequiredForReports() => _required('reports');
  Future<bool> isPinRequiredForViewFinancialReports() =>
      _required('viewFinancialReports');
  Future<bool> isPinRequiredForViewInventoryReports() =>
      _required('viewInventoryReports');
  Future<bool> isPinRequiredForExportReports() => _required('exportReports');

  // System & Data Management
  Future<bool> isPinRequiredForHardwareSetup() => _required('hardwareSetup');
  Future<bool> isPinRequiredForDataSync() => _required('dataSync');
  Future<bool> isPinRequiredForClearAllData() =>
      _required('clearAllData', policy: false);
  Future<bool> isPinRequiredForManagePromotions() =>
      _required('managePromotions', policy: false);
  Future<bool> isPinRequiredForViewNotifications() =>
      _required('viewNotifications', policy: false);

  // Settings Subsections
  Future<bool> isPinRequiredForTaxSettings() =>
      _required('taxSettings', policy: false);
  Future<bool> isPinRequiredForReceiptSettings() =>
      _required('receiptSettings', policy: false);
  Future<bool> isPinRequiredForChangePin() =>
      _required('changePin', policy: false);

  // ---------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------

  void _setState(PinState next) {
    final previous = _state.value;
    if (next == previous) return;
    _state.value = next;
    if (next.isPinSet != previous.isPinSet ||
        !mapEquals(next.preferences, previous.preferences)) {
      preferencesRevision.value = preferencesRevision.value + 1;
    }
  }

  static Map<String, bool> _decodeStoredPreferences(String? raw) {
    if (raw == null) {
      return _withDefaultPreferences(const {});
    }
    try {
      final decoded = jsonDecode(raw);
      final sanitized = <String, bool>{};
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          if (entry.value is bool) {
            sanitized['${entry.key}'] = entry.value as bool;
          }
        }
      }
      return _withDefaultPreferences(sanitized);
    } catch (_) {
      return _withDefaultPreferences(const {});
    }
  }

  static Map<String, bool> _withDefaultPreferences(
    Map<String, bool> preferences,
  ) {
    return Map<String, bool>.unmodifiable(<String, bool>{
      ..._defaultRequirements,
      for (final key in _defaultRequirements.keys)
        PinState.visibleKey(key): true,
      ...preferences,
    });
  }

  static void _debug(String message) {
    if (kDebugMode) {
      debugPrint('PinService: $message');
    }
  }

  /// Test hook: forget all in-memory state so the next call reloads
  /// from (mocked) SharedPreferences.
  @visibleForTesting
  void resetForTest() {
    _state.value = PinState.initial;
    _pin = null;
    _publishPendingShopId = null;
    _loading = null;
    _localRevision = 0;
    _refreshInFlight.clear();
    _lastRefreshAt.clear();
    debugAccountOverride = null;
  }
}
