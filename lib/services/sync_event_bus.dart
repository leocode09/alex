import 'dart:async';

import 'package:flutter/foundation.dart';

import 'app_activity.dart';
import 'diag/freeze_watch.dart';

/// "Local data changed" notification for the UI providers.
class SyncEvent {
  SyncEvent({this.reason, Set<String> collections = const <String>{}})
      : collections = Set<String>.unmodifiable(collections),
        timestamp = DateTime.now();

  /// Pseudo-collection for the shop settings (receipt header, bonus rule).
  static const String settings = 'settings';

  final String? reason;

  /// `SyncCollections` names (or [settings]) that changed. Empty means
  /// "anything may have changed": every listener reloads.
  final Set<String> collections;
  final DateTime timestamp;

  /// Whether a listener interested in [collection] should reload.
  bool touches(String collection) =>
      collections.isEmpty || collections.contains(collection);

  @override
  String toString() => 'SyncEvent($reason, $collections)';
}

/// Broadcasts [SyncEvent]s, coalescing bursts: events emitted within
/// [coalesceWindow] of the first one are merged into a single event (union
/// of their collections), so a cloud first sync that imports nine
/// collections back to back reloads each provider once, not nine times.
///
/// While ALEX is idle in the background ([AppActivity]) nothing is shown,
/// so events are held and merged, and delivered as one when the app comes
/// back: reloading every screen after each import cost processor time
/// Android counts against a background app.
class SyncEventBus {
  SyncEventBus._() {
    AppActivity.instance.idle.addListener(() {
      if (!AppActivity.instance.isIdle && _held) {
        _held = false;
        _timer?.cancel();
        _flush();
      }
    });
  }

  static final SyncEventBus instance = SyncEventBus._();

  static const Duration coalesceWindow = Duration(milliseconds: 200);

  final StreamController<SyncEvent> _controller =
      StreamController<SyncEvent>.broadcast();

  Timer? _timer;
  final List<String> _reasons = <String>[];
  Set<String>? _pending;
  bool _pendingAll = false;
  bool _held = false;

  Stream<SyncEvent> get stream => _controller.stream;

  /// Queues a change notification. [collections] scopes it (empty = all).
  void emit({String? reason, Set<String> collections = const <String>{}}) {
    if (_controller.isClosed) return;
    if (reason != null && !_reasons.contains(reason)) _reasons.add(reason);
    if (collections.isEmpty) {
      _pendingAll = true;
    } else {
      (_pending ??= <String>{}).addAll(collections);
    }
    _timer ??= Timer(coalesceWindow, _flush);
  }

  void _flush() {
    _timer = null;
    if (AppActivity.instance.isIdle) {
      // Kept pending (merged with what comes next) until the app is back.
      _held = true;
      return;
    }
    final event = SyncEvent(
      reason: _reasons.isEmpty ? null : _reasons.join(','),
      collections: _pendingAll ? const <String>{} : (_pending ?? const {}),
    );
    _reasons.clear();
    _pending = null;
    _pendingAll = false;
    FreezeWatch.mark(
        'refresh ${event.collections.isEmpty ? 'all' : event.collections.join(',')}');
    if (!_controller.isClosed) _controller.add(event);
  }

  /// Delivers a queued event now (tests).
  @visibleForTesting
  void debugFlush() {
    if (_timer == null) return;
    _timer!.cancel();
    _flush();
  }
}
