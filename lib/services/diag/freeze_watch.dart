import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../app_activity.dart';

/// Finds out why a phone freezes ("ALEX isn't responding").
///
/// On Android the UI isolate shares the main thread, so a long piece of
/// Dart work freezes the screen. This keeps a short trail of what the app
/// is doing ([mark]) in `<app support>/diag/trail.txt`, written on every
/// step so the file always ends with the step the app was on, and a
/// watchdog notes every stall of the UI isolate longer than
/// [stallThreshold] (once it is over) with the step before it.
///
/// Sending is native (`FreezeReporter.kt`), because Dart cannot run while
/// the main thread is stuck: it reads this trail while the app is frozen,
/// and on the next start sends the previous run's trail when it stalled,
/// ANR'd or crashed. Only step names and counts are recorded: never shop
/// data.
class FreezeWatch {
  FreezeWatch._();

  static final FreezeWatch instance = FreezeWatch._();

  static const Duration _tick = Duration(milliseconds: 250);
  static const Duration stallThreshold = Duration(milliseconds: 900);
  static const int _trailMax = 80;

  final Stopwatch _clock = Stopwatch();
  final List<String> _trail = [];
  File? _file;
  Timer? _timer;
  AppLifecycleListener? _lifecycle;
  int _lastTickMs = 0;
  bool _started = false;

  /// Stops the watchdog (tests).
  @visibleForTesting
  void stop() {
    _timer?.cancel();
    _lifecycle?.dispose();
  }

  /// Records one step ("cloud page products 50"). Cheap; safe anywhere.
  static void mark(String step) => instance._mark(step);

  void _mark(String step) {
    if (!_started) return;
    _trail.add('${_clock.elapsedMilliseconds} $step');
    if (_trail.length > _trailMax) _trail.removeAt(0);
    _write();
  }

  /// Starts the trail and the watchdog. Never throws.
  Future<void> start() async {
    if (_started || kIsWeb || !Platform.isAndroid) return;
    _started = true;
    _clock.start();
    try {
      // Must match FreezeReporter.kt (filesDir/diag/trail.txt).
      final dir = await getApplicationSupportDirectory();
      final diag = Directory('${dir.path}/diag');
      if (!diag.existsSync()) diag.createSync(recursive: true);
      _file = File('${diag.path}/trail.txt');
      _mark('start');
      _startTicking();
      _lifecycle = AppLifecycleListener(
        onStateChange: (state) => _mark('app ${state.name}'),
      );
      // Idle in the background: no point waking the phone 4 times a second
      // (the native watchdog still sees real freezes).
      AppActivity.instance.idle.addListener(() {
        if (AppActivity.instance.isIdle) {
          _timer?.cancel();
          _timer = null;
        } else if (_timer == null) {
          _startTicking();
        }
      });
    } catch (e) {
      debugPrint('FreezeWatch: $e');
    }
  }

  void _startTicking() {
    _lastTickMs = _clock.elapsedMilliseconds;
    _timer = Timer.periodic(_tick, (_) => _onTick());
  }

  void _onTick() {
    final now = _clock.elapsedMilliseconds;
    final late = now - _lastTickMs - _tick.inMilliseconds;
    _lastTickMs = now;
    if (late >= stallThreshold.inMilliseconds) _mark('STALL ${late}ms');
  }

  void _write() {
    final file = _file;
    if (file == null) return;
    try {
      // A few KB, synchronous on purpose: the native watchdog reads this
      // file while the main thread is stuck. No fsync: the page cache
      // outlives an ANR kill (a process death, not a power cut).
      file.writeAsStringSync(_trail.join('\n'));
    } catch (_) {}
  }
}
