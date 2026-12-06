import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

/// Every gateable feature the super admin can turn on/off.
///
/// String values are used as Firestore map keys under
/// `/shops/{id}.featureFlags` and `/shops/{id}.pinForcedFlags`.
enum FeatureKey {
  sales('sales'),
  inventoryEdit('inventoryEdit'),
  reports('reports'),
  printing('printing'),
  cloudSync('cloudSync'),
  lanSync('lanSync');

  final String key;
  const FeatureKey(this.key);

  static FeatureKey? fromString(String value) {
    for (final k in FeatureKey.values) {
      if (k.key == value) {
        return k;
      }
    }
    return null;
  }
}

/// Why the entire app is blocked. Null means no block.
class LicenseBlock {
  final String title;
  final String message;

  const LicenseBlock({required this.title, required this.message});
}

/// The merged policy the whole app reads to decide whether a feature is
/// available.
///
/// Sources (all written by the super admin only):
///   - `/shops/{shopId}`: `enabled`, `licenseExpiresAt`, `featureFlags`,
///     `pinForcedFlags`, `notice`.
///   - `/devices/{installId}`: `blocked`.
///
/// Construction is tolerant: anything missing or malformed in the
/// upstream docs defaults to "allow" so the app keeps working when the
/// admin never configured the shop.
///
/// Value type: equal policies compare equal so the license stream can skip
/// duplicate emissions.
class LicensePolicy {
  /// Overall shop kill-switch. When false, the app is fully locked.
  final bool enabled;

  /// Shop licence expiry. When in the past, the app is locked.
  final DateTime? expiresAt;

  /// Whether the admin has explicitly blocked this specific install.
  final bool deviceBlocked;

  /// Admin-visible notice shown on the license-lock screen.
  final String? notice;

  /// Shop-level feature flags (true = enabled; absent = enabled).
  final Map<FeatureKey, bool> shopFlags;

  /// Feature keys the admin is forcing behind PIN regardless of the
  /// device's local PIN preference.
  final Set<FeatureKey> pinForced;

  const LicensePolicy({
    this.enabled = true,
    this.expiresAt,
    this.deviceBlocked = false,
    this.notice,
    this.shopFlags = const {},
    this.pinForced = const {},
  });

  /// The default all-allow policy, used when no shop is joined, Firebase
  /// is unavailable, or docs cannot be read.
  static const LicensePolicy unrestricted = LicensePolicy();

  /// The moment the licence stops being valid, if any.
  DateTime? get effectiveExpiresAt => expiresAt;

  bool get isExpired => isExpiredAt(DateTime.now());

  bool isExpiredAt(DateTime now) {
    final at = effectiveExpiresAt;
    return at != null && now.isAfter(at);
  }

  bool isFeatureEnabled(FeatureKey feature) {
    if (blockReason() != null) {
      return false;
    }
    return shopFlags[feature] ?? true;
  }

  bool isPinForced(FeatureKey feature) => pinForced.contains(feature);

  /// Top-level block (overrides every feature). Used by the router to
  /// send the app to `/license-locked`.
  LicenseBlock? blockReason({DateTime? now}) {
    if (!enabled) {
      return const LicenseBlock(
        title: 'Application disabled',
        message: 'This installation has been disabled by the administrator. '
            'Contact support to restore access.',
      );
    }
    if (deviceBlocked) {
      return const LicenseBlock(
        title: 'Device blocked',
        message: 'This device has been blocked by the administrator. Contact '
            'support to request access.',
      );
    }
    if (isExpiredAt(now ?? DateTime.now())) {
      final at = effectiveExpiresAt!;
      return LicenseBlock(
        title: 'License expired',
        message: 'The license for this shop expired on ${_fmtDate(at)}. '
            'Contact your administrator to renew it.',
      );
    }
    return null;
  }

  static String _fmtDate(DateTime at) {
    final y = at.year.toString().padLeft(4, '0');
    final m = at.month.toString().padLeft(2, '0');
    final d = at.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  /// Merge a shop doc and (optionally) a device doc into a policy.
  ///
  /// Both args are the raw Firestore map payloads. Every field is parsed
  /// defensively: a wrong type is treated as missing, and missing values
  /// favour "allow".
  factory LicensePolicy.fromDocs({
    Map<String, dynamic>? shop,
    Map<String, dynamic>? device,
  }) {
    final shopData = shop ?? const <String, dynamic>{};
    final deviceData = device ?? const <String, dynamic>{};
    final notice = shopData['notice'];
    final enabled = shopData['enabled'];
    return LicensePolicy(
      enabled: enabled is bool ? enabled : true,
      expiresAt: parseTimestamp(shopData['licenseExpiresAt']),
      deviceBlocked: deviceData['blocked'] == true,
      notice:
          notice is String && notice.trim().isNotEmpty ? notice.trim() : null,
      shopFlags: _readFeatureMap(shopData['featureFlags']),
      pinForced: _readFeatureSet(shopData['pinForcedFlags']),
    );
  }

  static Map<FeatureKey, bool> _readFeatureMap(Object? raw) {
    if (raw is! Map) {
      return const {};
    }
    final result = <FeatureKey, bool>{};
    raw.forEach((key, value) {
      if (key is String && value is bool) {
        final fk = FeatureKey.fromString(key);
        if (fk != null) {
          result[fk] = value;
        }
      }
    });
    return result;
  }

  static Set<FeatureKey> _readFeatureSet(Object? raw) {
    if (raw is! Map) {
      return const {};
    }
    final result = <FeatureKey>{};
    raw.forEach((key, value) {
      if (key is String && value == true) {
        final fk = FeatureKey.fromString(key);
        if (fk != null) {
          result.add(fk);
        }
      }
    });
    return result;
  }

  /// Parses a Firestore timestamp-ish value (Timestamp, DateTime, ISO
  /// string, epoch millis). Returns null for anything else.
  static DateTime? parseTimestamp(Object? raw) {
    if (raw is Timestamp) {
      return raw.toDate();
    }
    if (raw is DateTime) {
      return raw;
    }
    if (raw is String) {
      return DateTime.tryParse(raw);
    }
    if (raw is int) {
      return DateTime.fromMillisecondsSinceEpoch(raw);
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is LicensePolicy &&
      other.enabled == enabled &&
      other.expiresAt == expiresAt &&
      other.deviceBlocked == deviceBlocked &&
      other.notice == notice &&
      mapEquals(other.shopFlags, shopFlags) &&
      setEquals(other.pinForced, pinForced);

  @override
  int get hashCode => Object.hash(
        enabled,
        expiresAt,
        deviceBlocked,
        notice,
        Object.hashAllUnordered(
          shopFlags.entries.map((e) => Object.hash(e.key, e.value)),
        ),
        Object.hashAllUnordered(pinForced),
      );

  @override
  String toString() => 'LicensePolicy(enabled: $enabled, expiresAt: '
      '$expiresAt, blocked: $deviceBlocked, flags: $shopFlags, '
      'pinForced: $pinForced)';
}
