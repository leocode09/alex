import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/license_gate.dart';
import '../../models/license_policy.dart';
import '../../models/shop_app_settings.dart';
import '../../models/sync_data.dart';
import '../../repositories/sale_repository.dart';
import '../retention/local_retention_service.dart';
import '../shop_app_settings_service.dart';
import '../sync_event_bus.dart';
import '../sync_service.dart';
import 'account_service.dart';
import 'cloud_entity_mapper.dart';
import 'firebase_init.dart';
import 'firestore_paths.dart';
import '../app_activity.dart';
import '../diag/freeze_watch.dart';

enum CloudSyncStatus {
  disabled,
  notJoined,
  pendingApproval,
  connecting,
  online,
  offline,
  error,

  /// Local data belongs to another shop; nothing syncs until the user
  /// clears it from the Cloud Sync page.
  shopMismatch,
}

class CloudSyncAction {
  final DateTime at;
  final String reason;
  final String message;
  final bool success;

  CloudSyncAction({
    required this.reason,
    required this.message,
    required this.success,
  }) : at = DateTime.now();
}

/// Cloud backup + two-way sync for the approved member's shop.
///
/// Quota-first design:
///  - Push uploads only what changed since the last acknowledged push
///    (per-shop watermark), skips versions the cloud already has (echo
///    suppression via known remote versions), uploads each tombstone once,
///    and makes no network call for an empty delta.
///  - Pull is listener-only: one query per collection on
///    `cloudUpdatedAt > cursor - grace`. Only a device's first sync reads the
///    catalog in full; sales and inventory movements are bounded to the local
///    retention window (plus unpaid sales).
///  - Imports go through [SyncService.importData] (serialized, upsert,
///    newest wins).
///
/// Only the sync coordinator calls [start] / [stop]. [triggerSync] never
/// starts the service. Public APIs never throw.
class CloudSyncService extends ChangeNotifier {
  CloudSyncService._internal() {
    AppActivity.instance.idle.addListener(_onIdleChanged);
  }

  static final CloudSyncService _instance = CloudSyncService._internal();

  factory CloudSyncService() => _instance;

  final SyncService _syncService = SyncService();
  final SaleRepository _saleRepo = SaleRepository();

  static const Duration _syncDebounce = Duration(seconds: 2);
  static const Duration _minSyncInterval = Duration(seconds: 3);

  /// Re-export window behind the push watermark (covers records stamped
  /// just before an export but saved just after it).
  static const Duration _deltaGrace = Duration(minutes: 2);

  /// Overlap behind the pull cursor (server timestamps).
  static const Duration _cursorGrace = Duration(seconds: 2);

  /// Minimum first-sync window for sales / inventory movements; the actual
  /// window matches local retention (which may be wider for the bonus rule).
  static const Duration firstSyncWindow =
      Duration(days: LocalRetentionService.retentionDays);

  /// A listener's result set is every doc written since it attached (its
  /// cursor is fixed then), and the Firestore plugin sends all of them on
  /// every event: serialized on Android's main thread and decoded on the UI
  /// isolate, several times per sale (pending, acknowledged). Left open all
  /// day, each sale got slower until the till froze. Once a server snapshot
  /// holds more than this many docs, the listener re-attaches from its
  /// cursor, as an app restart does, and starts over nearly empty. That
  /// costs one query reading only the docs inside [_cursorGrace].
  @visibleForTesting
  static const int relistenAfterDocs = 100;

  static const int _batchLimit = 450; // Firestore hard cap is 500.
  static const int _salesPerPush = 900;
  static const Duration _baseBackoff = Duration(seconds: 5);
  static const Duration _maxBackoff = Duration(minutes: 10);
  static const Duration _persistDelay = Duration(milliseconds: 1500);
  static const int _maxLogEntries = 80;
  static const int _maxActions = 200;
  static const String _settingsTarget = 'settings/app';
  static const String _legacyCursorPrefix = 'cloud_last_pulled_';

  static const Set<String> _boundedFirstSync = {
    SyncCollections.sales,
    SyncCollections.inventoryMovements,
  };

  // ---- lifecycle ----
  int _generation = 0;
  Future<void>? _starting;
  bool _running = false;
  bool _blockedByShopMismatch = false;
  String? _shopId;
  CloudSyncState? _state;

  // ---- push ----
  Timer? _debounceTimer;
  Timer? _retryPushTimer;
  Timer? _deferredPushTimer;
  DateTime? _lastPushAt;
  bool _pushing = false;
  bool _pendingPush = false;
  int _pushFailures = 0;
  int _pendingUploads = 0;

  // ---- pull ----
  final Map<String, StreamSubscription<QuerySnapshot<Map<String, dynamic>>>>
      _listeners = {};
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _settingsListener;
  final Set<String> _awaitingServerSnapshot = {};
  final Set<String> _deadListeners = {};

  /// Collections re-attached to keep their result set small (see
  /// [relistenAfterDocs]); their next cache snapshot does not mean offline.
  final Set<String> _relistened = {};
  final Set<String> _relistening = {};

  /// Collections whose listener is paused while ALEX is idle (see
  /// [_onIdleChanged]).
  final Set<String> _pausedListeners = {};
  Timer? _reattachTimer;
  int _listenerFailures = 0;
  Future<void> _snapshotQueue = Future<void>.value();
  Timer? _persistTimer;

  // ---- status ----
  CloudSyncStatus _status = CloudSyncStatus.disabled;
  String _statusDetail = 'Cloud sync has not started.';
  String? _lastError;
  final List<String> _logs = [];
  final List<CloudSyncAction> _actions = [];

  CloudSyncStatus get status => _status;

  /// Human-readable explanation of [status] for the Cloud Sync page.
  String get statusDetail => _statusDetail;
  String? get lastError => _lastError;
  bool get isRunning => _running;
  String? get shopId => _shopId;
  String? get shopCode => AccountService().current.shopCode;
  String? get shopName => AccountService().current.shopName;
  List<String> get logs => List.unmodifiable(_logs);
  List<CloudSyncAction> get actions => List.unmodifiable(_actions);

  /// Changes queued for upload whose server acknowledgement is pending
  /// (stays > 0 while offline).
  int get pendingUploads => _pendingUploads;

  /// True until every listener delivered its first server snapshot.
  bool get isInitialPullInProgress =>
      _running && !_blockedByShopMismatch && _awaitingServerSnapshot.isNotEmpty;

  bool get hasShopMismatch => _blockedByShopMismatch;

  DateTime? get lastSyncAt {
    final ms = _state?.lastSyncAtMs;
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  // ======================= LIFECYCLE =======================

  /// Starts sync for the account's shop. Idempotent and re-entrancy safe:
  /// concurrent calls share one start, a [stop] during start cancels it.
  /// Checks Firebase, license, sign-in, shop approval and the shop guard
  /// itself; when a check fails the status explains why and the service
  /// stays stopped (call again after the account changes).
  Future<void> start() {
    if (_running && _shopId == AccountService().current.linkedShopId) {
      return Future<void>.value();
    }
    final inFlight = _starting;
    if (inFlight != null) return inFlight;
    final future = _start().catchError((Object e) {
      _addLog('Start failed: $e');
    });
    _starting = future;
    future.whenComplete(() {
      if (identical(_starting, future)) _starting = null;
    });
    return future;
  }

  Future<void> stop() async {
    _generation++;
    _starting = null;
    final wasRunning = _running;
    await _teardown();
    _running = false;
    _blockedByShopMismatch = false;
    _shopId = null;
    _setStatus(CloudSyncStatus.disabled, 'Cloud sync is stopped.');
    if (wasRunning) _addLog('Cloud sync stopped.');
    notifyListeners();
  }

  Future<void> _start() async {
    final gen = ++_generation;
    await _teardown();
    if (gen != _generation) return;
    _running = false;
    _blockedByShopMismatch = false;

    if (!FirebaseInit.available) {
      return _notStarted(CloudSyncStatus.disabled,
          'Firebase is not configured on this build.');
    }
    if (!LicenseGate.isAllowed(FeatureKey.cloudSync)) {
      return _notStarted(CloudSyncStatus.disabled,
          'Cloud sync is disabled by the administrator.');
    }
    if (FirebaseAuth.instance.currentUser == null) {
      return _notStarted(
          CloudSyncStatus.disabled, 'Sign in to back up and sync shop data.');
    }
    final account = AccountService().current;
    final shopId = account.linkedShopId;
    if (shopId == null) {
      return _notStarted(CloudSyncStatus.notJoined,
          'Create or join a shop to back up and sync data.');
    }
    if (!account.hasShopApproval) {
      return _notStarted(
        CloudSyncStatus.pendingApproval,
        'Cloud sync starts once the shop owner approves this account. '
        'You can keep selling and share with nearby devices meanwhile.',
      );
    }

    _setStatus(CloudSyncStatus.connecting, 'Connecting to the shop…');
    notifyListeners();

    final state = await CloudSyncState.load(shopId);
    // Same rule as LAN sharing (SyncService.checkLocalDataShop).
    final check = await _syncService.checkLocalDataShop(shopId);
    if (gen != _generation) return;

    if (check == ShopDataCheck.mismatch) {
      _shopId = shopId;
      _running = true;
      _blockedByShopMismatch = true;
      _setStatus(
        CloudSyncStatus.shopMismatch,
        'This phone has data from another shop. Clear it to start syncing '
        'with ${account.shopName ?? 'this shop'}.',
      );
      _addLog('Paused: local data belongs to another shop.');
      notifyListeners();
      return;
    }
    var stateChanged = false;
    // Adopted for this shop (here or by LAN sharing): sync from scratch,
    // without uploading the previous shop's deletions.
    final inherited = await _syncService.pendingAdoption(shopId);
    if (inherited != null) {
      state.reset();
      state.pushedTombstones.addAll(inherited);
      stateChanged = true;
    } else if (state.cursors.isNotEmpty &&
        !await _syncService.hasLocalBusinessData()) {
      // Local data was wiped but cursors survived: pull from scratch.
      await _prepareFreshPull(state);
      stateChanged = true;
    }
    // Detect the old full-snapshot sync before its prefs are removed.
    if (state.pushWatermarkMs == null &&
        !state.legacyUpgrade &&
        await _hasLegacyPrefs()) {
      state.legacyUpgrade = true;
      stateChanged = true;
    }
    if (stateChanged) await _saveState(state);
    if (inherited != null) await _syncService.completeAdoption(shopId);
    await _removeLegacyPrefs();
    // Unpaid sales uploaded without `amountDue` by older versions.
    await _saleRepo.requeueUnpaidSalesOnce();
    if (gen != _generation) return;

    _shopId = shopId;
    _state = state;
    _running = true;
    _listenerFailures = 0;
    _pushFailures = 0;
    _awaitingServerSnapshot
      ..clear()
      ..addAll(SyncCollections.cloud)
      ..add(_settingsTarget);
    for (final collection in SyncCollections.cloud) {
      unawaited(_attachCollection(collection, gen));
    }
    _attachSettings(gen);
    _setStatus(
      CloudSyncStatus.connecting,
      state.cursors.isEmpty
          ? 'Downloading shop data for the first time…'
          : 'Checking for changes…',
    );
    _addLog('Cloud sync started (shop $shopId).');
    notifyListeners();
    unawaited(_push('start'));
  }

  void _notStarted(CloudSyncStatus status, String detail) {
    _running = false;
    _setStatus(status, detail);
    _addLog(detail);
    notifyListeners();
  }

  Future<void> _teardown() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _retryPushTimer?.cancel();
    _retryPushTimer = null;
    _deferredPushTimer?.cancel();
    _deferredPushTimer = null;
    _reattachTimer?.cancel();
    _reattachTimer = null;
    _deadListeners.clear();
    _pausedListeners.clear();
    _awaitingServerSnapshot.clear();
    final subs = <StreamSubscription<Object?>>[
      ..._listeners.values,
      if (_settingsListener != null) _settingsListener!,
    ];
    _listeners.clear();
    _settingsListener = null;
    for (final sub in subs) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    _persistTimer?.cancel();
    _persistTimer = null;
    final state = _state;
    _state = null;
    if (state != null) await _saveState(state);
  }

  /// Permission denied: stop syncing and say why. Never signs out.
  void _halt(String detail) {
    _generation++;
    unawaited(_teardown());
    _running = false;
    _blockedByShopMismatch = false;
    _lastError = detail;
    _setStatus(CloudSyncStatus.error, detail);
    _addLog(detail);
    notifyListeners();
  }

  bool _accountStillValid(String shopId) {
    final account = AccountService().current;
    return account.hasShopApproval && account.linkedShopId == shopId;
  }

  /// Clears this phone's business data when it belongs to another shop
  /// (found by cloud sync or by LAN sharing — pending staff have no cloud
  /// sync yet), adopts the empty data for the current shop and restarts
  /// cloud sync if the mismatch paused it. Returns false when there was
  /// nothing to clear. Use [SyncCoordinator.clearLocalDataFromOtherShop] so
  /// LAN sharing is re-evaluated too.
  Future<bool> clearLocalDataAndSync() async {
    final shopId = AccountService().current.linkedShopId;
    if (shopId == null) return false;
    final gen = _generation;
    var cleared = false;
    if (await _syncService.checkLocalDataShop(shopId) ==
        ShopDataCheck.mismatch) {
      _addLog('Clearing local data from the previous shop…');
      await _syncService.clearLocalBusinessData();
      await _syncService.checkLocalDataShop(shopId); // Adopts the empty data.
      cleared = true;
    }
    if (gen == _generation && _blockedByShopMismatch) {
      _blockedByShopMismatch = false;
      _running = false;
      await start();
    }
    return cleared;
  }

  /// Local data was wiped on purpose (Settings → Clear All Data): forget
  /// [shopId]'s pull cursors and push watermark so the next start downloads
  /// the shop from scratch. The record of which tombstones really reached
  /// the cloud is kept, so a deletion that was never uploaded still goes up
  /// on the next push (and uploaded ones are not sent twice). Call while
  /// sync is stopped.
  Future<void> resetForFreshPull(String shopId) async {
    final state = await CloudSyncState.load(shopId);
    final uploadedTombstones = Set<String>.of(state.pushedTombstones);
    state
      ..reset()
      ..pushedTombstones.addAll(uploadedTombstones);
    await _saveState(state);
  }

  /// How many local changes of [shopId] are not confirmed in the cloud yet:
  /// everything the next push would upload (changed records, sales not
  /// marked backed up, records relayed from LAN peers, deletions not
  /// uploaded), including changes held back for a LAN peer. Works whether
  /// or not sync is running (it reads the persisted bookkeeping).
  Future<int> countUnsyncedChanges(String shopId) async {
    final running = _state;
    final state = running != null && running.shopId == shopId
        ? running
        : await CloudSyncState.load(shopId);
    final pending = await _planPush(
      state,
      DateTime.now(),
      salesLimit: 1 << 30,
    );
    return pending.plan.writes.length + pending.plan.deferredCount;
  }

  /// Uploads [shopId]'s pending changes now and waits, at most [timeout],
  /// until the cloud acknowledged all of them. Returns how many are still
  /// not confirmed (0 when everything is backed up). When sync is not
  /// running for [shopId] nothing is uploaded and the pending count is
  /// returned as is.
  Future<int> uploadPendingAndWait(
    String shopId, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    var remaining = await countUnsyncedChanges(shopId);
    bool canUpload() =>
        _running && !_blockedByShopMismatch && _shopId == shopId;
    if (remaining == 0 || !canUpload()) return remaining;
    final deadline = DateTime.now().add(timeout);
    var lastKick = DateTime.now();
    syncNow();
    while (DateTime.now().isBefore(deadline) && canUpload()) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (_pushing) continue; // Waiting for the server acknowledgement.
      remaining = await countUnsyncedChanges(shopId);
      if (remaining == 0) return 0;
      // Backlog or a failed attempt: upload again, but not in a busy loop.
      if (DateTime.now().difference(lastKick) >= const Duration(seconds: 3)) {
        lastKick = DateTime.now();
        syncNow();
      }
    }
    return countUnsyncedChanges(shopId);
  }

  /// Fresh first sync for [state]'s shop, without re-uploading the local
  /// tombstones (they are already in the cloud or belong to another shop).
  Future<void> _prepareFreshPull(CloudSyncState state) async {
    state.reset();
    state.pushedTombstones.addAll(await _syncService.allTombstoneKeys());
  }

  // ======================= PUSH =======================

  /// Debounced upload of local changes. Safe on hot paths: returns
  /// immediately, never starts the service, never throws.
  void triggerSync({String reason = 'update'}) {
    if (!_running || _blockedByShopMismatch) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_syncDebounce, () {
      final last = _lastPushAt;
      final wait = last == null
          ? Duration.zero
          : _minSyncInterval - DateTime.now().difference(last);
      if (wait > Duration.zero) {
        _debounceTimer = Timer(wait, () => unawaited(_push(reason)));
      } else {
        unawaited(_push(reason));
      }
    });
  }

  /// "Sync now": re-attaches failed listeners and uploads immediately.
  void syncNow() {
    if (!_running || _blockedByShopMismatch) {
      _addLog('Sync now skipped: $_statusDetail');
      notifyListeners();
      return;
    }
    _listenerFailures = 0;
    _pushFailures = 0;
    if (_deadListeners.isNotEmpty) {
      _reattachTimer?.cancel();
      _reattachTimer = null;
      _reattachDead();
    }
    _retryPushTimer?.cancel();
    _retryPushTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    unawaited(_push('manual'));
  }

  Future<void> _push(String reason) async {
    final shopId = _shopId;
    final state = _state;
    if (!_running ||
        _blockedByShopMismatch ||
        shopId == null ||
        state == null) {
      return;
    }
    if (!_accountStillValid(shopId)) {
      _addLog('Upload skipped: account is no longer approved for this shop.');
      return;
    }
    // The first upload waits for the first full download so the known
    // remote versions suppress re-uploading what the cloud already has.
    if (_pushing ||
        (state.pushWatermarkMs == null && _awaitingServerSnapshot.isNotEmpty)) {
      _pendingPush = true;
      return;
    }
    _pushing = true;
    _pendingPush = false;
    final gen = _generation;
    var hasBacklog = false;

    try {
      final capturedAt = DateTime.now();
      final watermarkMs = state.pushWatermarkMs;
      final pending = await _planPush(state, capturedAt);
      final plan = pending.plan;
      final relayKeys = pending.relayKeys;
      hasBacklog = pending.hasBacklog;
      if (relayKeys.isNotEmpty) {
        // Not uploaded and not held back for the peer: the cloud already has
        // this version or a newer one (or the record is gone locally).
        final writing = {for (final w in plan.writes) w.key};
        await SyncService.clearPendingCloudRelay(relayKeys.where((k) =>
            !writing.contains(k) && !SyncService.importedFromPeerRecently(k)));
      }
      final settings = await _settingsToPush(state);
      final nextWatermark = CloudPushPlanner.nextWatermark(
        previous: watermarkMs == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(watermarkMs),
        capturedAt: capturedAt,
        earliestDeferred: plan.earliestDeferredVersion,
      );
      if (plan.deferredCount > 0) {
        _deferredPushTimer ??= Timer(
          SyncService.peerRelayWindow + const Duration(seconds: 3),
          () {
            _deferredPushTimer = null;
            triggerSync(reason: 'peer_relay');
          },
        );
      }

      if (plan.isEmpty && settings == null) {
        // Nothing to upload: no network call at all.
        state.pushWatermarkMs = nextWatermark.millisecondsSinceEpoch;
        state.prune(_deltaGrace);
        _schedulePersist(state);
        return;
      }

      // Stopped while the upload was planned (a shop switch swaps the local
      // data right after stopping): what was read may be another shop's.
      if (gen != _generation) return;
      await _commit(shopId, state, plan.writes, settings);
      state.pushWatermarkMs = math.max(
        state.pushWatermarkMs ?? 0,
        nextWatermark.millisecondsSinceEpoch,
      );
      state.prune(_deltaGrace);
      state.lastSyncAtMs = DateTime.now().millisecondsSinceEpoch;
      await _saveState(state);
      _lastPushAt = DateTime.now();
      _pushFailures = 0;
      final count = plan.writes.length + (settings == null ? 0 : 1);
      _addAction(
        reason: reason,
        message: 'Uploaded $count change${count == 1 ? '' : 's'}.',
        success: true,
      );
      if (gen == _generation) {
        _lastError = null;
        _setStatus(CloudSyncStatus.online, 'Up to date.');
      }
      unawaited(LocalRetentionService.instance.run());
    } catch (e) {
      if (gen == _generation) _onPushFailure(e, reason);
    } finally {
      _pushing = false;
      _pendingUploads = 0;
      notifyListeners();
      // A trigger that arrived meanwhile (possibly from a newer start while
      // this upload waited for its acknowledgement) runs now.
      if (_running && (_pendingPush || (gen == _generation && hasBacklog))) {
        _pendingPush = false;
        triggerSync(reason: 'coalesced');
      }
    }
  }

  /// What the next push would upload for [state]: records changed since the
  /// watermark that the cloud does not hold yet, sales not confirmed backed
  /// up (at most [salesLimit]), records relayed from LAN peers and
  /// tombstones not uploaded yet.
  Future<({CloudPushPlan plan, Set<String> relayKeys, bool hasBacklog})>
      _planPush(
    CloudSyncState state,
    DateTime capturedAt, {
    int salesLimit = _salesPerPush,
  }) async {
    final watermarkMs = state.pushWatermarkMs;
    final since = watermarkMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            watermarkMs - _deltaGrace.inMilliseconds);

    final delta = await _syncService.exportChangedSince(
      since ?? DateTime.fromMillisecondsSinceEpoch(0),
      includeSales: false,
    );
    var hasBacklog = false;
    var sales = await _saleRepo.getSalesNotBackedUp(limit: salesLimit);
    if (sales != null) {
      hasBacklog = sales.length >= salesLimit;
    } else {
      // No SQLite bookkeeping on this device: fall back to timestamps.
      sales = (await _saleRepo.getAllSales())
          .where((s) =>
              since == null ||
              SyncService.isChangedSince(since, s.updatedAt, s.createdAt))
          .toList();
    }

    // Records imported from LAN peers go up whatever their timestamps
    // (they usually predate our watermark).
    final relayKeys = await SyncService.pendingCloudRelay();
    final relayRecords = await _syncService.recordsForKeys(relayKeys);

    final firstSyncFloor = capturedAt.subtract(firstSyncWindow);
    final records = <SyncRecord>[
      for (final r in delta.records())
        // A phone upgrading from the old full-snapshot sync already
        // uploaded its history: its first upload bounds inventory
        // movements like the pull does.
        if (!(since == null &&
            state.legacyUpgrade &&
            r.collection == SyncCollections.inventoryMovements &&
            r.version.isBefore(firstSyncFloor)))
          r,
      ...relayRecords,
      for (final s in sales) SyncRecord.of(SyncCollections.sales, s),
    ];
    final plan = CloudPushPlanner.plan(
      records: records,
      tombstones: delta.tombstonesByCollection(),
      knownRemoteVersions: state.knownRemote,
      pushedTombstones: state.pushedTombstones,
      isDeferred: SyncService.importedFromPeerRecently,
    );
    return (plan: plan, relayKeys: relayKeys, hasBacklog: hasBacklog);
  }

  /// Writes [writes] (+ settings) in batches of ≤ [_batchLimit]. Completes
  /// when the server acknowledged every batch — offline this waits (the
  /// writes stay queued in the Firestore SDK) while the `_pushing` flag
  /// coalesces further triggers. Each acknowledged batch updates the
  /// bookkeeping immediately, so a partial failure is not re-uploaded.
  Future<void> _commit(
    String shopId,
    CloudSyncState state,
    List<CloudPushWrite> writes,
    ShopAppSettings? settings,
  ) async {
    final deviceId = await _syncService.getDeviceId();
    final shopRef = FirebaseFirestore.instance
        .collection(FirestorePaths.shopsCollection)
        .doc(shopId);
    final chunks = CloudPushPlanner.chunk(writes, _batchLimit);
    if (settings != null &&
        (chunks.isEmpty || chunks.last.length >= _batchLimit)) {
      chunks.add(<CloudPushWrite>[]);
    }

    _pendingUploads = writes.length + (settings == null ? 0 : 1);
    _setStatus(
      _status,
      'Uploading $_pendingUploads change${_pendingUploads == 1 ? '' : 's'}…',
    );
    notifyListeners();

    final commits = <Future<void>>[];
    for (var i = 0; i < chunks.length; i++) {
      final chunk = chunks[i];
      final includeSettings = settings != null && i == chunks.length - 1;
      final batch = FirebaseFirestore.instance.batch();
      for (final w in chunk) {
        final ref = shopRef.collection(w.targetCollection).doc(w.docId);
        final payload = w.isTombstone
            ? CloudEntityMapper.tombstoneDoc(w.docId, deviceId: deviceId)
            : CloudEntityMapper.toDoc(w.record!, deviceId: deviceId);
        batch.set(ref, payload, SetOptions(merge: true));
      }
      if (includeSettings) {
        batch.set(
          shopRef
              .collection(FirestorePaths.settingsSubcollection)
              .doc(ShopAppSettingsService.settingsDocId),
          {
            ...settings.toJson(),
            CloudFieldKeys.cloudUpdatedAt: FieldValue.serverTimestamp(),
          },
          SetOptions(merge: true),
        );
      }
      FreezeWatch.mark('cloud push batch ${chunk.length}');
      commits.add(batch.commit().then((_) async {
        final saleVersions = <String, DateTime>{};
        await SyncService.clearPendingCloudRelay(chunk.map((w) => w.key));
        for (final w in chunk) {
          final record = w.record;
          if (record == null) {
            state.pushedTombstones.add(w.key);
          } else if (record.collection == SyncCollections.sales) {
            saleVersions[record.id] = record.version;
          } else {
            state.rememberRemote(w.key, record.version.millisecondsSinceEpoch);
          }
        }
        if (includeSettings) {
          state.settingsPushedMs = settings.updatedAt.millisecondsSinceEpoch;
        }
        _pendingUploads = math.max(
            0, _pendingUploads - chunk.length - (includeSettings ? 1 : 0));
        await _saleRepo.markSalesBackedUp(saleVersions);
        _schedulePersist(state);
      }));
    }
    await Future.wait(commits);
  }

  /// Owner-only, and only when the stamped settings version is newer than
  /// what we pushed and what the cloud holds. Never invents timestamps.
  Future<ShopAppSettings?> _settingsToPush(CloudSyncState state) async {
    if (!AccountService().current.isOwner) return null;
    final local = await ShopAppSettingsService().snapshotForSync();
    if (local == null) return null;
    final version = local.updatedAt.millisecondsSinceEpoch;
    if (version <= (state.settingsPushedMs ?? 0) ||
        version <= (state.settingsRemoteMs ?? 0)) {
      return null;
    }
    return local;
  }

  void _onPushFailure(Object e, String reason) {
    final code = e is FirebaseException ? e.code : null;
    _lastError =
        code == null ? '$e' : '$code: ${(e as FirebaseException).message}';
    _addAction(
        reason: reason, message: 'Upload failed: $_lastError', success: false);
    if (code == 'permission-denied') {
      _halt('Cloud sync stopped: this account can no longer write the shop '
          'data. Ask the shop owner to check your membership.');
      return;
    }
    _pushFailures++;
    final delay = _backoff(_pushFailures);
    _retryPushTimer?.cancel();
    _retryPushTimer = Timer(delay, () {
      _retryPushTimer = null;
      unawaited(_push('retry'));
    });
    _setStatus(
      CloudSyncStatus.offline,
      code == 'resource-exhausted'
          ? 'Cloud quota reached. Changes are kept on this phone; retrying in '
              '${_formatDelay(delay)}.'
          : 'Upload failed. Changes are kept on this phone; retrying in '
              '${_formatDelay(delay)}.',
    );
  }

  // ======================= PULL =======================

  CollectionReference<Map<String, dynamic>> _collection(
    String shopId,
    String collection,
  ) {
    return FirebaseFirestore.instance
        .collection(FirestorePaths.shopsCollection)
        .doc(shopId)
        .collection(collection);
  }

  /// Idle in the background, every snapshot would still be decoded on the
  /// main thread and imported (saves, stock, reloads) as other phones sell:
  /// processor time Android counts against a background app. So collection
  /// listeners pause, and re-attach from their cursors when ALEX is back:
  /// nothing is missed and no extra documents are read. Pushes go on.
  void _onIdleChanged() {
    if (AppActivity.instance.isIdle) {
      // Not during the first download: its cursors are not saved yet.
      if (!_running || _awaitingServerSnapshot.isNotEmpty) return;
      for (final collection in _listeners.keys.toList()) {
        _pausedListeners.add(collection);
        unawaited(_listeners.remove(collection)?.cancel());
      }
      if (_pausedListeners.isNotEmpty) FreezeWatch.mark('cloud paused');
      return;
    }
    if (_pausedListeners.isEmpty) return;
    final paused = Set<String>.of(_pausedListeners);
    _pausedListeners.clear();
    if (!_running) return;
    final gen = _generation;
    for (final collection in paused) {
      // Its first snapshot comes from the cache: that is not "offline".
      _relistened.add(collection);
      unawaited(_attachCollection(collection, gen));
    }
  }

  Future<void> _attachCollection(String collection, int gen) async {
    final shopId = _shopId;
    final state = _state;
    if (gen != _generation || shopId == null || state == null) return;
    await _listeners.remove(collection)?.cancel();
    if (gen != _generation) return; // Stopped while cancelling.
    if (AppActivity.instance.isIdle && state.cursors[collection] != null) {
      // A retry while idle: attached when ALEX is back.
      _pausedListeners.add(collection);
      return;
    }
    final col = _collection(shopId, collection);

    var cursorMs = state.cursors[collection];
    if (cursorMs == null) {
      // First sync: download in pages, then listen from the newest write.
      try {
        cursorMs = _boundedFirstSync.contains(collection)
            ? await _firstSyncBackfill(collection, col, state, gen)
            : await _firstSyncFull(collection, col, state, gen);
      } catch (e) {
        _onListenerError(collection, e, gen);
        return;
      }
      if (cursorMs == null || gen != _generation) return;
    }

    Query<Map<String, dynamic>> query = col;
    if (cursorMs > 0) {
      query = col.where(
        CloudFieldKeys.cloudUpdatedAt,
        isGreaterThan: Timestamp.fromMillisecondsSinceEpoch(
          cursorMs - _cursorGrace.inMilliseconds,
        ),
      );
    }
    _deadListeners.remove(collection);
    // includeMetadataChanges: we need the cache -> server transition to
    // know the first download finished (no extra reads are charged).
    _listeners[collection] =
        query.snapshots(includeMetadataChanges: true).listen(
              (snap) => _enqueue(() => _handleSnapshot(collection, snap, gen)),
              onError: (Object e) => _onListenerError(collection, e, gen),
            );
  }

  /// First sync of a bounded collection: remember the newest server write,
  /// pull only the recent window (and unpaid sales), then listen from the
  /// newest write onwards. Returns the cursor, or null when stopped.
  Future<int?> _firstSyncBackfill(
    String collection,
    CollectionReference<Map<String, dynamic>> col,
    CloudSyncState state,
    int gen,
  ) async {
    const server = GetOptions(source: Source.server);
    final latest = await col
        .orderBy(CloudFieldKeys.cloudUpdatedAt, descending: true)
        .limit(1)
        .get(server);
    if (gen != _generation) return null;
    if (latest.docs.isEmpty) return 0; // Empty collection: listen to all.
    final latestMs =
        CloudEntityMapper.cloudUpdatedAtMs(latest.docs.first.data()) ?? 0;

    final days = await LocalRetentionService.instance.localWindowDays();
    final floor = DateTime.now()
        .subtract(Duration(days: math.max(days, firstSyncWindow.inDays)))
        .toIso8601String();
    var loaded = await _importPaged(
      collection,
      col.where('createdAt', isGreaterThanOrEqualTo: floor),
      'createdAt',
      state,
      gen,
    );
    if (loaded == null) return null;
    if (collection == SyncCollections.sales) {
      final unpaid = await _importPaged(
        collection,
        col.where(CloudFieldKeys.amountDue, isGreaterThan: 0),
        CloudFieldKeys.amountDue,
        state,
        gen,
      );
      if (unpaid == null) return null;
      loaded += unpaid;
    }
    if (latestMs > (state.cursors[collection] ?? 0)) {
      state.cursors[collection] = latestMs;
      _schedulePersist(state);
    }
    _addLog('First sync: loaded $loaded recent $collection.');
    return latestMs;
  }

  /// First sync of a collection kept whole (products, customers...):
  /// remember the newest server write, download every doc in pages, then
  /// listen from that write onwards. It used to listen to the whole
  /// collection at once, and the first snapshot (every doc) was serialized
  /// on Android's main thread, decoded and imported on the UI isolate, which
  /// shares that thread: a shop with a big catalog froze on a fresh install
  /// ("ALEX isn't responding" over an empty product list). Returns the
  /// cursor (0: no doc carries a server time yet, listen to all), or null
  /// when stopped.
  Future<int?> _firstSyncFull(
    String collection,
    CollectionReference<Map<String, dynamic>> col,
    CloudSyncState state,
    int gen,
  ) async {
    const server = GetOptions(source: Source.server);
    final latest = await col
        .orderBy(CloudFieldKeys.cloudUpdatedAt, descending: true)
        .limit(1)
        .get(server);
    if (gen != _generation) return null;
    if (latest.docs.isEmpty) return 0;
    final latestMs =
        CloudEntityMapper.cloudUpdatedAtMs(latest.docs.first.data()) ?? 0;
    final loaded =
        await _importPaged(collection, col, FieldPath.documentId, state, gen);
    if (loaded == null) return null;
    if (latestMs > (state.cursors[collection] ?? 0)) {
      state.cursors[collection] = latestMs;
      _schedulePersist(state);
    }
    _addLog('First sync: loaded $loaded $collection.');
    return latestMs;
  }

  /// Docs per page of a first-sync download.
  @visibleForTesting
  static const int firstSyncPageSize = 50;

  /// Pause between first-sync pages and between import slices, so a big
  /// download never holds the main thread for long (1.0.24: 1.0.23's pages
  /// of 200 with 50 ms pauses still froze a phone).
  static const Duration _slicePause = Duration(milliseconds: 300);

  /// Downloads [query] from the server in pages of [firstSyncPageSize]
  /// ordered by [orderBy] (a field the query filters on, or
  /// [FieldPath.documentId]), importing each page before reading the next
  /// and pausing between pages so the phone keeps drawing and answering
  /// touches. Returns the number of docs read, or null when stopped.
  /// Throws when a page cannot be imported.
  Future<int?> _importPaged(
    String collection,
    Query<Map<String, dynamic>> query,
    Object orderBy,
    CloudSyncState state,
    int gen,
  ) async {
    const server = GetOptions(source: Source.server);
    var count = 0;
    DocumentSnapshot<Map<String, dynamic>>? last;
    while (true) {
      var pageQuery = query.orderBy(orderBy).limit(firstSyncPageSize);
      if (last != null) pageQuery = pageQuery.startAfterDocument(last);
      final page = await pageQuery.get(server);
      FreezeWatch.mark('cloud page $collection ${page.docs.length}');
      if (gen != _generation) return null;
      if (page.docs.isNotEmpty) {
        final imported =
            await _enqueue(() => _importDocs(collection, page.docs, state));
        if (gen != _generation) return null;
        if (imported != true) {
          throw StateError('Local import of $collection failed.');
        }
        count += page.docs.length;
        last = page.docs.last;
      }
      if (page.docs.length < firstSyncPageSize) return count;
      await Future<void>.delayed(_slicePause);
      if (gen != _generation) return null;
    }
  }

  void _attachSettings(int gen) {
    final shopId = _shopId;
    if (gen != _generation || shopId == null) return;
    unawaited(_settingsListener?.cancel());
    _deadListeners.remove(_settingsTarget);
    _settingsListener = FirebaseFirestore.instance
        .collection(FirestorePaths.shopsCollection)
        .doc(shopId)
        .collection(FirestorePaths.settingsSubcollection)
        .doc(ShopAppSettingsService.settingsDocId)
        .snapshots(includeMetadataChanges: true)
        .listen(
          (snap) => _enqueue(() => _handleSettingsSnapshot(snap, gen)),
          onError: (Object e) => _onListenerError(_settingsTarget, e, gen),
        );
  }

  /// Runs snapshot handlers one at a time, in arrival order.
  Future<T?> _enqueue<T>(Future<T> Function() task) {
    final result = _snapshotQueue.then((_) => task());
    _snapshotQueue = result.then<void>((_) {}, onError: (Object e) {
      _addLog('Snapshot handling failed: $e');
    });
    return result.then<T?>((v) => v, onError: (_) => null);
  }

  Future<void> _handleSnapshot(
    String collection,
    QuerySnapshot<Map<String, dynamic>> snap,
    int gen,
  ) async {
    final state = _state;
    if (gen != _generation || state == null) return;
    final docs = <DocumentSnapshot<Map<String, dynamic>>>[
      for (final change in snap.docChanges)
        // Skip removals and our own not-yet-acknowledged local writes.
        if (change.type != DocumentChangeType.removed &&
            !change.doc.metadata.hasPendingWrites)
          change.doc,
    ];
    final fromCache = snap.metadata.isFromCache;
    FreezeWatch.mark('cloud snapshot $collection ${snap.docs.length} '
        'changes ${docs.length}${fromCache ? ' cache' : ''}');
    // Only a server snapshot proves nothing older is missing: a cache
    // snapshot may lack other devices' writes, and a cursor advanced past
    // them would skip them on every later start.
    final serverCursorMs = fromCache ? null : _newestServerWrite(snap);
    // A long catch-up (phone offline for days) is imported in small slices
    // with pauses; the cursor moves only with the last slice.
    var ok = true;
    for (var i = 0; ok && i < docs.length; i += firstSyncPageSize) {
      if (i > 0) {
        await Future<void>.delayed(_slicePause);
        if (gen != _generation) return;
      }
      final end = math.min(i + firstSyncPageSize, docs.length);
      ok = await _importDocs(
        collection,
        docs.sublist(i, end),
        state,
        serverCursorMs: end == docs.length ? serverCursorMs : null,
      );
    }
    if (ok && docs.isEmpty) {
      ok = await _importDocs(collection, docs, state,
          serverCursorMs: serverCursorMs);
    }
    if (gen != _generation) return;
    if (!ok) {
      // Cursor not advanced: re-attach so the listener re-reads from it.
      _onListenerError(
          collection, StateError('Local import of $collection failed.'), gen);
      return;
    }
    _onServerData(collection, fromCache);
    if (!fromCache && snap.docs.length > relistenAfterDocs) {
      _relisten(collection, gen);
    }
  }

  /// Re-attaches [collection]'s listener from its (now advanced) cursor,
  /// once at a time. See [relistenAfterDocs].
  void _relisten(String collection, int gen) {
    if (!_relistening.add(collection)) return;
    unawaited(Future<void>(() async {
      try {
        if (gen != _generation || !_listeners.containsKey(collection)) return;
        _relistened.add(collection);
        await _attachCollection(collection, gen);
      } catch (e) {
        _relistened.remove(collection);
        _onListenerError(collection, e, gen);
      } finally {
        _relistening.remove(collection);
      }
    }));
  }

  /// Newest `cloudUpdatedAt` among the acknowledged docs of a server
  /// snapshot (the whole result set: unchanged docs were imported earlier).
  static int _newestServerWrite(QuerySnapshot<Map<String, dynamic>> snap) {
    var newest = 0;
    for (final doc in snap.docs) {
      if (doc.metadata.hasPendingWrites) continue;
      final ts = CloudEntityMapper.cloudUpdatedAtMs(doc.data()) ?? 0;
      if (ts > newest) newest = ts;
    }
    return newest;
  }

  Future<void> _handleSettingsSnapshot(
    DocumentSnapshot<Map<String, dynamic>> snap,
    int gen,
  ) async {
    final state = _state;
    if (gen != _generation || state == null) return;
    final data = snap.data();
    if (data != null && !snap.metadata.hasPendingWrites) {
      final incoming = ShopAppSettings.fromJson(data);
      final version = incoming.updatedAt.millisecondsSinceEpoch;
      if (version > (state.settingsRemoteMs ?? 0)) {
        state.settingsRemoteMs = version;
        _schedulePersist(state);
      }
      final merged = await SyncService.runExclusive(
        () => ShopAppSettingsService().mergeIncoming(incoming),
      );
      if (merged) {
        SyncEventBus.instance.emit(
          reason: 'cloud_app_settings',
          collections: const {SyncEvent.settings},
        );
        _addAction(
          reason: 'pull_settings',
          message: 'Updated shop settings from the owner.',
          success: true,
        );
      }
    }
    if (gen == _generation) {
      _onServerData(_settingsTarget, snap.metadata.isFromCache);
    }
  }

  void _onServerData(String target, bool fromCache) {
    // A re-attached listener starts from the cache: nothing went offline.
    if (_relistened.remove(target) && fromCache) return;
    if (fromCache) {
      if (_status == CloudSyncStatus.online &&
          _awaitingServerSnapshot.isEmpty &&
          _pendingUploads == 0) {
        _setStatus(
          CloudSyncStatus.offline,
          'Offline. Changes are saved on this phone and upload when the '
          'connection returns.',
        );
        notifyListeners();
      }
      return;
    }
    _listenerFailures = 0;
    final state = _state;
    if (state != null) {
      state.lastSyncAtMs = DateTime.now().millisecondsSinceEpoch;
      _schedulePersist(state);
    }
    final wasAwaiting = _awaitingServerSnapshot.remove(target);
    if (wasAwaiting && _awaitingServerSnapshot.isEmpty) {
      _addLog('Shop data downloaded.');
      if (_pendingPush) unawaited(_push('initial_pull_done'));
    }
    if (_awaitingServerSnapshot.isEmpty &&
        (_status != CloudSyncStatus.online || wasAwaiting)) {
      _lastError = null;
      _setStatus(CloudSyncStatus.online, 'Up to date.');
    }
    notifyListeners();
  }

  /// Imports [docs] of [collection] and records their versions as known
  /// remote (echo suppression). Advances the cursor to [serverCursorMs]
  /// (server snapshots only). Returns false when the local import failed
  /// (cursor left untouched).
  Future<bool> _importDocs(
    String collection,
    List<DocumentSnapshot<Map<String, dynamic>>> docs,
    CloudSyncState state, {
    int? serverCursorMs,
  }) async {
    final builder = SyncDataBuilder();
    final remoteVersions = <String, int>{};
    final tombstoneKeys = <String>[];
    for (final doc in docs) {
      final data = doc.data();
      if (data == null) continue;
      if (CloudEntityMapper.isDeleted(data)) {
        builder.addTombstone(collection, doc.id);
        tombstoneKeys.add(SyncCollections.key(collection, doc.id));
        continue;
      }
      final record = CloudEntityMapper.recordFromDoc(collection, data);
      if (record == null) continue;
      builder.add(record);
      if (collection != SyncCollections.sales) {
        remoteVersions[record.key] = record.version.millisecondsSinceEpoch;
      }
    }

    if (!builder.isEmpty) {
      final result = await _syncService.importData(
        builder.build(deviceId: 'cloud'),
        origin: ImportOrigin.cloud,
      );
      if (!result.success) {
        _addLog('Import of $collection failed: ${result.message}');
        return false;
      }
      if (result.totalImported > 0) {
        _addAction(
          reason: 'pull_$collection',
          message: 'Merged ${result.totalImported} $collection change'
              '${result.totalImported == 1 ? '' : 's'}.',
          success: true,
        );
      }
    }
    remoteVersions.forEach(state.rememberRemote);
    state.pushedTombstones.addAll(tombstoneKeys);
    final cursor = serverCursorMs;
    final cursorMoved =
        cursor != null && cursor > (state.cursors[collection] ?? 0);
    if (cursorMoved) state.cursors[collection] = cursor;
    if (cursorMoved || remoteVersions.isNotEmpty || tombstoneKeys.isNotEmpty) {
      _schedulePersist(state);
    }
    return true;
  }

  void _onListenerError(String target, Object e, int gen) {
    if (gen != _generation || !_running) return;
    final code = e is FirebaseException ? e.code : null;
    _addLog('Listener error ($target): ${code ?? e}');
    if (code == 'permission-denied') {
      _halt('Cloud sync stopped: this account can no longer read the shop '
          'data. Ask the shop owner to check your membership.');
      return;
    }
    // A listener that errored is dead: drop it and re-attach with backoff.
    if (target == _settingsTarget) {
      unawaited(_settingsListener?.cancel());
      _settingsListener = null;
    } else {
      unawaited(_listeners.remove(target)?.cancel());
    }
    _deadListeners.add(target);
    _listenerFailures++;
    final delay = _backoff(_listenerFailures);
    _reattachTimer ??= Timer(delay, _reattachDead);
    _lastError =
        code == null ? '$e' : '$code: ${(e as FirebaseException).message}';
    _setStatus(
      CloudSyncStatus.offline,
      code == 'resource-exhausted'
          ? 'Cloud quota reached. Retrying in ${_formatDelay(delay)}.'
          : 'Connection problem. Retrying in ${_formatDelay(delay)}.',
    );
    notifyListeners();
  }

  void _reattachDead() {
    _reattachTimer = null;
    if (!_running || _blockedByShopMismatch) return;
    final gen = _generation;
    final dead = Set<String>.of(_deadListeners);
    _deadListeners.clear();
    for (final target in dead) {
      if (target == _settingsTarget) {
        _attachSettings(gen);
      } else {
        unawaited(_attachCollection(target, gen));
      }
    }
  }

  // ======================= STATE / HELPERS =======================

  Duration _backoff(int failures) {
    final exp = math.min(failures - 1, 10);
    final ms = _baseBackoff.inMilliseconds * math.pow(2, exp).toInt();
    return Duration(milliseconds: math.min(ms, _maxBackoff.inMilliseconds));
  }

  String _formatDelay(Duration d) =>
      d.inMinutes >= 1 ? '${d.inMinutes} min' : '${d.inSeconds} s';

  void _schedulePersist(CloudSyncState state) {
    _persistTimer?.cancel();
    _persistTimer = Timer(_persistDelay, () {
      _persistTimer = null;
      unawaited(_saveState(state));
    });
  }

  Future<void> _saveState(CloudSyncState state) async {
    try {
      await state.save();
    } catch (e) {
      _addLog('Saving sync state failed: $e');
    }
  }

  /// Whether the old full-snapshot sync ever ran on this phone.
  Future<bool> _hasLegacyPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getKeys().any((k) => k.startsWith(_legacyCursorPrefix));
    } catch (_) {
      return false;
    }
  }

  /// Drops cursors written by the old full-snapshot sync (not shop-scoped).
  Future<void> _removeLegacyPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith(_legacyCursorPrefix)) {
          await prefs.remove(key);
        }
      }
    } catch (_) {}
  }

  void _setStatus(CloudSyncStatus next, String detail) {
    _status = next;
    _statusDetail = detail;
  }

  void _addLog(String message) {
    final stamp = DateTime.now().toIso8601String();
    _logs.insert(0, '[$stamp] $message');
    if (_logs.length > _maxLogEntries) {
      _logs.removeRange(_maxLogEntries, _logs.length);
    }
    if (kDebugMode) {
      debugPrint('CloudSync: $message');
    }
  }

  void _addAction({
    required String reason,
    required String message,
    required bool success,
  }) {
    _actions.insert(
      0,
      CloudSyncAction(reason: reason, message: message, success: success),
    );
    if (_actions.length > _maxActions) {
      _actions.removeRange(_maxActions, _actions.length);
    }
    _addLog('[$reason] $message');
  }
}
