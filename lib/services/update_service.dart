import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../repositories/json_blob_store.dart';
import 'database_helper.dart';
import 'diag/freeze_watch.dart';

/// OTA-style self-updates: the app checks a published manifest for a newer
/// build (at start, on return to the app and every [silentCheckInterval]),
/// downloads it in the background, verifies its SHA-256 against the
/// manifest, and installs it by itself once the app has been left
/// ([autoInstallAfter] in the background): on Android 12+ without any
/// screen ([silentInstall], `AppInstaller.kt`). Where Android still asks,
/// an Install banner offers it. Failures never stop the app; it always
/// keeps running the current build.
///
/// Android only. The manifest is served by the `alex-pos` Cloudflare Worker
/// at `/updates/manifest.json` from R2 (see cloudflare/ and
/// scripts/publish_release.mjs).
///
/// State for the UI:
/// * [ready]: a downloaded, verified build waiting for Install.
/// * [activity]: what the service is doing right now (checking, downloading
///   with progress). The banner shows the download only when the user asked
///   for the check ([UpdateActivity.userInitiated]); cold-start checks stay
///   silent.
class UpdateService {
  UpdateService._({
    Future<Directory> Function()? updatesDir,
    Future<String> Function()? currentVersion,
    http.Client Function()? httpClient,
    bool? supported,
    bool? enabled,
  })  : _updatesDirOverride = updatesDir,
        _currentVersionOverride = currentVersion,
        _httpClientFactory = httpClient ?? http.Client.new,
        _supportedOverride = supported,
        _enabledOverride = enabled;

  static final UpdateService instance = UpdateService._();

  /// A service with injected I/O for tests.
  @visibleForTesting
  factory UpdateService.forTesting({
    required Future<Directory> Function() updatesDir,
    required Future<String> Function() currentVersion,
    required http.Client Function() httpClient,
  }) =>
      UpdateService._(
        updatesDir: updatesDir,
        currentVersion: currentVersion,
        httpClient: httpClient,
        supported: true,
        enabled: true,
      );

  static const _stagedMetaName = 'staged.json';
  static const _manifestUrlPrefKey = 'ota.manifest_url';
  static const _lastCheckPrefKey = 'ota.last_check_ms';
  static const _legacyManifestUrlPrefKey = 'apk_updater.manifest_url';

  /// Silent checks run at most this often; a manual check always runs.
  static const silentCheckInterval = Duration(minutes: 30);

  /// How long the app stays in the background before a downloaded build
  /// installs itself (installing closes the app).
  static Duration autoInstallAfter = const Duration(seconds: 5);

  static const MethodChannel _installer = MethodChannel('alex/installer');

  /// PackageInstaller.STATUS_PENDING_USER_ACTION / STATUS_SUCCESS.
  static const int _statusPendingUserAction = -1;
  static const int _statusSuccess = 0;

  /// A test build may point elsewhere with
  /// `--dart-define=ALEX_MANIFEST_URL=...`; releases never pass it.
  static const String defaultManifestUrl = String.fromEnvironment(
    'ALEX_MANIFEST_URL',
    defaultValue: 'https://alex-pos.dimerw.workers.dev/updates/manifest.json',
  );

  /// Where releases lived before Cloudflare. A saved override equal to one
  /// of these is treated as "use the default", so phones follow the move.
  static const _retiredManifestUrls = {
    'https://github.com/leocode09/alex/releases/latest/download/manifest.json',
  };

  final Future<Directory> Function()? _updatesDirOverride;
  final Future<String> Function()? _currentVersionOverride;
  final http.Client Function() _httpClientFactory;
  final bool? _supportedOverride;
  final bool? _enabledOverride;

  final ValueNotifier<ReadyUpdate?> ready = ValueNotifier<ReadyUpdate?>(null);

  final ValueNotifier<UpdateActivity> activity =
      ValueNotifier<UpdateActivity>(UpdateActivity.idle);

  /// Whether a ready build installs by itself, without Android asking
  /// (Android 12+ and "Install unknown apps" allowed).
  final ValueNotifier<bool> silentInstall = ValueNotifier<bool>(false);

  /// True while an install was handed to Android.
  final ValueNotifier<bool> installing = ValueNotifier<bool>(false);

  AppLifecycleListener? _lifecycle;
  Timer? _periodic;
  Timer? _autoInstallTimer;
  bool _background = false;

  /// A version Android refused to install by itself: not retried on every
  /// trip to the background.
  String? _autoInstallFailedFor;

  /// The download running now, if any. A second check joins it.
  Future<void>? _download;

  @visibleForTesting
  Future<void>? get pendingDownload => _download;

  bool get _supported => _supportedOverride ?? (!kIsWeb && Platform.isAndroid);

  bool get _enabled => _enabledOverride ?? kReleaseMode;

  Future<String?> getManifestUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_manifestUrlPrefKey) ??
        prefs.getString(_legacyManifestUrlPrefKey);
    if (stored != null &&
        stored.trim().isNotEmpty &&
        !_retiredManifestUrls.contains(stored.trim())) {
      return stored.trim();
    }
    if (defaultManifestUrl.trim().isNotEmpty) {
      return defaultManifestUrl.trim();
    }
    return null;
  }

  Future<void> setManifestUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_manifestUrlPrefKey, url.trim());
  }

  Future<void> _markChecked() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      _lastCheckPrefKey,
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  Future<bool> _silentCheckDue() async {
    final prefs = await SharedPreferences.getInstance();
    final ms = prefs.getInt(_lastCheckPrefKey);
    if (ms == null) return true;
    final elapsed =
        DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    // A clock set backwards makes elapsed negative: check again.
    return elapsed.isNegative || elapsed >= silentCheckInterval;
  }

  /// Cold start: bring back a build staged by an earlier session, then (at
  /// most every [silentCheckInterval]) check the manifest and download a
  /// newer build silently.
  Future<void> start() async {
    if (!_supported || !_enabled) return;
    _installer.setMethodCallHandler(_onInstallerCall);
    _lifecycle ??= AppLifecycleListener(onStateChange: _onLifecycle);
    _periodic ??= Timer.periodic(silentCheckInterval, (_) => _silentCheck());
    ready.addListener(_scheduleAutoInstall);
    await _refreshSilentInstall();
    try {
      await _restoreStagedBanner();
    } catch (e) {
      debugPrint('[update] restore failed: $e');
    }
    await _silentCheck();
  }

  @visibleForTesting
  void debugLifecycle(AppLifecycleState state) => _onLifecycle(state);

  @visibleForTesting
  Future<void> debugInstallStatus(int status) =>
      _onInstallerCall(MethodCall('installStatus', {'status': status}));

  /// Stops the timers and the lifecycle listener [start] set up.
  @visibleForTesting
  void debugStop() {
    _periodic?.cancel();
    _periodic = null;
    _autoInstallTimer?.cancel();
    _autoInstallTimer = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    ready.removeListener(_scheduleAutoInstall);
  }

  Future<void> _silentCheck() async {
    if (_download != null || installing.value) return;
    try {
      if (!await _silentCheckDue()) return;
      await _check(userInitiated: false);
    } catch (e) {
      debugPrint('[update] silent check failed: $e');
    }
  }

  void _onLifecycle(AppLifecycleState state) {
    final background = state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (background == _background) return;
    _background = background;
    if (background) {
      _scheduleAutoInstall();
    } else {
      _autoInstallTimer?.cancel();
      _autoInstallTimer = null;
      unawaited(_refreshSilentInstall());
      unawaited(_silentCheck());
    }
  }

  Future<void> _refreshSilentInstall() async {
    try {
      final can =
          await _installer.invokeMethod<bool>('canInstallSilently') ?? false;
      // A build Android refused to install by itself waits for Install.
      final refused = _autoInstallFailedFor != null &&
          _autoInstallFailedFor == ready.value?.version;
      silentInstall.value = can && !refused;
    } catch (_) {
      silentInstall.value = false;
    }
  }

  /// In the background with a build ready: install it shortly.
  void _scheduleAutoInstall() {
    final update = ready.value;
    if (!_background || update == null || installing.value) return;
    if (!silentInstall.value || _autoInstallFailedFor == update.version) {
      return;
    }
    _autoInstallTimer?.cancel();
    _autoInstallTimer = Timer(autoInstallAfter, () {
      _autoInstallTimer = null;
      unawaited(_autoInstall());
    });
  }

  Future<void> _autoInstall() async {
    final update = ready.value;
    if (!_background || update == null || installing.value) return;
    debugPrint('[update] installing ${update.version} in the background');
    await _install(update, silentOnly: true);
  }

  /// Saves what is queued, then hands [update] to Android. Installing
  /// replaces the app, so its process ends.
  Future<bool> _install(ReadyUpdate update, {required bool silentOnly}) async {
    installing.value = true;
    try {
      FreezeWatch.mark('update install ${update.version}');
      await JsonBlobStore.flushAll();
      await StorageHelper.drain();
      await _installer.invokeMethod<String>('install', {
        'path': update.filePath,
        'silentOnly': silentOnly,
      });
      _installingVersion = update.version;
      _installingSilently = silentOnly;
      return true;
    } catch (e) {
      debugPrint('[update] install failed: $e');
      installing.value = false;
      if (silentOnly) {
        _autoInstallFailedFor = update.version;
        silentInstall.value = false;
      }
      return false;
    }
  }

  String? _installingVersion;
  bool _installingSilently = false;

  Future<void> _onInstallerCall(MethodCall call) async {
    if (call.method != 'installStatus') return;
    final args = call.arguments;
    final status = args is Map ? args['status'] as int? : null;
    debugPrint(
        '[update] install status $status ${args is Map ? args['message'] : ''}');
    if (status == _statusSuccess) return; // The app is being replaced.
    if (status == _statusPendingUserAction && !_installingSilently) {
      // Android shows its confirmation; the user decides.
      installing.value = false;
      return;
    }
    installing.value = false;
    if (_installingSilently) {
      // Android wants the user to confirm (or refused): the banner offers
      // the install instead.
      _autoInstallFailedFor = _installingVersion;
      silentInstall.value = false;
    }
  }

  /// Manual check from Settings (debug builds too). Fetches the manifest
  /// and returns at once; a newer build downloads in the background with
  /// progress in [activity], and [ready] fills when it has verified.
  Future<UpdateCheckResult> checkForUpdate() async {
    if (!_supported) {
      return const UpdateCheckResult(status: UpdateCheckStatus.unsupported);
    }
    final url = await getManifestUrl();
    if (url == null || url.isEmpty) {
      return const UpdateCheckResult(status: UpdateCheckStatus.notConfigured);
    }
    if (_download != null) {
      // Already downloading (e.g. the cold-start check): show its progress.
      final current = activity.value;
      activity.value = current.copyWith(userInitiated: true);
      return UpdateCheckResult(
        status: UpdateCheckStatus.downloading,
        version: current.version,
      );
    }
    try {
      await _restoreStagedBanner();
      return await _check(userInitiated: true);
    } on TimeoutException {
      return const UpdateCheckResult(
        status: UpdateCheckStatus.error,
        errorMessage: 'The update server did not answer in time.',
      );
    } on SocketException {
      return const UpdateCheckResult(
        status: UpdateCheckStatus.error,
        errorMessage: 'No connection to the update server.',
      );
    } on FormatException {
      return const UpdateCheckResult(
        status: UpdateCheckStatus.error,
        errorMessage: 'The update server returned an invalid manifest.',
      );
    } on Object catch (e) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.error,
        errorMessage: e.toString(),
      );
    }
  }

  /// Fetches the manifest and decides; starts the download unawaited.
  Future<UpdateCheckResult> _check({required bool userInitiated}) async {
    activity.value = UpdateActivity(
      phase: UpdatePhase.checking,
      userInitiated: userInitiated,
    );
    try {
      final current = await _currentVersion();
      final manifest = await _fetchManifest(current);
      await _markChecked();
      final dir = await _updatesDir();

      if (compareVersions(manifest.version, current) <= 0) {
        await _deleteStagedFiles(dir);
        ready.value = null;
        activity.value = UpdateActivity.idle;
        return const UpdateCheckResult(status: UpdateCheckStatus.upToDate);
      }

      final staged = ready.value;
      if (staged != null &&
          compareVersions(staged.version, manifest.version) >= 0) {
        activity.value = UpdateActivity.idle;
        return UpdateCheckResult(
          status: UpdateCheckStatus.updateReady,
          version: staged.version,
        );
      }

      // Keep showing an older staged build's banner until the newer
      // download verifies: never wipe the old file first.
      activity.value = UpdateActivity(
        phase: UpdatePhase.downloading,
        userInitiated: userInitiated,
        version: manifest.version,
      );
      final download = _stage(manifest, dir);
      _download = download;
      unawaited(download.whenComplete(() {
        _download = null;
        if (activity.value.phase == UpdatePhase.downloading) {
          activity.value = UpdateActivity.idle;
        }
      }));
      return UpdateCheckResult(
        status: UpdateCheckStatus.downloading,
        version: manifest.version,
      );
    } catch (_) {
      activity.value = UpdateActivity.idle;
      rethrow;
    }
  }

  /// Downloads (unless already on disk), verifies and stages [manifest].
  /// Never throws: a failure shows in [activity] for a manual check.
  Future<void> _stage(UpdateManifest manifest, Directory dir) async {
    final asset = manifest.asset;
    final target = File('${dir.path}/ALEX-${asset.key}.apk');
    try {
      final alreadyStaged =
          target.existsSync() && await _verified(target, asset.hash);
      if (!alreadyStaged) {
        final part = File('${target.path}.part');
        if (part.existsSync()) await part.delete();
        debugPrint('[update] downloading ${manifest.version}');
        await _downloadTo(asset.url, part, manifest.version);
        if (await _hashFile(part.path) != asset.hash) {
          await part.delete();
          throw const FormatException('Downloaded update failed verification');
        }
        // Swap only after the hash is OK, keeping the verified .part while
        // older staged APKs are cleared.
        await _deleteStagedFiles(dir, keep: part);
        await part.rename(target.path);
      }
      final stat = target.statSync();
      await File('${dir.path}/$_stagedMetaName').writeAsString(
        jsonEncode({
          'id': manifest.id,
          'version': manifest.version,
          'file': target.uri.pathSegments.last,
          'sha256': asset.hash,
          'size': stat.size,
          'modifiedMs': stat.modified.millisecondsSinceEpoch,
        }),
      );
      _remember(target, asset.hash);
      ready.value =
          ReadyUpdate(version: manifest.version, filePath: target.path);
      activity.value = UpdateActivity.idle;
      debugPrint('[update] ${manifest.version} staged');
    } catch (e) {
      debugPrint('[update] download failed: $e');
      final wasManual = activity.value.userInitiated;
      activity.value = wasManual
          ? UpdateActivity(
              phase: UpdatePhase.failed,
              userInitiated: true,
              version: manifest.version,
              message: e is FormatException
                  ? 'The downloaded update was damaged. Try again.'
                  : 'The download stopped. Check the connection and try again.',
            )
          : UpdateActivity.idle;
    }
  }

  /// Clears a failed-download message.
  void dismissActivity() {
    if (activity.value.phase == UpdatePhase.failed) {
      activity.value = UpdateActivity.idle;
    }
  }

  /// Installs the staged build now (the app closes and comes back
  /// updated), with Android's confirmation where it still asks.
  Future<ApplyResult> applyNow() async {
    final update = ready.value;
    if (update == null) return ApplyResult.nothingStaged;
    try {
      if (!await _ensureInstallPermission()) {
        return ApplyResult.permissionNeeded;
      }
      if (await _install(update, silentOnly: false)) return ApplyResult.opened;
      // No native installer: the system installer screen.
      final result = await OpenFilex.open(
        update.filePath,
        type: 'application/vnd.android.package-archive',
      );
      return result.type == ResultType.done
          ? ApplyResult.opened
          : ApplyResult.failed;
    } catch (e) {
      debugPrint('[update] apply failed: $e');
      return ApplyResult.failed;
    }
  }

  Future<void> _restoreStagedBanner() async {
    if (ready.value != null) return;
    try {
      final dir = await _updatesDir();
      final metaFile = File('${dir.path}/$_stagedMetaName');
      if (!metaFile.existsSync()) return;
      final meta = jsonDecode(await metaFile.readAsString());
      if (meta is! Map<String, dynamic>) return;
      final version = meta['version'];
      final fileName = meta['file'];
      final hash = meta['sha256'];
      if (version is! String || fileName is! String || hash is! String) return;
      final file = File('${dir.path}/$fileName');
      if (!file.existsSync()) return;
      if (compareVersions(version, await _currentVersion()) <= 0) {
        await _deleteStagedFiles(dir);
        return;
      }
      // The file was hashed when it was staged; trust it while its size
      // and modification time are unchanged, so a ~70 MB APK is not read
      // again on every launch.
      final stat = file.statSync();
      final unchanged = meta['size'] == stat.size &&
          meta['modifiedMs'] == stat.modified.millisecondsSinceEpoch;
      if (unchanged) {
        _remember(file, hash);
      } else if (!await _verified(file, hash)) {
        return;
      }
      ready.value = ReadyUpdate(version: version, filePath: file.path);
      debugPrint('[update] restored staged $version from a previous session');
    } catch (e) {
      debugPrint('[update] staged restore failed: $e');
    }
  }

  // In-memory record of the last file whose hash was verified.
  String? _verifiedKey;

  String _keyFor(File file, String hash) {
    final stat = file.statSync();
    return '${file.path}|${stat.size}|'
        '${stat.modified.millisecondsSinceEpoch}|$hash';
  }

  void _remember(File file, String hash) => _verifiedKey = _keyFor(file, hash);

  Future<bool> _verified(File file, String hash) async {
    if (_verifiedKey == _keyFor(file, hash)) return true;
    final ok = await _hashFile(file.path) == hash;
    if (ok) _remember(file, hash);
    return ok;
  }

  Future<void> _downloadTo(String url, File part, String version) async {
    final client = _httpClientFactory();
    try {
      final request = http.Request('GET', Uri.parse(url));
      request.headers['user-agent'] = 'ALEX-Updater';
      // The APK is ~70 MB; allow slow mobile networks.
      final response =
          await client.send(request).timeout(const Duration(minutes: 2));
      if (response.statusCode != 200) {
        throw HttpException(
          'Failed to download APK: HTTP ${response.statusCode}',
          uri: Uri.parse(url),
        );
      }
      final total = response.contentLength;
      FreezeWatch.mark('update download $version');
      var received = 0;
      var lastReported = -1;
      final sink = part.openWrite();
      try {
        await response.stream
            .map((chunk) {
              received += chunk.length;
              if (total != null && total > 0) {
                final percent = received * 100 ~/ total;
                if (percent != lastReported) {
                  lastReported = percent;
                  activity.value = activity.value.copyWith(
                    progress: received / total,
                  );
                }
              }
              return chunk;
            })
            // A stalled transfer fails instead of hanging for ever.
            .timeout(const Duration(minutes: 1))
            .pipe(sink);
      } finally {
        await sink.close();
      }
    } finally {
      client.close();
    }
  }

  Future<UpdateManifest> _fetchManifest(String currentVersion) async {
    final url = await getManifestUrl();
    if (url == null || url.isEmpty) {
      throw StateError('No update server configured');
    }
    final client = _httpClientFactory();
    try {
      final response = await client.get(
        Uri.parse(url),
        headers: {
          'user-agent': 'ALEX-Updater',
          'alex-platform': 'android',
          'alex-current-version': currentVersion,
        },
      ).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw HttpException(
          'Failed to fetch manifest: HTTP ${response.statusCode}',
          uri: Uri.parse(url),
        );
      }
      final manifest = UpdateManifest.parse(response.body, platform: 'android');
      if (manifest == null) {
        throw const FormatException('Update manifest is invalid');
      }
      return manifest;
    } finally {
      client.close();
    }
  }

  Future<String> _currentVersion() async {
    final override = _currentVersionOverride;
    if (override != null) return override();
    final info = await PackageInfo.fromPlatform();
    var v = info.version;
    if (!v.contains('+') && info.buildNumber.isNotEmpty) {
      v = '$v+${info.buildNumber}';
    }
    return v;
  }

  Future<Directory> _updatesDir() async {
    final override = _updatesDirOverride;
    if (override != null) return override();
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/updates').create(recursive: true);
  }

  Future<bool> _ensureInstallPermission() async {
    if (!Platform.isAndroid) return true;
    final status = await Permission.requestInstallPackages.status;
    if (status.isGranted) return true;
    // Opens the system "Install unknown apps" screen for ALEX.
    final result = await Permission.requestInstallPackages.request();
    return result.isGranted;
  }

  Future<void> _deleteStagedFiles(Directory dir, {File? keep}) async {
    final keepName = keep?.uri.pathSegments.last;
    try {
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        // Compare names: listed paths may use another separator.
        if (entity.uri.pathSegments.last == keepName) continue;
        await entity.delete();
      }
    } catch (e) {
      debugPrint('[update] cleanup failed: $e');
    }
  }

  static Future<String> _hashFile(String path) => compute(hashFileSha256, path);

  @visibleForTesting
  static int compareVersions(String a, String b) {
    List<int> parse(String v) {
      final plus = v.indexOf('+');
      final core = plus == -1 ? v : v.substring(0, plus);
      final build = plus == -1 ? '' : v.substring(plus + 1);
      final parts =
          core.split('.').map((s) => int.tryParse(s.trim()) ?? 0).toList();
      while (parts.length < 3) {
        parts.add(0);
      }
      parts.add(int.tryParse(build) ?? 0);
      return parts;
    }

    final pa = parse(a);
    final pb = parse(b);
    final n = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < n; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    return 0;
  }
}

/// SHA-256 of a file as unpadded base64url (the manifest's format).
@visibleForTesting
Future<String> hashFileSha256(String path) async {
  final digest = await sha256.bind(File(path).openRead()).first;
  return base64Url.encode(digest.bytes).replaceAll('=', '');
}

class ReadyUpdate {
  const ReadyUpdate({required this.version, required this.filePath});

  final String version;
  final String filePath;
}

enum UpdatePhase { idle, checking, downloading, failed }

/// What [UpdateService] is doing, for progress UI.
@immutable
class UpdateActivity {
  const UpdateActivity({
    required this.phase,
    this.userInitiated = false,
    this.version,
    this.progress,
    this.message,
  });

  static const idle = UpdateActivity(phase: UpdatePhase.idle);

  final UpdatePhase phase;

  /// True when the user asked for this check, so progress is shown.
  final bool userInitiated;
  final String? version;

  /// 0..1 while downloading, null when the size is unknown.
  final double? progress;
  final String? message;

  UpdateActivity copyWith({bool? userInitiated, double? progress}) =>
      UpdateActivity(
        phase: phase,
        userInitiated: userInitiated ?? this.userInitiated,
        version: version,
        progress: progress ?? this.progress,
        message: message,
      );
}

enum ApplyResult { opened, permissionNeeded, failed, nothingStaged }

enum UpdateCheckStatus {
  unsupported,
  notConfigured,
  upToDate,
  downloading,
  updateReady,
  error,
}

@immutable
class UpdateCheckResult {
  const UpdateCheckResult({
    required this.status,
    this.version,
    this.errorMessage,
  });

  final UpdateCheckStatus status;
  final String? version;
  final String? errorMessage;
}

class UpdateManifest {
  const UpdateManifest({
    required this.id,
    required this.version,
    required this.asset,
  });

  final String id;
  final String version;
  final UpdateAsset asset;

  static UpdateManifest? parse(String jsonText, {required String platform}) {
    try {
      final root = jsonDecode(jsonText);
      if (root is! Map<String, dynamic>) return null;
      final version = (root['version'] ?? root['runtimeVersion']) as String?;
      final platforms = root['platforms'];
      final entry =
          platforms is Map<String, dynamic> ? platforms[platform] : null;
      final launch =
          entry is Map<String, dynamic> ? entry['launchAsset'] : null;
      if (version == null || launch is! Map<String, dynamic>) return null;
      final url = launch['url'] as String?;
      final hash = launch['hash'] as String?;
      final key = launch['key'] as String?;
      if (url == null || url.isEmpty || hash == null || hash.isEmpty) {
        return null;
      }
      return UpdateManifest(
        id: root['id'] as String? ?? '',
        version: version,
        asset: UpdateAsset(
          url: url,
          hash: hash,
          key: (key == null || key.isEmpty) ? 'latest' : key,
        ),
      );
    } catch (_) {
      return null;
    }
  }
}

class UpdateAsset {
  const UpdateAsset({required this.url, required this.hash, required this.key});

  final String url;
  final String hash;
  final String key;
}
