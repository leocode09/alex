import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/time_tamper_provider.dart';

/// Wall clock / monotonic clock pair the drift check compares against.
class _Baseline {
  const _Baseline(this.wallMs, this.elapsedMs, this.tzMinutes);
  final int wallMs;
  final int? elapsedMs;
  final int tzMinutes;
}

/// Detects the device clock being moved (Android only): the wall clock must
/// advance like the monotonic `elapsedRealtime` since the last baseline.
///
/// The baseline lives in memory and is persisted rarely (when first taken,
/// after a reset, on a time-zone change and at most every
/// [_persistInterval]): SharedPreferences on Android rewrites its whole file
/// on every commit, and that file also holds the catalog JSON, so a write
/// every 30-second check would rewrite megabytes continuously. An older
/// persisted baseline is still valid because drift is computed from the
/// monotonic delta.
class TimeTamperService {
  static const MethodChannel _channel = MethodChannel('alex/time_guard');
  static const Duration _persistInterval = Duration(minutes: 15);

  static _Baseline? _baseline;
  static DateTime? _persistedAt;
  static const String _wallKey = 'time_guard_wall_ms';
  static const String _elapsedKey = 'time_guard_elapsed_ms';
  static const String _tzKey = 'time_guard_tz_offset_min';
  static const String _tamperKey = 'time_guard_tampered';
  static const String _tamperReasonKey = 'time_guard_reason';
  static const String _tamperDetectedKey = 'time_guard_detected_at_ms';

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<int?> _getElapsedRealtimeMs() async {
    if (!_isAndroid) {
      return null;
    }
    try {
      return await _channel.invokeMethod<int>('elapsedRealtime');
    } catch (_) {
      return null;
    }
  }

  /// Takes a new baseline now and persists it when [force]d or due.
  Future<void> recordBaseline({bool force = true}) async {
    final now = DateTime.now();
    final previous = _baseline;
    final next = _Baseline(
      now.millisecondsSinceEpoch,
      await _getElapsedRealtimeMs(),
      now.timeZoneOffset.inMinutes,
    );
    _baseline = next;
    final persistedAt = _persistedAt;
    final due = force ||
        persistedAt == null ||
        previous?.tzMinutes != next.tzMinutes ||
        now.difference(persistedAt) >= _persistInterval;
    if (!due) return;
    _persistedAt = now;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_wallKey, next.wallMs);
    await prefs.setInt(_tzKey, next.tzMinutes);
    if (next.elapsedMs != null) {
      await prefs.setInt(_elapsedKey, next.elapsedMs!);
    }
  }

  /// The current baseline (read from storage once per process).
  Future<_Baseline?> _loadBaseline() async {
    final cached = _baseline;
    if (cached != null) return cached;
    final prefs = await SharedPreferences.getInstance();
    final wall = prefs.getInt(_wallKey);
    final tz = prefs.getInt(_tzKey);
    if (wall == null || tz == null) return null;
    _persistedAt = DateTime.now();
    return _baseline = _Baseline(wall, prefs.getInt(_elapsedKey), tz);
  }

  Future<TimeTamperStatus?> getPendingTamper() async {
    final prefs = await SharedPreferences.getInstance();
    final flagged = prefs.getBool(_tamperKey) ?? false;
    if (!flagged) {
      return null;
    }
    final reason =
        prefs.getString(_tamperReasonKey) ?? 'Device time was modified.';
    final detectedAtMs = prefs.getInt(_tamperDetectedKey);
    final detectedAt = detectedAtMs != null
        ? DateTime.fromMillisecondsSinceEpoch(detectedAtMs)
        : DateTime.now();
    return TimeTamperStatus(reason: reason, detectedAt: detectedAt);
  }

  Future<void> clearTamper() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tamperKey);
    await prefs.remove(_tamperReasonKey);
    await prefs.remove(_tamperDetectedKey);
    await recordBaseline();
  }

  Future<TimeTamperStatus?> checkForTamper({
    Duration threshold = const Duration(minutes: 2),
  }) async {
    // Detection needs Android's monotonic clock; elsewhere there is
    // nothing to check (and nothing is written).
    if (!_isAndroid) return null;
    final pending = await getPendingTamper();
    if (pending != null) {
      return pending;
    }
    final now = DateTime.now();
    final wallNow = now.millisecondsSinceEpoch;
    final elapsedNow = await _getElapsedRealtimeMs();

    final baseline = await _loadBaseline();
    final lastWall = baseline?.wallMs;
    final lastElapsed = baseline?.elapsedMs;

    TimeTamperStatus? tamper;
    final reason = driftReason(
      lastWallMs: lastWall,
      lastElapsedMs: lastElapsed,
      wallNowMs: wallNow,
      elapsedNowMs: elapsedNow,
      threshold: threshold,
    );
    if (reason != null) {
      tamper = TimeTamperStatus(reason: reason, detectedAt: now);
    }

    if (tamper != null) {
      await _storeTamper(tamper);
      return tamper;
    }

    // A reboot restarts the monotonic clock: store the new pair right away.
    final rebooted =
        elapsedNow != null && lastElapsed != null && elapsedNow < lastElapsed;
    await recordBaseline(force: baseline == null || rebooted);
    return tamper;
  }

  /// Why the clock looks tampered with, or null.
  ///
  /// Compares UTC instants (epoch milliseconds) with Android's monotonic
  /// clock, so time-zone and daylight-saving changes, travel, and the
  /// network correcting a clock that ran behind never lock the app. Only
  /// the clock going back by more than [threshold] counts: that is how a
  /// sale or license date would be faked.
  @visibleForTesting
  static String? driftReason({
    required int? lastWallMs,
    required int? lastElapsedMs,
    required int wallNowMs,
    required int? elapsedNowMs,
    Duration threshold = const Duration(minutes: 2),
  }) {
    if (lastWallMs == null || lastElapsedMs == null || elapsedNowMs == null) {
      return null;
    }
    final elapsedDelta = elapsedNowMs - lastElapsedMs;
    // A reboot restarts the monotonic clock: nothing to compare.
    if (elapsedDelta < 0) return null;
    final expectedWall = lastWallMs + elapsedDelta;
    final behind = expectedWall - wallNowMs;
    if (behind > threshold.inMilliseconds) {
      return 'Clock moved back by ${_formatDrift(behind)}';
    }
    return null;
  }

  Future<void> _storeTamper(TimeTamperStatus tamper) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_tamperKey, true);
    await prefs.setString(_tamperReasonKey, tamper.reason);
    await prefs.setInt(
      _tamperDetectedKey,
      tamper.detectedAt.millisecondsSinceEpoch,
    );
  }

  Future<void> openDateTimeSettings() async {
    if (!_isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('openDateTimeSettings');
    } catch (_) {
      return;
    }
  }
}

String _formatDrift(int driftMs) {
  final totalSeconds = (driftMs / 1000).round();
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  final hours = minutes ~/ 60;
  if (hours > 0) {
    return '${hours}h ${minutes % 60}m';
  }
  if (minutes > 0) {
    return '${minutes}m ${seconds}s';
  }
  return '${seconds}s';
}
