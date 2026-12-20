import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/account_state.dart';
import '../models/license_policy.dart';
import 'admin/install_id_service.dart';
import 'admin/license_service.dart';
import 'cloud/account_service.dart';
import 'cloud/firebase_init.dart';
import 'pin_features.dart';
import 'pin_layout.dart';
import 'pin_state.dart';
import 'shop_pin_service.dart';

export 'pin_features.dart';
export 'pin_layout.dart' show PinLayout, DevicePinSettings;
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
///
/// [current]`.preferences` is what THIS phone uses. In a cloud shop it
/// comes from the shop's [PinLayout] (kept in [layout]): the phone's own
/// settings when the owner gave it some, otherwise the staff settings on
/// a staff phone and full access on an owner phone. The owner edits the
/// layout and publishes it whole; changing the staff settings never
/// changes an owner phone.
class PinService {
  PinService._();
  static final PinService instance = PinService._();
  factory PinService() => instance;

  static const String _pinKey = 'user_pin';
  static const String _pinSetKey = 'pin_is_set';
  static const String _pinPreferencesKey = 'pin_preferences';
  static const String _usesShopPinKey = 'pin_uses_shop_owner';
  static const String _pinShopIdKey = 'pin_shop_id';

  /// The shop's [PinLayout] as last published or imported (JSON).
  static const String _pinLayoutKey = 'pin_layout';

  /// Shop id whose PIN was changed locally by the owner but whose
  /// Firestore copy has not been acknowledged yet. While set, the local
  /// PIN wins over the cloud copy (and is re-published on refresh).
  static const String _publishPendingKey = 'pin_publish_pending_shop';

  // Wrong-PIN lockout, persisted so a restart does not reset it.
  static const String _failedCountKey = 'pin_failed_count';
  static const String _lockedUntilKey = 'pin_locked_until_ms';

  /// Wrong PINs allowed before the first wait.
  static const int freeAttempts = 5;

  /// Successful shop-PIN refreshes are not repeated within this window
  /// unless forced (app resumes are frequent; each refresh is a read).
  static const Duration _refreshMinInterval = Duration(minutes: 5);

  /// Features an admin's "Force PIN" flag actually affects: those with at
  /// least one PIN-guarded action.
  static Set<FeatureKey> get forceableFeatures => PinFeatures.forceable;

  final ValueNotifier<PinState> _state = ValueNotifier(PinState.initial);
  String? _pin;
  PinLayout _layout = const PinLayout();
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

  /// Test hook replacing [InstallIdService.ensure].
  @visibleForTesting
  Future<String> Function()? debugInstallId;

  /// This phone's id in the shop's [PinLayout].
  Future<String> thisDeviceId() =>
      debugInstallId?.call() ?? InstallIdService.ensure();

  /// The shop's PIN layout as this phone last saw it (synchronous; empty
  /// until [load]).
  PinLayout get layout => _layout;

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
      _failedAttempts = prefs.getInt(_failedCountKey) ?? 0;
      final lockedMs = prefs.getInt(_lockedUntilKey);
      _lockedUntil = lockedMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lockedMs);
      final shopId = prefs.getString(_pinShopIdKey);
      final preferences = _decodeStoredPreferences(
        prefs.getString(_pinPreferencesKey),
      );
      // Before 1.0.32 every phone used one shared map, which is what staff
      // phones still get by default. It is saved as the layout at the
      // first write ([_storeLayout]), before an owner phone moves to its
      // own settings.
      final storedLayout = _decodeLayout(prefs.getString(_pinLayoutKey));
      _layoutSaved = storedLayout != null;
      _layout = storedLayout ??
          (prefs.containsKey(_pinPreferencesKey)
              ? PinLayout(staffDefault: preferences)
              : const PinLayout());
      _state.value = PinState(
        loaded: true,
        isPinSet: pinSetFlag && validPin,
        usesShopOwnerPin: prefs.getBool(_usesShopPinKey) ?? false,
        shopId: shopId != null && shopId.isNotEmpty ? shopId : null,
        preferences: preferences,
        sessionVerified: _state.value.sessionVerified,
      );
    } catch (e) {
      _debug('load failed: $e');
      // Never leave the gate on the splash page: an unreadable store is
      // treated as "no PIN".
      _state.value = _state.value.copyWith(
        loaded: true,
        preferences: completePinPreferences(const {}),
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

  /// True when this device may create or edit the shop PIN locally.
  /// Staff always inherit the owner-published shop PIN.
  Future<bool> canManagePinSettings() async {
    await load();
    return canManagePinFor(_account, current);
  }

  void clearSessionVerified() {
    _setState(current.copyWith(sessionVerified: false));
  }

  /// Checks [pin]. Wrong PINs count towards a lockout: after
  /// [freeAttempts] failures each further one makes the keypad wait
  /// (30 s, then 1, 5 and 15 min), persisted across restarts. While
  /// locked, every attempt fails without being checked.
  Future<bool> verifyPin(String pin) async {
    await load();
    if (lockedFor() > Duration.zero) return false;
    final isValid = current.isPinSet && _pin != null && _pin == pin;
    if (isValid) {
      _setState(current.copyWith(sessionVerified: true));
      if (_failedAttempts != 0 || _lockedUntil != null) {
        _failedAttempts = 0;
        _lockedUntil = null;
        await _saveLockout();
      }
    } else {
      _failedAttempts++;
      final wait = lockoutAfter(_failedAttempts);
      _lockedUntil = wait == Duration.zero ? null : _now().add(wait);
      await _saveLockout();
    }
    return isValid;
  }

  int _failedAttempts = 0;
  DateTime? _lockedUntil;

  /// Clock used by the lockout (tests replace it).
  @visibleForTesting
  DateTime Function() debugNow = DateTime.now;
  DateTime _now() => debugNow();

  /// How long the keypad must wait after [failures] wrong PINs in a row.
  static Duration lockoutAfter(int failures) {
    final extra = failures - freeAttempts;
    if (extra < 0) return Duration.zero;
    const steps = [
      Duration(seconds: 30),
      Duration(minutes: 1),
      Duration(minutes: 5),
    ];
    return extra < steps.length ? steps[extra] : const Duration(minutes: 15);
  }

  /// Time left before another PIN may be tried (zero when not locked).
  Duration lockedFor() {
    final until = _lockedUntil;
    if (until == null) return Duration.zero;
    final now = _now();
    final left = until.difference(now);
    // A clock moved far back must not lock the keypad for hours: restart
    // the wait from the step length so the countdown runs down again.
    final cap = lockoutAfter(_failedAttempts);
    if (left > cap) {
      _lockedUntil = now.add(cap);
      unawaited(_saveLockout());
      return cap;
    }
    return left.isNegative ? Duration.zero : left;
  }

  Future<void> _saveLockout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_failedAttempts == 0) {
        await prefs.remove(_failedCountKey);
      } else {
        await prefs.setInt(_failedCountKey, _failedAttempts);
      }
      final until = _lockedUntil;
      if (until == null) {
        await prefs.remove(_lockedUntilKey);
      } else {
        await prefs.setInt(_lockedUntilKey, until.millisecondsSinceEpoch);
      }
    } catch (e) {
      _debug('lockout save failed: $e');
    }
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
      if (a.isOwner) {
        // A phone updated from a release where the owner phone followed
        // the staff settings (or whose role changed) moves to its own.
        await _applyOwnSettings(owner: true);
      }
      return true;
    }
    final shopId = a.linkedShopId!;
    if (a.isStaff) {
      final cached = await ShopPinService().loadCachedForStaff(shopId);
      if (cached == null) {
        return isShopPinReadyFor(a, current);
      }
      await _adopt(cached, inherited: true, shopId: shopId);
      return isShopPinReadyFor(a, current);
    }
    if (a.isOwner) {
      final cached = await ShopPinService().loadCachedForStaff(shopId);
      if (cached != null) {
        await _adopt(cached, inherited: false, shopId: shopId);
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
          await _adopt(config, inherited: true, shopId: shopId);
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
        await _adopt(config, inherited: false, shopId: shopId);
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

  /// An owner is switching this phone to their shop [shopId]
  /// (ShopSwitchService): takes that shop's PIN now, so the owner keeps
  /// working (an unlocked session stays unlocked) instead of being sent to
  /// create a PIN. [fetched] is the target's PIN doc as just read, or an
  /// error offline (the cached copy is used then). A shop with no PIN yet
  /// gets this phone's PIN and staff settings, without the other shop's
  /// per-phone entries; it is published once the server confirmed the
  /// shop has none. Never throws.
  Future<void> prepareShopSwitch(
      String shopId, ShopPinFetchResult fetched) async {
    try {
      await load();
      final config =
          fetched.config ?? await ShopPinService().loadCachedForStaff(shopId);
      if (config != null) {
        await _adopt(config, inherited: false, shopId: shopId);
        return;
      }
      final pin = _pin;
      if (!current.isPinSet || pin == null) return;
      final layout = PinLayout(staffDefault: _layout.staffDefault);
      await _storeLayout(layout);
      await _storeShopPin(
        pin: pin,
        preferences: layout.effectiveFor(await thisDeviceId(), owner: true),
        inherited: false,
        shopId: shopId,
      );
      if (fetched.status == ShopPinLookup.missing && !fetched.fromCache) {
        await _markPublishPending(shopId);
      }
    } catch (e) {
      _debug('prepareShopSwitch failed: $e');
    }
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
      await prefs.remove(_pinLayoutKey);
      _pin = null;
      _layout = const PinLayout();
      _setState(current.copyWith(
        isPinSet: false,
        usesShopOwnerPin: false,
        shopId: null,
        preferences: completePinPreferences(const {}),
        sessionVerified: false,
      ));
    } else {
      _setState(current.copyWith(
        usesShopOwnerPin: false,
        sessionVerified: false,
      ));
    }
  }

  /// Writes an owner-published PIN locally. Only touches storage when
  /// something actually differs, and never resets the PIN session.
  Future<bool> _storeShopPin({
    required String pin,
    required Map<String, bool> preferences,
    required bool inherited,
    required String? shopId,
  }) async {
    if (pin.length != 4) {
      return false;
    }
    final merged = completePinPreferences(preferences);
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
    // A PIN change never re-locks a session that is already unlocked:
    // the owner who just typed the new PIN twice, and staff or other owner
    // phones importing it mid-sale, keep working. The new PIN is asked at
    // the next lock (restart, account change). A device that was not
    // unlocked stays locked (sessionVerified is only set by verifyPin).
    _setState(current.copyWith(
      isPinSet: true,
      usesShopOwnerPin: inherited,
      shopId: shopId,
      preferences: merged,
    ));
    return true;
  }

  /// Takes a published shop PIN: the PIN, the shop's layout, and the
  /// settings it gives this phone.
  Future<void> _adopt(
    ShopPinConfig config, {
    required bool inherited,
    required String shopId,
  }) async {
    final layout = config.layout;
    await _storeLayout(layout);
    await _storeShopPin(
      pin: config.pin,
      preferences: layout.effectiveFor(await thisDeviceId(), owner: !inherited),
      inherited: inherited,
      shopId: shopId,
    );
  }

  /// Re-derives this phone's settings from the stored layout.
  Future<void> _applyOwnSettings({required bool owner}) async {
    await _storeLayout(_layout);
    final effective = _layout.effectiveFor(await thisDeviceId(), owner: owner);
    final pin = _pin;
    if (current.isPinSet && pin != null) {
      await _storeShopPin(
        pin: pin,
        preferences: effective,
        inherited: current.usesShopOwnerPin,
        shopId: current.shopId,
      );
    } else {
      await _storeOwnPreferences(effective);
    }
  }

  /// Saves [next] as the shop's layout. True when it differs from the
  /// previous one.
  Future<bool> _storeLayout(PinLayout next) async {
    final previous = _layout;
    if (next == previous && _layoutSaved) return false;
    _layout = next;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_pinLayoutKey, jsonEncode(next.toJson()));
      _layoutSaved = true;
    } catch (e) {
      _debug('layout save failed: $e');
    }
    return next != previous;
  }

  bool _layoutSaved = false;

  /// This phone's settings without touching the PIN (no PIN set yet).
  Future<bool> _storeOwnPreferences(Map<String, bool> preferences) async {
    final merged = completePinPreferences(preferences);
    if (mapEquals(current.preferences, merged)) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_pinPreferencesKey, jsonEncode(merged));
    _setState(current.copyWith(preferences: merged));
    return true;
  }

  // ---------------------------------------------------------------------
  // Owner / local writes
  // ---------------------------------------------------------------------

  /// An owner whose PIN belongs to (and is published for) a shop.
  static bool _ownsShop(AccountState a) => a.isOwner && a.linkedShopId != null;

  /// The shop whose [layout] this phone edits: set for the shop's owner,
  /// null elsewhere (staff, local-only installs).
  String? get layoutShopId =>
      _ownsShop(_account) ? _account.linkedShopId : null;

  /// The choices first-run PIN setup starts from: the staff settings for
  /// a shop owner, this phone's own otherwise.
  Future<Map<String, bool>> preferencesForSetup() async {
    await load();
    if (_ownsShop(_account)) {
      return completePinPreferences(_layout.staffDefault);
    }
    return Map<String, bool>.from(current.preferences);
  }

  /// Saves a new PIN with its preferences (merged over the current ones,
  /// so visibility flags and keys unknown to this version are kept). For
  /// a shop owner [preferences] are the staff settings: the owner's own
  /// phone keeps its own. Returns false only when this device may not
  /// manage the PIN; publishing to the shop happens in the background
  /// (retried by [refreshShopPin] until acknowledged).
  Future<bool> setPin(String pin, {Map<String, bool>? preferences}) async {
    if (pin.length != 4 || !await canManagePinSettings()) {
      return false;
    }
    if (_ownsShop(_account)) {
      await _writeOwnPin(
        pin: pin,
        layout: preferences == null
            ? _layout
            : _layout.withStaffDefault({
                ...completePinPreferences(_layout.staffDefault),
                ...preferences,
              }),
      );
    } else {
      await _writeOwnPin(
        pin: pin,
        localPreferences: {...current.preferences, ...?preferences},
      );
    }
    return true;
  }

  /// Changes the PIN, keeping preferences. See [setPin] for the return.
  Future<bool> updatePin(String pin) async {
    if (pin.length != 4 || !await canManagePinSettings()) {
      return false;
    }
    await _writeOwnPin(pin: pin);
    return true;
  }

  /// Saves THIS phone's settings. For a shop owner they become the phone's
  /// own entry in the layout (staff phones are untouched). Returns false
  /// when this device may not manage the PIN.
  Future<bool> updatePinPreferences(Map<String, bool> preferences) async {
    if (!await canManagePinSettings()) {
      return false;
    }
    if (_ownsShop(_account)) {
      final id = await thisDeviceId();
      return updatePinLayout(_layout.withDevice(
        id,
        DevicePinSettings(
          name: _layout.devices[id]?.name,
          preferences: completePinPreferences(preferences),
        ),
      ));
    }
    final pin = _pin;
    if (!current.isPinSet || pin == null) {
      // Preferences without a PIN: store locally only.
      await _storeOwnPreferences(preferences);
      return true;
    }
    await _writeOwnPin(pin: pin, localPreferences: preferences);
    return true;
  }

  /// Saves the shop's whole PIN layout (staff settings and each phone's
  /// own) and publishes it with the PIN. Owners of a shop only.
  Future<bool> updatePinLayout(PinLayout layout) async {
    if (!await canManagePinSettings() || !_ownsShop(_account)) {
      return false;
    }
    final pin = _pin;
    if (!current.isPinSet || pin == null) {
      // No PIN yet: kept on this phone and published with the PIN.
      await _storeLayout(layout);
      await _storeOwnPreferences(
        layout.effectiveFor(await thisDeviceId(), owner: true),
      );
      return true;
    }
    await _writeOwnPin(pin: pin, layout: layout);
    return true;
  }

  /// Stores a PIN the user manages themselves (owner / local-only) and,
  /// for an owner of a cloud shop, publishes it with the shop's layout in
  /// the background. A shop owner's phone takes its settings from
  /// [layout] (default: the stored one); any other self-managed PIN uses
  /// [localPreferences] (default: the current ones).
  Future<void> _writeOwnPin({
    required String pin,
    PinLayout? layout,
    Map<String, bool>? localPreferences,
  }) async {
    final account = _account;
    // Only an owner's PIN is bound to (and published for) a shop; any other
    // self-managed PIN is local to this device.
    final shopId = _ownsShop(account) ? account.linkedShopId : null;
    final bool changed;
    if (shopId != null) {
      final next = layout ?? _layout;
      final layoutChanged = await _storeLayout(next);
      final pinChanged = await _storeShopPin(
        pin: pin,
        preferences: next.effectiveFor(await thisDeviceId(), owner: true),
        inherited: false,
        shopId: shopId,
      );
      changed = layoutChanged || pinChanged;
    } else {
      changed = await _storeShopPin(
        pin: pin,
        preferences: localPreferences ?? current.preferences,
        inherited: false,
        shopId: null,
      );
    }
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
      layout: _layout,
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

  // ---------------------------------------------------------------------
  // Requirement lookups
  // ---------------------------------------------------------------------

  /// Whether the PIN is required for [key] (a [PinKeys] value): the
  /// device's preference, or an admin's "Force PIN" for its feature.
  Future<bool> isPinRequired(String key) async {
    await load();
    return isPinRequiredNow(key);
  }

  /// Synchronous [isPinRequired] over the loaded state.
  bool isPinRequiredNow(String key) {
    final local =
        current.preferences[key] ?? PinFeatures.defaults[key] ?? false;
    if (local) return true;
    final feature = PinFeatures.byKey[key]?.forcedBy;
    return feature != null && LicenseService().current.isPinForced(feature);
  }

  // ---------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------

  void _setState(PinState next) {
    if (next == _state.value) return;
    _state.value = next;
  }

  static Map<String, bool> _decodeStoredPreferences(String? raw) {
    if (raw == null) {
      return completePinPreferences(const {});
    }
    try {
      return completePinPreferences(decodePinPreferences(jsonDecode(raw)));
    } catch (_) {
      return completePinPreferences(const {});
    }
  }

  static PinLayout? _decodeLayout(String? raw) {
    if (raw == null) return null;
    try {
      return PinLayout.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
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
    _layout = const PinLayout();
    _layoutSaved = false;
    debugInstallId = null;
    _publishPendingShopId = null;
    _loading = null;
    _localRevision = 0;
    _failedAttempts = 0;
    _lockedUntil = null;
    debugNow = DateTime.now;
    _refreshInFlight.clear();
    _lastRefreshAt.clear();
    debugAccountOverride = null;
  }
}
