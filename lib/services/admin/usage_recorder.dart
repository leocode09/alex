import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cloud/account_service.dart';
import '../cloud/firebase_init.dart';
import '../cloud/firestore_paths.dart';
import 'usage_counters.dart';

/// Per-day usage counters for the super admin, written ONLY to
/// `/shops/{shopId}/usageDaily/{yyyy-MM-dd}` with `FieldValue.increment`.
///
/// Events accumulate in memory (mirrored to SharedPreferences so a kill
/// loses nothing) and are flushed in one batch:
///   - at most every [_flushInterval] (30 min) while the app runs,
///   - when the app is hidden/paused (at most every [_pauseMinGap]),
///   - only when the account is approved for its shop.
///
/// A flush subtracts exactly what it sent the moment the batch is handed
/// to Firestore (which queues it offline), so events recorded meanwhile are
/// kept and a later kill cannot double count. The commit future is never
/// awaited; a server rejection puts the counts back (except
/// `permission-denied`, which would only be rejected again).
class UsageRecorder {
  UsageRecorder._internal();
  static final UsageRecorder _instance = UsageRecorder._internal();
  factory UsageRecorder() => _instance;

  static const Duration _flushInterval = Duration(minutes: 30);
  static const Duration _pauseMinGap = Duration(minutes: 10);
  static const String _pendingPrefsKey = 'usage_pending_events';
  static const String _lastFlushPrefsKey = 'usage_last_flush_ms';

  // Counter keys also written into Firestore.
  static const String kAppOpens = 'appOpens';
  static const String kSalesCount = 'salesCount';
  static const String kSalesAmountCents = 'salesAmountCents';
  static const String kReceiptsPrinted = 'receiptsPrinted';
  static const String kProductsEdited = 'productsEdited';

  final UsageBuckets _pending = <String, Map<String, int>>{};
  Future<SharedPreferences>? _loaded;
  DateTime? _lastFlushAt;
  bool _started = false;

  /// Idempotent. Starts the periodic and on-pause flushes.
  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;
    await _ensureLoaded();
    Timer.periodic(_flushInterval, (_) {
      _flush(minGap: _flushInterval - const Duration(minutes: 1));
    });
    AppLifecycleListener(onHide: () => _flush(minGap: _pauseMinGap));
    // Send what an earlier session left behind once the account settled.
    Timer(const Duration(minutes: 1), () => _flush(minGap: _flushInterval));
  }

  // ---------- public event API ----------

  Future<void> recordAppOpen() => _bump({kAppOpens: 1});

  Future<void> recordSale({required double amount}) {
    final cents = (amount * 100).round();
    return _bump({
      kSalesCount: 1,
      if (cents > 0) kSalesAmountCents: cents,
    });
  }

  Future<void> recordReceiptPrinted() => _bump({kReceiptsPrinted: 1});

  Future<void> recordProductEdited() => _bump({kProductsEdited: 1});

  // ---------- internals ----------

  Future<SharedPreferences> _ensureLoaded() {
    return _loaded ??= () async {
      final prefs = await SharedPreferences.getInstance();
      final stored = UsageCounters.decode(prefs.getString(_pendingPrefsKey));
      UsageCounters.addAll(_pending, stored);
      UsageCounters.prune(_pending, now: DateTime.now());
      final lastMs = prefs.getInt(_lastFlushPrefsKey);
      if (lastMs != null) {
        _lastFlushAt = DateTime.fromMillisecondsSinceEpoch(lastMs);
      }
      return prefs;
    }();
  }

  Future<void> _bump(Map<String, int> counters) async {
    if (counters.isEmpty) return;
    final prefs = await _ensureLoaded();
    UsageCounters.add(
      _pending,
      UsageCounters.dayKey(DateTime.now()),
      counters,
    );
    await _persist(prefs);
  }

  Future<void> _persist(SharedPreferences prefs) async {
    try {
      if (_pending.isEmpty) {
        await prefs.remove(_pendingPrefsKey);
      } else {
        await prefs.setString(
          _pendingPrefsKey,
          UsageCounters.encode(_pending),
        );
      }
      final last = _lastFlushAt;
      if (last != null) {
        await prefs.setInt(_lastFlushPrefsKey, last.millisecondsSinceEpoch);
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('UsageRecorder persist failed: $e');
      }
    }
  }

  /// Synchronous and non-blocking: hands one batch to Firestore and
  /// returns. Skips when nothing is pending, the account is not approved
  /// for a shop, or the previous flush was less than [minGap] ago.
  void _flush({required Duration minGap}) {
    final loaded = _loaded;
    if (loaded == null || _pending.isEmpty || !FirebaseInit.available) {
      return;
    }
    final account = AccountService().current;
    final shopId = account.linkedShopId;
    if (account.firebaseUnavailable ||
        !account.hasShopApproval ||
        shopId == null) {
      return;
    }
    if (FirebaseAuth.instance.currentUser == null) {
      return;
    }
    final now = DateTime.now();
    final last = _lastFlushAt;
    if (last != null && !now.isBefore(last) && now.difference(last) < minGap) {
      return;
    }

    UsageCounters.prune(_pending, now: now);
    final snapshot = UsageCounters.copy(_pending);
    if (snapshot.isEmpty) {
      return;
    }

    final Future<void> commit;
    try {
      final db = FirebaseFirestore.instance;
      final batch = db.batch();
      snapshot.forEach((day, counters) {
        final ref = db
            .collection(FirestorePaths.shopsCollection)
            .doc(shopId)
            .collection(FirestorePaths.usageDailySubcollection)
            .doc(day);
        batch.set(
          ref,
          <String, dynamic>{
            'day': day,
            'shopId': shopId,
            'lastUpdatedAt': FieldValue.serverTimestamp(),
            for (final c in counters.entries)
              c.key: FieldValue.increment(c.value),
          },
          SetOptions(merge: true),
        );
      });
      commit = batch.commit();
    } catch (e) {
      if (kDebugMode) {
        debugPrint('UsageRecorder flush failed to start: $e');
      }
      return;
    }

    UsageCounters.subtract(_pending, snapshot);
    _lastFlushAt = now;
    unawaited(loaded.then(_persist));

    commit.catchError((Object e) {
      if (kDebugMode) {
        debugPrint('UsageRecorder flush rejected: $e');
      }
      // Rules said no: retrying would only be rejected again, so these
      // counts are dropped. Any other rejection applied nothing, so the
      // counts go back for the next flush.
      if (e is FirebaseException && e.code == 'permission-denied') {
        return;
      }
      UsageCounters.addAll(_pending, snapshot);
      unawaited(loaded.then(_persist));
    });
  }
}
