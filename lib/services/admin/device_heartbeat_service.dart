import 'dart:async';
import 'dart:io' show Platform;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/account_state.dart';
import '../cloud/account_service.dart';
import '../cloud/firebase_init.dart';
import '../cloud/firestore_paths.dart';
import '../identity_label.dart';
import '../shop_device_registry.dart';
import 'device_report_gate.dart';
import 'install_id_service.dart';

/// Writes this install's `/devices/{installId}` report so the super admin
/// can see every install, who uses it, and when it was last seen.
///
/// Quota-cheap by design:
///   - one `set(merge)` WITHOUT a read first, never awaited;
///   - only when the identity fingerprint (uid / shop / name / app version)
///     changed, or on app start / resume when the last report is older
///     than [DeviceReportGate.minInterval] (12 h);
///   - account changes are followed via [AccountService.watch].
///
/// It never writes admin-reserved fields (`blocked`, …), so it cannot
/// undo an admin action.
class DeviceHeartbeatService {
  DeviceHeartbeatService._internal();
  static final DeviceHeartbeatService _instance =
      DeviceHeartbeatService._internal();
  factory DeviceHeartbeatService() => _instance;

  static const String _fingerprintPrefKey = 'device_report_fingerprint';
  static const String _reportedAtPrefKey = 'device_report_at_ms';
  static const String _firstSeenSentPrefKey = 'device_report_first_seen_sent';
  static const String _shopFingerprintPrefKey = 'shop_device_fingerprint';
  static const String _shopReportedAtPrefKey = 'shop_device_reported_at_ms';

  /// Written by the old 5-minute heartbeat, which also set `firstSeenAt`.
  static const String _legacyFirstSeenPrefKey = 'install_first_seen_iso';

  bool _started = false;
  String? _accountKey;

  Future<void>? _running;
  bool _rerun = false;

  /// Cached platform metadata (collected once per process).
  _PlatformInfo? _platformInfo;

  /// Idempotent. Call once at boot after Firebase init.
  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;
    await FirebaseInit.ensureInitialized();
    if (!FirebaseInit.available) {
      return;
    }
    AppLifecycleListener(
      onResume: () => unawaited(_schedule()),
    );
    // The account stream replays the current state on subscribe, which
    // performs the app-start check.
    AccountService().watch().listen(
      (state) {
        final key = '${state.uid}|${state.linkedShopId}|${state.shopName}|'
            '${state.displayName}|${state.stage.name}|${state.role?.name}';
        if (key == _accountKey) {
          return;
        }
        _accountKey = key;
        unawaited(_schedule());
      },
      onError: (Object _) {},
    );
  }

  Future<void> _schedule() {
    final running = _running;
    if (running != null) {
      _rerun = true;
      return running;
    }
    final run = _drain();
    _running = run;
    return run;
  }

  Future<void> _drain() async {
    try {
      do {
        _rerun = false;
        try {
          await _maybeReport();
        } catch (e, st) {
          if (kDebugMode) {
            debugPrint('DeviceHeartbeatService report failed: $e\n$st');
          }
        }
      } while (_rerun);
    } finally {
      _running = null;
    }
  }

  Future<void> _maybeReport() async {
    if (!FirebaseInit.available) {
      return;
    }
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      return;
    }
    final account = AccountService().current;
    // Wait for the account to resolve (live or cached) so a cold start
    // doesn't report "no shop" and then immediately report the shop.
    if (account.stage == AccountStage.unknown && !account.fromCache) {
      return;
    }
    if (account.uid != null && account.uid != uid) {
      return;
    }

    final installId = await InstallIdService.ensure();
    final platform = await _resolvePlatformInfo();
    await IdentityLabel.initialize();
    final shopId = account.linkedShopId;
    final shopName = shopId == null ? null : _clean(account.shopName);
    final deviceName = _clean(account.displayName) ?? IdentityLabel.current;

    final fingerprint = DeviceReportGate.fingerprint(
      uid: uid,
      shopId: shopId,
      shopName: shopName,
      deviceName: deviceName,
      appVersion: platform.appVersion,
    );
    final prefs = await SharedPreferences.getInstance();
    final lastMs = prefs.getInt(_reportedAtPrefKey);
    final now = DateTime.now();
    await _registerInShop(
      prefs: prefs,
      account: account,
      uid: uid,
      installId: installId,
      platform: platform,
      now: now,
    );
    if (!DeviceReportGate.shouldReport(
      fingerprint: fingerprint,
      lastFingerprint: prefs.getString(_fingerprintPrefKey),
      lastReportedAt:
          lastMs == null ? null : DateTime.fromMillisecondsSinceEpoch(lastMs),
      now: now,
    )) {
      return;
    }

    final includeFirstSeen = !(prefs.getBool(_firstSeenSentPrefKey) ??
        prefs.containsKey(_legacyFirstSeenPrefKey));
    final payload = <String, dynamic>{
      'uid': uid,
      'shopId': shopId,
      'shopName': shopName,
      'deviceName': deviceName,
      'platform': platform.platform,
      'model': platform.model,
      'appVersion': platform.appVersion,
      'lastSeenAt': FieldValue.serverTimestamp(),
      if (includeFirstSeen) 'firstSeenAt': FieldValue.serverTimestamp(),
    };

    // Record the report as done before the write is acknowledged: the
    // write is queued in Firestore's offline cache and lands when the
    // device is back online. Only a server rejection clears the marker.
    await prefs.setString(_fingerprintPrefKey, fingerprint);
    await prefs.setInt(_reportedAtPrefKey, now.millisecondsSinceEpoch);
    if (includeFirstSeen) {
      await prefs.setBool(_firstSeenSentPrefKey, true);
    }

    FirebaseFirestore.instance
        .collection(FirestorePaths.devicesCollection)
        .doc(installId)
        .set(payload, SetOptions(merge: true))
        .catchError((Object e) {
      if (kDebugMode) {
        debugPrint('DeviceHeartbeatService write rejected: $e');
      }
      unawaited(_forgetReport(prefs, fingerprint,
          firstSeenWasIncluded: includeFirstSeen));
    });
  }

  /// Lists this phone in its shop (`/shops/{shopId}/devices/{installId}`)
  /// so the owner can give it its own PIN settings. Approved members
  /// only, with the same cadence as the install report: when who uses it
  /// changes, else at most every 12 h.
  Future<void> _registerInShop({
    required SharedPreferences prefs,
    required AccountState account,
    required String uid,
    required String installId,
    required _PlatformInfo platform,
    required DateTime now,
  }) async {
    final shopId = account.linkedShopId;
    if (shopId == null ||
        account.stage != AccountStage.approved ||
        !(account.isOwner || account.isStaff)) {
      return;
    }
    final memberName = _clean(account.displayName);
    final fingerprint = DeviceReportGate.fingerprint(
      uid: uid,
      shopId: shopId,
      shopName: account.isOwner ? 'owner' : 'staff',
      deviceName: '${memberName ?? ''}|${platform.model ?? ''}',
      appVersion: platform.appVersion,
    );
    final lastMs = prefs.getInt(_shopReportedAtPrefKey);
    if (!DeviceReportGate.shouldReport(
      fingerprint: fingerprint,
      lastFingerprint: prefs.getString(_shopFingerprintPrefKey),
      lastReportedAt:
          lastMs == null ? null : DateTime.fromMillisecondsSinceEpoch(lastMs),
      now: now,
    )) {
      return;
    }
    await prefs.setString(_shopFingerprintPrefKey, fingerprint);
    await prefs.setInt(_shopReportedAtPrefKey, now.millisecondsSinceEpoch);
    unawaited(ShopDeviceRegistry.register(
      shopId: shopId,
      installId: installId,
      payload: ShopDeviceRegistry.selfPayload(
        uid: uid,
        owner: account.isOwner,
        memberName: memberName,
        model: platform.model,
        platform: platform.platform,
        appVersion: platform.appVersion,
      ),
    ).catchError((Object e) async {
      if (kDebugMode) {
        debugPrint('DeviceHeartbeatService shop listing rejected: $e');
      }
      if (prefs.getString(_shopFingerprintPrefKey) == fingerprint) {
        await prefs.remove(_shopFingerprintPrefKey);
        await prefs.remove(_shopReportedAtPrefKey);
      }
    }));
  }

  Future<void> _forgetReport(
    SharedPreferences prefs,
    String fingerprint, {
    required bool firstSeenWasIncluded,
  }) async {
    // Only roll back if no newer report replaced this one meanwhile.
    if (prefs.getString(_fingerprintPrefKey) == fingerprint) {
      await prefs.remove(_fingerprintPrefKey);
      await prefs.remove(_reportedAtPrefKey);
    }
    if (firstSeenWasIncluded) {
      await prefs.setBool(_firstSeenSentPrefKey, false);
    }
  }

  static String? _clean(String? value) {
    final v = value?.trim();
    return v == null || v.isEmpty ? null : v;
  }

  Future<_PlatformInfo> _resolvePlatformInfo() async {
    final cached = _platformInfo;
    if (cached != null) {
      return cached;
    }
    String? appVersion;
    try {
      final info = await PackageInfo.fromPlatform();
      appVersion = info.version;
      if (!appVersion.contains('+') && info.buildNumber.isNotEmpty) {
        appVersion = '$appVersion+${info.buildNumber}';
      }
    } catch (_) {
      appVersion = null;
    }
    var platform = 'unknown';
    String? model;
    try {
      final device = DeviceInfoPlugin();
      if (kIsWeb) {
        platform = 'web';
      } else if (Platform.isAndroid) {
        platform = 'android';
        final a = await device.androidInfo;
        model = '${a.manufacturer} ${a.model} (Android ${a.version.release})';
      } else if (Platform.isIOS) {
        platform = 'ios';
        final i = await device.iosInfo;
        model = '${i.utsname.machine} (${i.systemName} ${i.systemVersion})';
      } else if (Platform.isWindows) {
        platform = 'windows';
        model = (await device.windowsInfo).productName;
      } else if (Platform.isLinux) {
        platform = 'linux';
        model = (await device.linuxInfo).prettyName;
      } else if (Platform.isMacOS) {
        platform = 'macos';
        model = (await device.macOsInfo).model;
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('DeviceHeartbeatService platform lookup failed: $e');
      }
    }
    final resolved = _PlatformInfo(
      platform: platform,
      model: model,
      appVersion: appVersion,
    );
    _platformInfo = resolved;
    return resolved;
  }
}

class _PlatformInfo {
  final String platform;
  final String? model;
  final String? appVersion;

  const _PlatformInfo({
    required this.platform,
    required this.model,
    required this.appVersion,
  });
}
