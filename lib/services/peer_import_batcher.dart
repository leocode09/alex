import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/sync_data.dart';
import 'app_activity.dart';
import 'diag/freeze_watch.dart';
import 'sync_service.dart';

/// Imports what LAN and Bluetooth peers send.
///
/// While ALEX is in use each batch is imported at once. While it is idle in
/// the background ([AppActivity]), batches are gathered and imported as one
/// ([SyncData.merge]) every [idleInterval], and at once when the app comes
/// back. Each import saves whole collections and reconciles stock (about
/// half a second on a shop phone, whatever its size), and peers selling
/// all day sent one every few seconds: Android closed ALEX for it.
///
/// Every caller gets the result of the import its batch went into. The
/// batches wait in memory: a sender must not count them as delivered
/// before that result (Bluetooth acks only then), or must resend after a
/// restart (LAN sends the whole history to a phone that reconnects).
class PeerImportBatcher {
  PeerImportBatcher._() {
    AppActivity.instance.idle.addListener(() {
      if (!AppActivity.instance.isIdle && _pending.isNotEmpty) {
        unawaited(_flush());
      }
    });
  }

  static final PeerImportBatcher instance = PeerImportBatcher._();

  /// How often gathered batches are imported while idle (tests shorten
  /// it). Below the 5-minute link timeout of Bluetooth peers on 1.0.29.
  static Duration idleInterval = const Duration(minutes: 3);

  /// Replaces [SyncService.importData] (tests).
  @visibleForTesting
  Future<SyncResult> Function(SyncData data)? importOverride;

  final List<SyncData> _pending = [];
  Completer<SyncResult>? _waiting;
  Timer? _timer;

  /// Whether batches are being gathered now.
  bool get holding => AppActivity.instance.isIdle;

  Future<SyncResult> import(SyncData data) {
    if (!holding && _pending.isEmpty) return _import(data);
    _pending.add(data);
    _timer ??= Timer(holding ? idleInterval : Duration.zero, () {
      unawaited(_flush());
    });
    return (_waiting ??= Completer<SyncResult>()).future;
  }

  Future<void> _flush() async {
    _timer?.cancel();
    _timer = null;
    if (_pending.isEmpty) return;
    final parts = List<SyncData>.of(_pending);
    _pending.clear();
    final waiting = _waiting;
    _waiting = null;
    FreezeWatch.mark('import gathered ${parts.length}');
    SyncResult result;
    try {
      result = await _import(SyncData.merge(parts));
    } catch (e) {
      result = SyncResult(success: false, message: 'Sync failed: $e');
    }
    waiting?.complete(result);
  }

  Future<SyncResult> _import(SyncData data) =>
      importOverride?.call(data) ?? SyncService().importData(data);

  @visibleForTesting
  void debugReset() {
    _timer?.cancel();
    _timer = null;
    _pending.clear();
    _waiting = null;
    importOverride = null;
  }
}
