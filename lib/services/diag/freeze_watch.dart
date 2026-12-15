import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Finds out why a phone freezes ("ALEX isn't responding").
///
/// On Android the UI isolate shares the main thread, so a long piece of
/// Dart work freezes the screen. This keeps a short trail of what the app
/// is doing ([mark]) in a file, and a watchdog notes every stall of the
/// UI isolate longer than [stallThreshold] with the step before it. On the
/// next start, if the last run ended in an ANR (Android 11+ keeps the
/// main thread's stack, read through `alex/diag`) or stalled, the trail,
/// the stack and the phone model go to the update server (`POST /diag`).
/// Only step names and counts are recorded: never shop data.
class FreezeWatch {
  FreezeWatch._();

  static final FreezeWatch instance = FreezeWatch._();

  static const Duration _tick = Duration(milliseconds: 250);
  static const Duration stallThreshold = Duration(milliseconds: 900);
  static const int _trailMax = 80;
  static const String _endpoint = 'https://alex-pos.dimerw.workers.dev/diag';
  static const MethodChannel _channel = MethodChannel('alex/diag');
  static const String _reportedKey = 'freeze_watch_reported_exit_ms';
  static const String _idKey = 'freeze_watch_id';

  final Stopwatch _clock = Stopwatch();
  final List<String> _trail = [];
  File? _file;
  Timer? _timer;
  int _lastTickMs = 0;
  int _lastFlushMs = -10000;
  int _worstStallMs = 0;
  bool _dirty = false;
  bool _started = false;

  /// Records one step ("cloud page products 50"). Cheap; safe anywhere.
  static void mark(String step) => instance._mark(step);

  void _mark(String step) {
    if (!_started) return;
    _trail.add('${_clock.elapsedMilliseconds} $step');
    if (_trail.length > _trailMax) _trail.removeAt(0);
    _dirty = true;
  }

  /// Starts the watchdog, then sends the previous run's report if it
  /// froze. Never throws.
  Future<void> start() async {
    if (_started || kIsWeb || !Platform.isAndroid) return;
    _started = true;
    _clock.start();
    try {
      final dir = await getApplicationSupportDirectory();
      final diag = Directory('${dir.path}/diag');
      if (!diag.existsSync()) diag.createSync(recursive: true);
      final file = File('${diag.path}/trail.txt');
      final previous = file.existsSync() ? file.readAsStringSync() : '';
      _file = file;
      _mark('start');
      _flush();
      _lastTickMs = _clock.elapsedMilliseconds;
      _timer = Timer.periodic(_tick, (_) => _onTick());
      // Let the first screen settle before reading and sending.
      unawaited(Future<void>.delayed(const Duration(seconds: 20))
          .then((_) => _reportPrevious(previous)));
    } catch (e) {
      debugPrint('FreezeWatch: $e');
    }
  }

  void _onTick() {
    final now = _clock.elapsedMilliseconds;
    final late = now - _lastTickMs - _tick.inMilliseconds;
    _lastTickMs = now;
    if (late >= stallThreshold.inMilliseconds) {
      if (late > _worstStallMs) _worstStallMs = late;
      _mark('STALL ${late}ms');
      _flush();
      return;
    }
    if (_dirty && now - _lastFlushMs >= 1000) _flush();
  }

  void _flush() {
    final file = _file;
    if (file == null) return;
    _dirty = false;
    _lastFlushMs = _clock.elapsedMilliseconds;
    try {
      // Small (a few KB) and synchronous on purpose: an ANR kill must not
      // lose the last steps.
      file.writeAsStringSync(_trail.join('\n'), flush: true);
    } catch (_) {}
  }

  Future<void> _reportPrevious(String previousTrail) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final reported = prefs.getInt(_reportedKey) ?? 0;
      final exits = await _exitReasons();
      // ApplicationExitInfo.REASON_ANR == 6.
      final anrs = exits
          .where((e) => e['reason'] == 6 && _ms(e['timestamp']) > reported)
          .toList();
      final stalled = previousTrail.contains('STALL ');
      if (anrs.isEmpty && !stalled) return;
      final newest = anrs.isEmpty
          ? reported
          : anrs.map((e) => _ms(e['timestamp'])).reduce(max);

      final info = await PackageInfo.fromPlatform();
      final android = await DeviceInfoPlugin().androidInfo;
      var id = prefs.getString(_idKey);
      if (id == null) {
        id = '${DateTime.now().millisecondsSinceEpoch}-'
            '${Random.secure().nextInt(1 << 30)}';
        await prefs.setString(_idKey, id);
      }
      final body = jsonEncode({
        'id': id,
        'app': '${info.version}+${info.buildNumber}',
        'model': '${android.manufacturer} ${android.model}',
        'android': android.version.release,
        'sdk': android.version.sdkInt,
        'sentAt': DateTime.now().toIso8601String(),
        'previousTrail': previousTrail,
        'exits': [
          for (final e in exits)
            {
              'reason': e['reason'],
              'at': DateTime.fromMillisecondsSinceEpoch(_ms(e['timestamp']))
                  .toIso8601String(),
              'description': e['description'],
              'pssKb': e['pss'],
              if (e['trace'] is String) 'mainThread': _mainThread(e['trace']),
            },
        ],
      });
      final res = await http
          .post(Uri.parse(_endpoint),
              headers: {'content-type': 'application/json'}, body: body)
          .timeout(const Duration(seconds: 30));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        await prefs.setInt(_reportedKey, newest);
        _mark('freeze report sent');
      }
    } catch (e) {
      debugPrint('FreezeWatch: report failed: $e');
    }
  }

  Future<List<Map<String, Object?>>> _exitReasons() async {
    try {
      final list = await _channel.invokeMethod<List>('exitReasons');
      return [
        for (final e in list ?? const []) Map<String, Object?>.from(e as Map),
      ];
    } catch (_) {
      return const [];
    }
  }

  static int _ms(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);

  /// The `"main"` thread section of an ANR trace (plus the header lines),
  /// capped so the report stays small.
  static String _mainThread(Object? trace) {
    final text = trace.toString();
    final start = text.indexOf('\n"main"');
    if (start < 0) {
      return text.length > 20000 ? text.substring(0, 20000) : text;
    }
    var end = text.indexOf('\n\n"', start + 1);
    if (end < 0) end = text.length;
    final header = text.substring(0, min(1500, start));
    final main = text.substring(start, min(end, start + 30000));
    return '$header\n...\n$main';
  }
}
