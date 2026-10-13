import 'package:flutter/foundation.dart';

import '../models/account_state.dart';

/// In-memory snapshot of this device's local PIN configuration.
///
/// Owned by `PinService` (loaded once from SharedPreferences, updated
/// synchronously on every PIN write) and read by the router gate, which
/// must never await or touch the network. Value type: equal snapshots
/// compare equal, so listeners only fire on real changes.
@immutable
class PinState {
  const PinState({
    this.loaded = false,
    this.isPinSet = false,
    this.usesShopOwnerPin = false,
    this.shopId,
    this.preferences = const {},
    this.sessionVerified = false,
  });

  /// Nothing has been read from local storage yet.
  static const PinState initial = PinState();

  /// False until the stored PIN state has been read once at startup.
  /// The gate holds navigation on the splash page until then.
  final bool loaded;

  /// A 4-digit PIN is stored on this device.
  final bool isPinSet;

  /// The stored PIN was imported from the shop owner (staff device).
  final bool usesShopOwnerPin;

  /// Shop the stored PIN belongs to. Null for local-only PINs and for
  /// PINs stored before this field existed (treated as matching).
  final String? shopId;

  /// Merged PIN preferences (requirements + `visible_*` flags).
  final Map<String, bool> preferences;

  /// The PIN was entered correctly during this app session.
  final bool sessionVerified;

  static const String visibilityPrefix = 'visible_';

  static String visibleKey(String featureKey) => '$visibilityPrefix$featureKey';

  /// Whether the PIN must be entered when opening the app.
  bool get requireLoginPin => preferences['login'] ?? true;

  /// Whether the owner left [featureKey] visible in navigation.
  bool isFeatureVisible(String featureKey) =>
      preferences[visibleKey(featureKey)] ?? true;

  PinState copyWith({
    bool? loaded,
    bool? isPinSet,
    bool? usesShopOwnerPin,
    Object? shopId = _keep,
    Map<String, bool>? preferences,
    bool? sessionVerified,
  }) {
    return PinState(
      loaded: loaded ?? this.loaded,
      isPinSet: isPinSet ?? this.isPinSet,
      usesShopOwnerPin: usesShopOwnerPin ?? this.usesShopOwnerPin,
      shopId: identical(shopId, _keep) ? this.shopId : shopId as String?,
      preferences: preferences ?? this.preferences,
      sessionVerified: sessionVerified ?? this.sessionVerified,
    );
  }

  static const Object _keep = Object();

  @override
  bool operator ==(Object other) =>
      other is PinState &&
      other.loaded == loaded &&
      other.isPinSet == isPinSet &&
      other.usesShopOwnerPin == usesShopOwnerPin &&
      other.shopId == shopId &&
      other.sessionVerified == sessionVerified &&
      mapEquals(other.preferences, preferences);

  @override
  int get hashCode => Object.hash(
        loaded,
        isPinSet,
        usesShopOwnerPin,
        shopId,
        sessionVerified,
        Object.hashAllUnordered(
          preferences.entries.map((e) => Object.hash(e.key, e.value)),
        ),
      );

  @override
  String toString() => 'PinState(loaded: $loaded, set: $isPinSet, '
      'inherited: $usesShopOwnerPin, shop: $shopId, '
      'verified: $sessionVerified)';
}

/// True when this device may create, change or configure the PIN.
///
/// Owners always may (the shop PIN is theirs to publish). Staff never
/// do — they inherit the owner's PIN. A local-only install (Firebase not
/// configured) manages its own PIN unless it still carries one that was
/// imported from a shop owner.
bool canManagePinFor(AccountState account, PinState pin) {
  if (account.isOwner) return true;
  if (account.isStaff) return false;
  return account.firebaseUnavailable && !pin.usesShopOwnerPin;
}

/// Whether the shop-PIN requirement applies: an approved member of a
/// cloud shop (one owner-published PIN for the whole team).
bool isShopPinGated(AccountState account) =>
    !account.firebaseUnavailable &&
    account.stage == AccountStage.approved &&
    account.linkedShopId != null;

/// Whether the shop PIN is in place on this device for [account].
/// Always true when the shop-PIN requirement does not apply.
bool isShopPinReadyFor(AccountState account, PinState pin) {
  if (!isShopPinGated(account)) return true;
  if (account.isStaff) {
    return pin.isPinSet &&
        pin.usesShopOwnerPin &&
        (pin.shopId == null || pin.shopId == account.linkedShopId);
  }
  if (account.isOwner) {
    return pin.isPinSet &&
        !pin.usesShopOwnerPin &&
        (pin.shopId == null || pin.shopId == account.linkedShopId);
  }
  return pin.isPinSet;
}
