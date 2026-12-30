import 'package:flutter/foundation.dart';

import 'pin_features.dart';
import 'pin_state.dart';

/// [preferences] over the built-in defaults: every PIN key at its default
/// and every part of the app shown, unless [preferences] says otherwise.
/// A key with [PinFeature.inherits] and no choice of its own follows those.
/// Keys unknown to this version are kept.
Map<String, bool> completePinPreferences(Map<String, bool> preferences) {
  return Map<String, bool>.unmodifiable(<String, bool>{
    ...PinFeatures.defaults,
    for (final key in PinFeatures.defaults.keys) PinState.visibleKey(key): true,
    for (final feature in PinFeatures.byKey.values)
      if (feature.inherits.any((key) => preferences[key] ?? false))
        feature.key: true,
    ...preferences,
  });
}

/// Reads a `{key: bool}` map from Firestore or JSON, dropping anything
/// that is not a bool.
Map<String, bool> decodePinPreferences(Object? raw) {
  if (raw is! Map) return const {};
  return <String, bool>{
    for (final entry in raw.entries)
      if (entry.value is bool) '${entry.key}': entry.value as bool,
  };
}

/// One device's own PIN settings, as the owner set them.
@immutable
class DevicePinSettings {
  const DevicePinSettings({this.name, required this.preferences});

  /// What the owner saw when choosing (member and model), shown when the
  /// device no longer lists itself in the shop.
  final String? name;

  /// The device's whole map (requirements and `visible_*` flags).
  final Map<String, bool> preferences;

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (name != null && name!.isNotEmpty) 'name': name,
        'preferences': preferences,
      };

  static DevicePinSettings? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    return DevicePinSettings(
      name: name is String && name.trim().isNotEmpty ? name.trim() : null,
      preferences: decodePinPreferences(raw['preferences']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DevicePinSettings &&
      other.name == name &&
      mapEquals(other.preferences, preferences);

  @override
  int get hashCode => Object.hash(
        name,
        Object.hashAllUnordered(
          preferences.entries.map((e) => Object.hash(e.key, e.value)),
        ),
      );
}

/// Who gets which PIN settings in a shop. Published by the owner in the
/// shop PIN doc (`/shops/{shopId}/settings/pin`):
///
/// - `preferences`: [staffDefault], for staff phones without their own
///   settings. Releases before 1.0.32 apply it to every phone.
/// - `devices`: [devices], keyed by install id, each phone's own settings.
///
/// The owner's phones never follow [staffDefault]: without their own
/// settings they get [ownerDefault] (everything shown, the PIN asked only
/// by the built-in defaults), so changing what staff may do never changes
/// the owner's phone.
@immutable
class PinLayout {
  const PinLayout({this.staffDefault = const {}, this.devices = const {}});

  final Map<String, bool> staffDefault;
  final Map<String, DevicePinSettings> devices;

  /// Settings of an owner phone that has none of its own.
  static Map<String, bool> get ownerDefault => completePinPreferences(const {});

  /// The settings the phone [installId] uses: its own, else the owner or
  /// staff default.
  Map<String, bool> effectiveFor(String? installId, {required bool owner}) {
    final own = installId == null ? null : devices[installId];
    if (own != null) return completePinPreferences(own.preferences);
    return owner ? ownerDefault : completePinPreferences(staffDefault);
  }

  /// What a device without its own settings follows.
  Map<String, bool> defaultFor({required bool owner}) =>
      owner ? ownerDefault : completePinPreferences(staffDefault);

  bool hasOwn(String installId) => devices.containsKey(installId);

  PinLayout withStaffDefault(Map<String, bool> preferences) =>
      PinLayout(staffDefault: preferences, devices: devices);

  /// Gives [installId] its own [settings], or (null) sends it back to the
  /// default.
  PinLayout withDevice(String installId, DevicePinSettings? settings) {
    final next = Map<String, DevicePinSettings>.of(devices);
    if (settings == null) {
      next.remove(installId);
    } else {
      next[installId] = settings;
    }
    return PinLayout(staffDefault: staffDefault, devices: next);
  }

  Map<String, dynamic> devicesJson() => <String, dynamic>{
        for (final e in devices.entries) e.key: e.value.toJson(),
      };

  static Map<String, DevicePinSettings> parseDevices(Object? raw) {
    if (raw is! Map) return const {};
    final out = <String, DevicePinSettings>{};
    for (final entry in raw.entries) {
      final id = '${entry.key}';
      final settings = DevicePinSettings.fromJson(entry.value);
      if (id.isNotEmpty && settings != null) out[id] = settings;
    }
    return out;
  }

  /// Local storage form (`pin_layout`).
  Map<String, dynamic> toJson() => <String, dynamic>{
        'preferences': staffDefault,
        'devices': devicesJson(),
      };

  static PinLayout fromJson(Object? raw) {
    if (raw is! Map) return const PinLayout();
    return PinLayout(
      staffDefault: decodePinPreferences(raw['preferences']),
      devices: parseDevices(raw['devices']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PinLayout &&
      mapEquals(other.staffDefault, staffDefault) &&
      mapEquals(other.devices, devices);

  @override
  int get hashCode => Object.hash(
        Object.hashAllUnordered(
          staffDefault.entries.map((e) => Object.hash(e.key, e.value)),
        ),
        Object.hashAllUnordered(
          devices.entries.map((e) => Object.hash(e.key, e.value)),
        ),
      );
}
