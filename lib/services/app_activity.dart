import 'dart:async';

import 'package:flutter/widgets.dart';

import 'diag/freeze_watch.dart';

/// Whether ALEX is in use, or has sat in the background for a while.
///
/// Android closes an app that keeps using more than 2% of the processor
/// once it has been in the background for a quarter of an hour ("excessive
/// cpu"). It happened on a shop phone whose LAN peers sent a sale every few
/// seconds: each one was imported at once (about half a second: whole
/// collections saved, stock reconciled) and every screen then reloaded.
///
/// So after [idleAfter] in the background ALEX goes [idle]: screens stop
/// reloading (`SyncEventBus`), changes from LAN and Bluetooth peers are
/// gathered and saved together every few minutes (`PeerImportBatcher`),
/// cloud listeners pause, LAN announces itself less often and the freeze
/// watchdog sleeps. Coming back to the app ends it at once, and everything
/// held catches up. Sending this phone's own changes is never held.
class AppActivity {
  AppActivity._();

  static final AppActivity instance = AppActivity._();

  /// How long ALEX waits in the background before going idle (tests
  /// shorten it). Short trips (a call, the camera) change nothing.
  static Duration idleAfter = const Duration(minutes: 2);

  /// True while ALEX is idle in the background.
  final ValueNotifier<bool> idle = ValueNotifier<bool>(false);

  bool get isIdle => idle.value;

  bool _background = false;
  Timer? _timer;
  AppLifecycleListener? _listener;

  /// Follows the app's lifecycle. Call once, after the binding is ready.
  void attach() {
    _listener ??= AppLifecycleListener(
      onStateChange: (state) => setBackground(
        state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached,
      ),
    );
  }

  /// The app went to the background (true) or came back (false).
  @visibleForTesting
  void setBackground(bool background) {
    if (background == _background) return;
    _background = background;
    _timer?.cancel();
    _timer = null;
    if (background) {
      _timer = Timer(idleAfter, () {
        _timer = null;
        _setIdle(true);
      });
    } else {
      _setIdle(false);
    }
  }

  void _setIdle(bool value) {
    if (idle.value == value) return;
    FreezeWatch.mark(value ? 'idle' : 'awake');
    idle.value = value;
  }

  @visibleForTesting
  void debugReset() {
    _timer?.cancel();
    _timer = null;
    _background = false;
    idle.value = false;
  }
}
