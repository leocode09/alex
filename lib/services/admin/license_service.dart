import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../../models/account_state.dart';
import '../../models/license_policy.dart';
import '../cloud/account_service.dart';
import '../cloud/firebase_init.dart';
import '../cloud/firestore_paths.dart';
import 'install_id_service.dart';

/// Retry delay for a license doc listener after its [failures]-th
/// consecutive error. `permission-denied` usually needs an account change
/// (or this install's device report landing), so it starts slower; transient
/// errors (`unavailable`, `resource-exhausted`) start at 15 s. Both double
/// per failure, capped at 10 minutes.
@visibleForTesting
Duration licenseRetryDelay(int failures, {String? code}) {
  final base = code == 'permission-denied'
      ? const Duration(minutes: 1)
      : const Duration(seconds: 15);
  const cap = Duration(minutes: 10);
  final exponent = (failures - 1).clamp(0, 10);
  final delay = base * (1 << exponent);
  return delay > cap ? cap : delay;
}

/// Produces the merged [LicensePolicy] for the rest of the app.
///
/// It follows [AccountService.watch] for the signed-in uid and linked shop
/// and listens to exactly two docs: `/shops/{shopId}` (license fields) and
/// `/devices/{installId}` (`blocked`). A listener that errors is nulled and
/// re-attached with backoff; the last-known policy is kept meanwhile so an
/// error never lifts (or invents) a block. When signed out, or without
/// Firebase, the policy is [LicensePolicy.unrestricted].
///
/// The stream only emits when the policy changes, plus once when a known
/// license expiry passes so the router re-evaluates the lock.
///
/// This service does not enforce the policy on its own — the `LicenseGate`
/// helper and the router redirect consume it.
class LicenseService {
  LicenseService._internal();
  static final LicenseService _instance = LicenseService._internal();
  factory LicenseService() => _instance;

  StreamController<LicensePolicy>? _controller;
  LicensePolicy _current = LicensePolicy.unrestricted;

  late final _DocWatch _shopWatch = _DocWatch('shop', _emitMerged);
  late final _DocWatch _deviceWatch = _DocWatch('device', _emitMerged);

  StreamSubscription<AccountState>? _accountSub;
  String? _accountKey;
  Timer? _expiryTimer;

  Future<void>? _running;
  bool _rerun = false;

  LicensePolicy get current => _current;

  /// Emits [policy] as if the license docs had changed.
  @visibleForTesting
  void debugEmit(LicensePolicy policy) => _emit(policy);

  Stream<LicensePolicy> watch() {
    _controller ??= StreamController<LicensePolicy>.broadcast(
      onListen: () {
        _ensureStarted();
        unawaited(_schedule());
      },
    );
    final shared = _controller!.stream;
    // Replay the latest policy to the new subscriber only, so existing
    // listeners don't receive a duplicate each time someone subscribes.
    return Stream<LicensePolicy>.multi((sub) {
      sub.add(_current);
      final inner = shared.listen(
        sub.addSync,
        onError: sub.addErrorSync,
        onDone: sub.closeSync,
      );
      sub
        ..onPause = inner.pause
        ..onResume = inner.resume
        ..onCancel = inner.cancel;
    }, isBroadcast: true);
  }

  /// Re-evaluates which docs to listen to. Account changes (uid / shop)
  /// are followed automatically; calling this is only needed once Firebase
  /// has finished initializing. Listeners waiting out an error backoff
  /// keep waiting.
  Future<void> refresh() {
    _ensureStarted();
    return _schedule();
  }

  void _ensureStarted() {
    if (_accountSub != null) {
      return;
    }
    _accountSub = AccountService().watch().listen(
      (state) {
        final key = '${state.uid}|${state.linkedShopId}|'
            '${state.firebaseUnavailable}|${state.allowsAppAccess}|'
            '${state.stage == AccountStage.unknown}';
        if (key == _accountKey) {
          return;
        }
        _accountKey = key;
        unawaited(_schedule());
      },
      onError: (Object e) {
        if (kDebugMode) {
          debugPrint('LicenseService account stream error: $e');
        }
      },
    );
  }

  /// Serializes [_apply] runs. A request that arrives while one is running
  /// is queued (coalesced into a single follow-up run), never dropped.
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
          await _apply();
        } catch (e, st) {
          if (kDebugMode) {
            debugPrint('LicenseService apply failed: $e\n$st');
          }
        }
      } while (_rerun);
    } finally {
      _running = null;
    }
  }

  Future<void> _apply() async {
    if (!FirebaseInit.available) {
      _shopWatch.target(null);
      _deviceWatch.target(null);
      _emitMerged();
      return;
    }
    final installId = await InstallIdService.ensure();
    final account = AccountService().current;
    // Listening requires a live Auth session; a cached account state
    // alone would only produce permission-denied errors.
    final uid = account.stage == AccountStage.signedOut
        ? null
        : FirebaseAuth.instance.currentUser?.uid;
    final db = FirebaseFirestore.instance;

    _deviceWatch.target(
      uid == null
          ? null
          : db.collection(FirestorePaths.devicesCollection).doc(installId),
      authKey: uid,
    );
    // While the account is still resolving, keep the shop listener as is
    // so a disabled shop doesn't flicker unlocked.
    if (account.stage != AccountStage.unknown || uid == null) {
      // Only accounts that reach the POS need the shop license; pending or
      // rejected registrations are gated by the account screens anyway
      // (and rejected staff can't read the shop doc).
      final shopId = account.allowsAppAccess ? account.linkedShopId : null;
      _shopWatch.target(
        uid == null || shopId == null
            ? null
            : db.collection(FirestorePaths.shopsCollection).doc(shopId),
        authKey: uid,
      );
    }
    _emitMerged();
  }

  void _emitMerged() {
    _emit(LicensePolicy.fromDocs(
      shop: _shopWatch.data,
      device: _deviceWatch.data,
    ));
  }

  void _emit(LicensePolicy policy, {bool force = false}) {
    if (policy == _current && !force) {
      return;
    }
    _current = policy;
    final c = _controller;
    if (c != null && !c.isClosed) {
      c.add(policy);
    }
    _scheduleExpiryCheck();
  }

  /// Re-emits the (unchanged) policy when its expiry passes so the router
  /// redirect runs again and locks the app without waiting for a doc change.
  void _scheduleExpiryCheck() {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final at = _current.expiresAt;
    if (at == null) {
      return;
    }
    final now = DateTime.now();
    if (!at.isAfter(now)) {
      return;
    }
    var wait = at.difference(now) + const Duration(seconds: 1);
    // Long timers overflow on web and drift across device sleep; re-check
    // at least twice a day instead.
    const maxWait = Duration(hours: 12);
    if (wait > maxWait) {
      wait = maxWait;
    }
    _expiryTimer = Timer(wait, () {
      _expiryTimer = null;
      if (_current.isExpired) {
        _emit(_current, force: true);
      } else {
        _scheduleExpiryCheck();
      }
    });
  }
}

/// One self-healing doc listener. Keeps the last snapshot data across
/// errors, nulls the dead subscription, and re-attaches with backoff.
class _DocWatch {
  _DocWatch(this.label, this.onChange);

  static const int _maxPermissionDeniedRetries = 5;

  final String label;
  final VoidCallback onChange;

  Map<String, dynamic>? data;

  String? _path;
  String? _authKey;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _sub;
  Timer? _retry;
  int _failures = 0;

  /// Points the watch at [ref] (null = stop and forget). Re-listens when
  /// the doc or the auth user changes; otherwise a live listener or a
  /// pending backoff retry is left alone.
  void target(
    DocumentReference<Map<String, dynamic>>? ref, {
    String? authKey,
  }) {
    final path = ref?.path;
    final sameTarget = path == _path && authKey == _authKey;
    if (sameTarget && (_sub != null || _retry != null || ref == null)) {
      return;
    }
    if (path != _path) {
      // Another shop's license never applies to this one.
      data = null;
      _failures = 0;
    }
    _cancel();
    _path = path;
    _authKey = authKey;
    if (ref != null) {
      _listen(ref);
    }
  }

  void _listen(DocumentReference<Map<String, dynamic>> ref) {
    _sub = ref.snapshots().listen(
      (snap) {
        _failures = 0;
        data = snap.data();
        onChange();
      },
      onError: (Object e) {
        _sub = null;
        _failures++;
        final code = e is FirebaseException ? e.code : null;
        if (code == 'permission-denied' &&
            _failures >= _maxPermissionDeniedRetries) {
          // Rules keep saying no: stop until the next target() (account
          // change or refresh) instead of retrying all day.
          if (kDebugMode) {
            debugPrint('LicenseService $label listener denied; giving up '
                'until the account changes');
          }
          return;
        }
        final delay = licenseRetryDelay(_failures, code: code);
        if (kDebugMode) {
          debugPrint('LicenseService $label listener error ($code); '
              'retrying in ${delay.inSeconds}s');
        }
        _retry?.cancel();
        _retry = Timer(delay, () {
          _retry = null;
          // If the session changed meanwhile, wait for the next target()
          // (driven by the account stream) instead of retrying blindly.
          if (_path == ref.path &&
              _sub == null &&
              FirebaseAuth.instance.currentUser?.uid == _authKey) {
            _listen(ref);
          }
        });
      },
      cancelOnError: true,
    );
  }

  void _cancel() {
    _retry?.cancel();
    _retry = null;
    final sub = _sub;
    _sub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
  }
}
