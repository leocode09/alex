import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../helpers/license_gate.dart';
import '../models/account_state.dart';
import '../models/license_policy.dart';
import '../models/sync_data.dart';
import 'admin/install_id_service.dart';
import 'app_activity.dart';
import 'bluetooth_sync_service.dart';
import 'cloud/account_service.dart';
import 'cloud/cloud_sync_service.dart';
import 'cloud/shop_lan_key_service.dart';
import 'identity_label.dart';
import 'lan_known_peers.dart';
import 'peer_import_batcher.dart';
import 'shop_peer_gate.dart';
import 'sync_frame_codec.dart';
import 'sync_message_utils.dart';
import 'sync_service.dart';
import 'diag/freeze_watch.dart';

/// Status codes reported by [LanSyncService.status]. Gate denials use the
/// codes from [ShopPeerGate].
class LanSyncStatus {
  const LanSyncStatus._();

  static const String stopped = 'stopped';
  static const String starting = 'starting';
  static const String running = 'running';
  static const String paused = 'paused';
  static const String disabledByAdmin = 'disabled_by_admin';
  static const String lanKeyMissing = 'lan_key_missing';
  static const String shopMismatch = 'shop_mismatch';
  static const String error = 'error';

  static const String lanKeyMissingMessage =
      "Connect to the internet once so this phone can get the shop's LAN key.";
  static const String shopMismatchMessage =
      'This phone has data from another shop. Open Cloud Sync to clear it.';
}

/// What the LAN service may do right now: share with peers of [shopId]
/// that prove they hold [key], or stay off with [statusCode] / [message].
@immutable
class LanAccess {
  const LanAccess.allow({required String this.shopId, required String this.key})
      : statusCode = null,
        message = null;

  const LanAccess.deny({
    required String this.statusCode,
    required String this.message,
  })  : shopId = null,
        key = null;

  final String? shopId;
  final String? key;
  final String? statusCode;
  final String? message;

  bool get isAllowed => shopId != null && key != null;
}

typedef LanAccessResolver = Future<LanAccess> Function(AccountState? account);

/// Shop-scoped peer sync over the local Wi-Fi / hotspot.
///
/// * Discovery: UDP broadcasts carry `ShopLanKeyService.tagFor(key)` — never
///   the shop id — so only devices holding the same shop key notice each
///   other.
/// * Handshake: each side sends a random nonce in `lan_hello`; the other
///   answers `lan_proof` = `proofFor(key, nonce, ownDeviceId)`. A peer is
///   connected only after its proof verifies; nothing else is read from or
///   sent to an unverified socket.
/// * Session: every frame after the handshake is sealed with per-direction
///   keys derived from the shop key, both nonces and both device ids, with
///   a counter nonce ([LanFrameCipher]). A tampered, replayed or reordered
///   frame drops the connection, and a device relaying the handshake
///   without the key only ever forwards ciphertext.
/// * Data: deltas (`exportChangedSince`) for ordinary triggers; the whole
///   history (`exportAllData`) when a peer connects, on "Sync now" and on
///   the first send, so a new, replaced, wiped or long-away phone gets
///   every sale back; and every [_fullSnapshotInterval] a bounded safety-net
///   snapshot (`exportPeerSnapshot`: sales in the retention window plus
///   unpaid / not-yet-backed-up ones) for peers that stayed connected.
///   Large snapshots are split into several messages by [SyncFrameCodec].
///
/// Only `SyncCoordinator` calls [start] / [stop]. [triggerSync] never starts
/// the service; it is a cheap no-op while stopped.
class LanSyncService extends ChangeNotifier {
  LanSyncService._internal()
      : _listenPort = tcpPort,
        _discoveryListenPort = discoveryPort,
        _accessResolver = resolveAccess,
        _deviceIdSource = InstallIdService.ensure,
        _rememberPeers = true;

  /// An independent instance for tests: injected access (shop + key) and
  /// device id, its own TCP port (0 = any free port, see [listenPort]), and
  /// UDP discovery off unless [discoveryPort] is given, and remembered
  /// peers ([LanKnownPeersStore]) off unless [rememberPeers].
  @visibleForTesting
  LanSyncService.forTesting({
    required LanAccessResolver access,
    required Future<String> Function() deviceId,
    int listenPort = tcpPort,
    int? discoveryPort,
    bool rememberPeers = false,
  })  : _listenPort = listenPort,
        _discoveryListenPort = discoveryPort,
        _accessResolver = access,
        _deviceIdSource = deviceId,
        _rememberPeers = rememberPeers;

  static final LanSyncService _instance = LanSyncService._internal();

  factory LanSyncService() => _instance;

  static const int discoveryPort = 42111;
  static const int tcpPort = 42112;

  /// v5: frames after the handshake are encrypted + authenticated.
  static const int protocolVersion = 5;
  static const Duration announceInterval = Duration(seconds: 2);
  static const Duration peerTimeout = Duration(seconds: 25);
  static const int _maxPayloadBytes = SyncMessageUtils.maxFramePayloadBytes;
  static const int _maxSyncPayloadBytes =
      SyncMessageUtils.maxAssembledPayloadBytes;
  // Frames longer than this are parsed in a background isolate; parsing a
  // multi-megabyte sync payload on the UI isolate freezes the app. Chunk
  // envelopes are exempt (see _looksLikeChunkFrame) — they are bounded to a
  // few hundred KB and decoding them inline is cheaper than an isolate spawn
  // per chunk.
  static const int _inlineParseMaxChars = 32 * 1024;
  // An unverified socket may not send more than this before its proof.
  static const int _maxHandshakeBytes = 16 * 1024;
  // Sealed frames up to this size (~36 KB of plaintext: pings, deltas) are
  // sealed / opened inline; larger ones in a background isolate.
  static const int _inlineCryptoMaxChars = 48 * 1024;
  static const int _inlineCryptoMaxBytes = 36 * 1024;
  // Bounds one background open: up to this many frames / chars per isolate.
  static const int _openBatchMaxFrames = 16;
  static const int _openBatchMaxChars = 6 * 1024 * 1024;
  // Base64 of the largest plaintext frame plus its MAC and counter.
  static const int _maxSealedLineChars = (_maxPayloadBytes + 64) * 4 ~/ 3 + 32;
  // Deltas are sent for ordinary updates; a full snapshot goes out on connect
  // and at least this often as a safety net (it also covers records relayed
  // from peers we cannot reach directly, whose timestamps predate the delta
  // window).
  static const Duration _fullSnapshotInterval = Duration(minutes: 5);
  // Delta windows start this much before the last successful send so records
  // written while a send was in flight are never skipped. Duplicates are
  // harmless: imports merge by id.
  static const Duration _deltaGrace = Duration(seconds: 10);
  static const Duration _healthCheckInterval = Duration(seconds: 10);
  static const Duration _handshakeTimeout = Duration(seconds: 6);
  static const Duration _connectionIdleTimeout = Duration(seconds: 35);
  static const Duration _pingInterval = Duration(seconds: 12);
  static const Duration _dialTimeout = Duration(seconds: 3);
  // The higher device id waits this long before dialing a newly seen peer,
  // so usually only one side dials (the other still dials when hotspot
  // reachability is one-way).
  static const Duration _dialYield = Duration(seconds: 3);
  static const Duration _reconnectDelay = Duration(seconds: 2);
  static const int _maxDialBackoffSeconds = 60;
  static const int _maxDialFailures = 8;
  static const int _maxSyncRetryAttempts = 5;
  static const Duration _syncDebounce = Duration(milliseconds: 800);
  static const Duration _minSyncInterval = Duration(seconds: 3);

  static const MethodChannel _lanChannel = MethodChannel('alex/lan');

  /// TCP listen port; when constructed with 0 it becomes the port the OS
  /// assigned on the first bind.
  int _listenPort;
  final int? _discoveryListenPort;
  final LanAccessResolver _accessResolver;
  final Future<String> Function() _deviceIdSource;

  /// Persist verified peers and redial them on start (see [_seedKnownPeers]).
  final bool _rememberPeers;
  final LanKnownPeersStore _knownPeersStore = const LanKnownPeersStore();
  Future<void> _knownPeersWrites = Future.value();
  String? _shopId;

  final SyncService _syncService = SyncService();
  int _healthChecks = 0;
  final RecentMessageCache _messageCache =
      RecentMessageCache(ttl: const Duration(minutes: 3));
  final SyncChunkAssembler _chunkAssembler = SyncChunkAssembler();
  Future<void> _inboundComputeQueue = Future.value();
  Future<void> _importQueue = Future.value();

  // Lifecycle. Every start/stop bumps [_generation]; async work captures
  // the generation it began in and drops its result when it changed, so a
  // stop() during start() wins and stale timers never act.
  int _generation = 0;
  Future<void>? _startFuture;
  bool _running = false;
  RawDatagramSocket? _discoverySocket;
  ServerSocket? _server;
  bool _multicastLockHeld = false;
  Timer? _announceTimer;
  Timer? _healthTimer;
  Timer? _retryTimer;
  Timer? _syncDebounceTimer;
  Timer? _discoveryRestartTimer;
  Timer? _serverRestartTimer;

  // Shop credentials for the current run.
  String? _key;
  String? _tag;
  int _lastSentSettingsMs = 0;

  // Peers.
  final Map<String, LanPeer> _peers = <String, LanPeer>{};
  final Map<String, LanPeer> _reconnectTargets = <String, LanPeer>{};
  final Map<String, _DialState> _dialStates = <String, _DialState>{};
  final Set<String> _pendingDials = <String>{};
  final Map<String, _LanConnection> _connections = <String, _LanConnection>{};
  final Set<_LanConnection> _handshaking = <_LanConnection>{};

  final StreamController<LanConnectionEvent> _connectionEventController =
      StreamController<LanConnectionEvent>.broadcast();

  String _status = LanSyncStatus.stopped;
  String? _statusMessage;
  String? _lastError;

  final List<String> _logs = [];
  final List<LanSyncAction> _actions = [];
  List<String> _localAddresses = [];

  // Outbound sync bookkeeping.
  bool _pendingSync = false;
  int _syncRequestSeq = 0;
  DateTime? _lastSyncAt;
  bool _sending = false;
  int _retryAttempts = 0;
  // Delta-sync bookkeeping: when the last successful send's export began
  // (any kind / full), and the tombstone total it carried so deletions still
  // trigger a delta even when no records changed.
  DateTime? _lastSentAt;
  DateTime? _lastFullSentAt;
  int _lastSentTombstoneCount = -1;
  // A connected peer or "Sync now" asks for the whole history. Counted, not
  // a flag, so a request made while a send is in flight is not cleared by
  // that send finishing.
  int _fullHistoryRequestSeq = 0;
  int _fullHistorySentSeq = 0;

  String? _deviceId;
  String? _deviceName;
  StreamSubscription<String>? _identitySubscription;

  bool get isRunning => _running;
  bool get isStarting => _startFuture != null;
  bool get isConnected => _connections.isNotEmpty;
  String get status => _status;

  /// Human-readable explanation of [status] (why sharing is off, etc.).
  String? get statusMessage => _statusMessage;
  String? get lastError => _lastError;
  String get deviceName =>
      (_deviceName != null && _deviceName!.trim().isNotEmpty)
          ? _deviceName!.trim()
          : 'Device';
  String get deviceId => (_deviceId != null && _deviceId!.trim().isNotEmpty)
      ? _deviceId!
      : 'unknown_device';
  int get listenPort => _listenPort;
  List<String> get localAddresses => List.unmodifiable(_localAddresses);
  List<String> get logs => List.unmodifiable(_logs);
  List<LanSyncAction> get actions => List.unmodifiable(_actions);
  List<LanPeer> get peers =>
      List.unmodifiable(_peers.values.toList()..sort(_peerSort));
  Set<String> get connectedPeerIds => Set.unmodifiable(_connections.keys);
  List<String> get connectedPeers =>
      _connections.values.map((connection) => connection.displayName).toList();

  /// Connected peer id -> display name.
  Map<String, String> get connectedPeerNames => {
        for (final entry in _connections.entries)
          entry.key: entry.value.displayName,
      };

  Stream<LanConnectionEvent> get connectionEvents =>
      _connectionEventController.stream;

  /// Public tag of the shop key this run uses (null while stopped), so the
  /// coordinator can restart sharing when the cached key changed.
  String? get activeKeyTag => _running ? _tag : null;

  /// Default access rule: license → [ShopPeerGate] → local data belongs to
  /// the shop ([SyncService.checkLocalDataShop], the rule cloud sync uses
  /// too) → the shop's derived LAN key. Local only (never touches the network).
  static Future<LanAccess> resolveAccess(AccountState? account) async {
    if (!LicenseGate.isAllowed(FeatureKey.lanSync)) {
      return const LanAccess.deny(
        statusCode: LanSyncStatus.disabledByAdmin,
        message: 'LAN sharing is turned off by the administrator.',
      );
    }
    final gate = ShopPeerGate.evaluate(account ?? AccountService().current);
    if (!gate.isAllowed) {
      return LanAccess.deny(
        statusCode: gate.statusCode!,
        message: gate.message!,
      );
    }
    // Never share (or accept) one shop's data with another shop's phones.
    // Adopts unowned local data for this shop (pending staff included).
    final check = await SyncService().checkLocalDataShop(gate.shopId!);
    if (check == ShopDataCheck.mismatch) {
      return const LanAccess.deny(
        statusCode: LanSyncStatus.shopMismatch,
        message: LanSyncStatus.shopMismatchMessage,
      );
    }
    return LanAccess.allow(
      shopId: gate.shopId!,
      key: ShopLanKeyService.keyForShop(gate.shopId!),
    );
  }

  /// Loads the device id and display name. Local only.
  Future<void> initialize() async {
    await _ensureDeviceInfo();
    notifyListeners();
  }

  /// Starts discovery + the TCP listener when [resolveAccess] (or the
  /// injected resolver) allows it; otherwise records the deny status.
  /// Concurrent calls share one in-flight start.
  Future<void> start({AccountState? account}) {
    if (kIsWeb || _running) return Future.value();
    final inFlight = _startFuture;
    if (inFlight != null) return inFlight;
    late final Future<void> future;
    future = _doStart(++_generation, account).whenComplete(() {
      if (identical(_startFuture, future)) _startFuture = null;
    });
    _startFuture = future;
    return future;
  }

  Future<void> _doStart(int gen, AccountState? account) async {
    _status = LanSyncStatus.starting;
    _statusMessage = null;
    notifyListeners();

    LanAccess access;
    try {
      access = await _accessResolver(account);
    } catch (e) {
      access = LanAccess.deny(
        statusCode: LanSyncStatus.error,
        message: 'Could not check LAN access: $e',
      );
    }
    if (gen != _generation) return;
    if (!access.isAllowed) {
      _status = access.statusCode!;
      _statusMessage = access.message;
      notifyListeners();
      return;
    }

    await _ensureDeviceInfo();
    if (gen != _generation) return;
    _key = access.key;
    _shopId = access.shopId;
    _tag = ShopLanKeyService.tagFor(access.key!);

    try {
      final server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        _listenPort,
        shared: true,
      );
      if (gen != _generation) {
        await server.close();
        return;
      }
      _listenPort = server.port;
      _attachServer(server, gen);

      final discoveryPort = _discoveryListenPort;
      if (discoveryPort != null) {
        final socket = await _openDiscoverySocket(discoveryPort);
        if (gen != _generation) {
          socket.close();
          return;
        }
        _attachDiscovery(socket, gen);
        await _acquireMulticastLock();
        if (gen != _generation) return;
      }

      _running = true;
      _status = LanSyncStatus.running;
      _statusMessage = null;
      _lastError = null;
      _retryAttempts = 0;
      if (discoveryPort != null) {
        var ticks = 0;
        _announceTimer = Timer.periodic(announceInterval, (_) {
          // Idle in the background: every 10 s, still well within the
          // peers' [peerTimeout].
          if (AppActivity.instance.isIdle && ticks++ % 5 != 0) return;
          if (gen == _generation) _sendLanAnnounce();
        });
      }
      _healthTimer = Timer.periodic(_healthCheckInterval, (_) {
        if (gen == _generation) _runConnectionHealthCheck();
      });
      _addLog('LAN sharing on (TCP $_listenPort).');
      notifyListeners();
      await refreshLocalAddresses();
      if (gen != _generation) return;
      await _seedKnownPeers(gen);
      if (gen == _generation) _sendLanAnnounce();
    } catch (e) {
      if (gen != _generation) return;
      _addLog('LAN start failed: $e');
      await _teardown();
      _status = LanSyncStatus.error;
      _statusMessage = null;
      _lastError = 'Could not start LAN sharing: $e';
      notifyListeners();
    }
  }

  /// Stops everything (sockets, timers, peers). [status] / [message] say
  /// why, e.g. `paused` when the user turned sharing off.
  Future<void> stop({
    String status = LanSyncStatus.stopped,
    String? message,
  }) async {
    _generation++;
    _startFuture = null;
    final wasRunning = _running;
    _running = false;
    _status = status;
    _statusMessage = message;
    await _teardown();
    if (wasRunning) _addLog('LAN sharing off.');
    notifyListeners();
  }

  Future<void> _teardown() async {
    // Detach everything synchronously first so a start() that begins while
    // the closes below are awaited never sees stale state.
    for (final timer in [
      _announceTimer,
      _healthTimer,
      _retryTimer,
      _syncDebounceTimer,
      _discoveryRestartTimer,
      _serverRestartTimer,
    ]) {
      timer?.cancel();
    }
    _announceTimer = null;
    _healthTimer = null;
    _retryTimer = null;
    _syncDebounceTimer = null;
    _discoveryRestartTimer = null;
    _serverRestartTimer = null;

    final server = _server;
    _server = null;
    final discovery = _discoverySocket;
    _discoverySocket = null;
    final connections = <_LanConnection>{
      ..._connections.values,
      ..._handshaking,
    };
    _connections.clear();
    _handshaking.clear();
    _pendingDials.clear();
    _dialStates.clear();
    _peers.clear();
    _reconnectTargets.clear();

    _pendingSync = false;
    _syncRequestSeq = 0;
    _lastSyncAt = null;
    _sending = false;
    _retryAttempts = 0;
    _lastSentAt = null;
    _lastFullSentAt = null;
    _lastSentTombstoneCount = -1;
    _lastSentSettingsMs = 0;
    _fullHistorySentSeq = _fullHistoryRequestSeq;
    _messageCache.clear();
    _chunkAssembler.clear();
    _key = null;
    _tag = null;
    _shopId = null;
    final releaseLock = _multicastLockHeld;
    _multicastLockHeld = false;

    discovery?.close();
    for (final connection in connections) {
      connection.handshakeTimer?.cancel();
      await connection.close();
    }
    if (server != null) {
      try {
        await server.close();
      } catch (_) {
        // Best-effort close.
      }
    }
    if (releaseLock) await _releaseMulticastLock();
  }

  /// Re-announces and redials known peers (network may have changed while
  /// the app was in the background).
  Future<void> onNetworkResume() async {
    if (!_running) return;
    final gen = _generation;
    await refreshLocalAddresses();
    if (gen != _generation) return;
    _redialNow();
  }

  /// Announces now and dials every remembered peer without waiting out its
  /// backoff (app resumed, or this phone's Wi-Fi address changed).
  void _redialNow() {
    _sendLanAnnounce();
    final now = DateTime.now();
    for (final peer in _reconnectTargets.values.toList()) {
      final state = _dialStates[peer.id];
      if (state != null) {
        state.notBefore = now;
        state.failures = 0;
      }
      _maybeConnectToLanPeer(peer);
    }
  }

  /// This phone's IPv4 addresses changed while sharing (joined another
  /// Wi-Fi, hotspot restarted): drop sockets bound to an address it no
  /// longer has, which would otherwise sit idle until the idle timeout,
  /// and reconnect to known peers straight away.
  void _onLocalAddressesChanged() {
    if (!_running || _localAddresses.isEmpty) return;
    _addLog('Network changed. Reconnecting to shop devices.');
    final current = _localAddresses.toSet();
    for (final connection in _connections.values.toList()) {
      InternetAddress local;
      try {
        local = connection.socket.address;
      } catch (_) {
        continue;
      }
      if (local.isLoopback || current.contains(local.address)) continue;
      _removeLanConnection(connection, error: 'Network changed.');
    }
    _redialNow();
  }

  /// Re-reads this phone's IPv4 addresses. Returns true when they changed.
  Future<bool> refreshLocalAddresses() async {
    if (kIsWeb) return false;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final addresses = <String>{};
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          if (!address.isLoopback) addresses.add(address.address);
        }
      }
      final next = addresses.toList()..sort();
      if (!listEquals(next, _localAddresses)) {
        _localAddresses = next;
        notifyListeners();
        return true;
      }
    } catch (e) {
      _addLog('Failed to read IPs: $e');
    }
    return false;
  }

  /// Puts the peers this phone last connected to (for this shop) on the
  /// reconnect list and dials them now, so sharing comes back right after a
  /// restart even where broadcasts never arrive. Each is kept until
  /// [_maxDialFailures] failed dials, like a dropped connection.
  Future<void> _seedKnownPeers(int gen) async {
    final shopId = _shopId;
    if (!_rememberPeers || shopId == null) return;
    List<LanKnownPeer> known;
    try {
      known = await _knownPeersStore.load(shopId);
    } catch (e) {
      _addLog('Could not load known LAN devices: $e');
      return;
    }
    if (gen != _generation) return;
    final now = DateTime.now();
    for (final entry in known) {
      if (entry.id == _deviceId || _reconnectTargets.containsKey(entry.id)) {
        continue;
      }
      final address = InternetAddress.tryParse(entry.address);
      if (address == null || address.type != InternetAddressType.IPv4) {
        continue;
      }
      final peer = LanPeer(
        id: entry.id,
        name: entry.name,
        address: address,
        port: entry.port,
        lastSeen: now,
      );
      _reconnectTargets[peer.id] = peer;
      _dialStates[peer.id] = _DialState(notBefore: now, reconnecting: true);
      _maybeConnectToLanPeer(peer);
    }
  }

  void _rememberPeer(LanPeer peer) {
    final shopId = _shopId;
    if (!_rememberPeers || shopId == null) return;
    final entry = LanKnownPeer(
      id: peer.id,
      name: peer.name,
      address: peer.address.address,
      port: peer.port,
      lastConnectedAt: DateTime.now(),
    );
    // Serialized: each write reads the list the previous one stored.
    _knownPeersWrites = _knownPeersWrites.then((_) async {
      try {
        await _knownPeersStore.remember(shopId, entry);
      } catch (e) {
        _addLog('Could not save known LAN device: $e');
      }
    });
  }

  /// Manual connect (advanced). Only works while sharing is on; the peer
  /// must still prove it belongs to this shop.
  Future<void> connectToHost(String host, {int port = tcpPort}) async {
    if (kIsWeb || host.trim().isEmpty) return;
    if (!_running) {
      _lastError = 'Turn on LAN sharing first.';
      notifyListeners();
      return;
    }
    final gen = _generation;
    try {
      final socket = await Socket.connect(
        host.trim(),
        port,
        timeout: _dialTimeout,
      );
      if (gen != _generation) {
        socket.destroy();
        return;
      }
      _handleLanSocket(socket, outbound: true);
    } catch (e) {
      if (gen != _generation) return;
      _lastError = 'Could not connect to ${host.trim()}:$port: $e';
      _addLog('LAN connect failed to ${host.trim()}:$port: $e');
      notifyListeners();
    }
  }

  /// Requests a (debounced) push to connected peers. Never starts the
  /// service; while stopped this is a no-op.
  void triggerSync({String reason = 'update'}) {
    if (kIsWeb || !_running) return;
    if (reason == 'lan_connected' || reason == 'manual') {
      // A (re)connected peer may have missed any number of deltas, or be a
      // new / wiped phone with no history — give it everything. "Sync now"
      // does the same so a user who thinks something is missing gets it.
      _fullHistoryRequestSeq++;
    }
    _syncRequestSeq++;
    _pendingSync = true;
    _scheduleFlush(_syncDebounce);
  }

  void _scheduleFlush(Duration delay) {
    final gen = _generation;
    _syncDebounceTimer?.cancel();
    _syncDebounceTimer = Timer(delay, () {
      if (gen == _generation) unawaited(_flushPendingSync());
    });
  }

  // ---------------------------------------------------------------------
  // Sockets
  // ---------------------------------------------------------------------

  void _attachServer(ServerSocket server, int gen) {
    _server = server;
    runZonedGuarded(() {
      server.listen(
        (socket) {
          if (gen != _generation) {
            socket.destroy();
            return;
          }
          try {
            _handleLanSocket(socket, outbound: false);
          } catch (e) {
            _addLog('LAN accept failed: $e');
            socket.destroy();
          }
        },
        onError: (Object error) {
          _addLog('LAN server error: $error');
          if (gen == _generation && _server == server) {
            _scheduleServerRestart(gen);
          }
        },
        onDone: () {
          if (gen == _generation && _server == server) {
            _scheduleServerRestart(gen);
          }
        },
        cancelOnError: false,
      );
    }, (error, stack) {
      _addLog('LAN server error: $error');
      if (gen == _generation && _server == server) {
        _scheduleServerRestart(gen);
      }
    });
  }

  void _attachDiscovery(RawDatagramSocket socket, int gen) {
    socket.broadcastEnabled = true;
    _discoverySocket = socket;
    socket.listen(
      _handleLanDatagram,
      onError: (Object error) {
        _addLog('LAN discovery error: $error');
        if (gen == _generation && _discoverySocket == socket) {
          _scheduleDiscoveryRestart(gen);
        }
      },
      onDone: () {
        if (gen == _generation && _discoverySocket == socket) {
          _scheduleDiscoveryRestart(gen);
        }
      },
    );
  }

  void _scheduleDiscoveryRestart(int gen) {
    final port = _discoveryListenPort;
    if (port == null) return;
    _discoveryRestartTimer?.cancel();
    _discoveryRestartTimer = Timer(const Duration(seconds: 3), () async {
      if (gen != _generation) return;
      try {
        final socket = await _openDiscoverySocket(port);
        if (gen != _generation) {
          socket.close();
          return;
        }
        _discoverySocket?.close();
        _attachDiscovery(socket, gen);
        _addLog('LAN discovery socket recovered.');
      } catch (e) {
        _addLog('LAN discovery restart failed: $e');
        if (gen == _generation) _scheduleDiscoveryRestart(gen);
      }
    });
  }

  void _scheduleServerRestart(int gen) {
    _serverRestartTimer?.cancel();
    _serverRestartTimer = Timer(const Duration(seconds: 3), () async {
      if (gen != _generation) return;
      try {
        final old = _server;
        _server = null;
        try {
          await old?.close();
        } catch (_) {}
        final server = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          _listenPort,
          shared: true,
        );
        if (gen != _generation) {
          await server.close();
          return;
        }
        _attachServer(server, gen);
        _addLog('LAN server socket recovered.');
      } catch (e) {
        _addLog('LAN server restart failed: $e');
        if (gen == _generation) _scheduleServerRestart(gen);
      }
    });
  }

  Future<RawDatagramSocket> _openDiscoverySocket(int port) async {
    try {
      return await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
        reusePort: true,
      );
    } catch (_) {
      return RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
      );
    }
  }

  // ---------------------------------------------------------------------
  // Discovery
  // ---------------------------------------------------------------------

  void _handleLanDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final socket = _discoverySocket;
    if (socket == null) return;

    Datagram? datagram;
    while ((datagram = socket.receive()) != null) {
      if (!_running || _tag == null) continue;
      try {
        final data = jsonDecode(utf8.decode(datagram!.data));
        if (data is! Map<String, dynamic> ||
            data['type'] != 'lan_announce' ||
            data['protocolVersion'] != protocolVersion ||
            data['tag'] != _tag) {
          continue;
        }
        final peerId = data['id'];
        if (peerId is! String ||
            peerId.isEmpty ||
            peerId.length > 128 ||
            peerId == _deviceId) {
          continue;
        }
        final name = data['name'];
        final peer = LanPeer(
          id: peerId,
          name: name is String && name.trim().isNotEmpty ? name.trim() : peerId,
          address: datagram.address,
          port: _validPort(data['port']),
          lastSeen: DateTime.now(),
        );

        final existing = _peers[peerId];
        _peers[peerId] = peer;
        _reconnectTargets[peerId] = peer;
        if (existing == null) {
          // Answer straight back so the newcomer learns about us now rather
          // than at our next periodic announce (or never, where it cannot
          // receive broadcasts but can receive unicast).
          _sendAnnounceTo(<String>{datagram.address.address});
        }
        if (existing == null ||
            existing.name != peer.name ||
            existing.address.address != peer.address.address ||
            existing.port != peer.port) {
          notifyListeners();
        }
        _maybeConnectToLanPeer(peer);
      } catch (_) {
        // Ignore malformed LAN discovery packets.
      }
    }
  }

  void _sendLanAnnounce() {
    if (_discoverySocket == null ||
        _discoveryListenPort == null ||
        _tag == null) {
      _pruneLanPeers();
      return;
    }

    // Announce to the limited broadcast address AND to every local subnet's
    // directed-broadcast address. Mobile hotspots commonly drop limited
    // 255.255.255.255 broadcasts while still delivering subnet-directed ones,
    // so covering both is what lets the host and its clients discover each
    // other reliably.
    final targets = <String>{'255.255.255.255'};
    for (final address in _localAddresses) {
      final subnetBroadcast = _subnetBroadcastFor(address);
      if (subnetBroadcast != null) targets.add(subnetBroadcast);
    }
    // Plus unicast to every known peer that is not connected: many routers
    // and hotspots filter broadcasts (or drop them while a phone sleeps) but
    // still deliver unicast, so a remembered peer keeps hearing from us.
    for (final peer in _reconnectTargets.values) {
      if (!_connections.containsKey(peer.id)) {
        targets.add(peer.address.address);
      }
    }
    _sendAnnounceTo(targets);

    _pruneLanPeers();
  }

  void _sendAnnounceTo(Set<String> targets) {
    final socket = _discoverySocket;
    final port = _discoveryListenPort;
    if (socket == null || port == null || _tag == null || targets.isEmpty) {
      return;
    }
    final bytes = utf8.encode(jsonEncode(<String, dynamic>{
      'type': 'lan_announce',
      'id': _deviceId,
      'name': _deviceName,
      'port': _listenPort,
      'protocolVersion': protocolVersion,
      'tag': _tag,
    }));
    for (final target in targets) {
      try {
        socket.send(bytes, InternetAddress(target), port);
      } catch (e) {
        _addLog('LAN announce failed to $target: $e');
      }
    }
  }

  /// Derives the IPv4 /24 directed-broadcast address for [address]
  /// (e.g. 192.168.43.1 -> 192.168.43.255). Hotspots are effectively always
  /// /24, and an extra datagram to a non-existent subnet is harmless.
  String? _subnetBroadcastFor(String address) {
    final parts = address.split('.');
    if (parts.length != 4) return null;
    for (final part in parts) {
      final value = int.tryParse(part);
      if (value == null || value < 0 || value > 255) return null;
    }
    return '${parts[0]}.${parts[1]}.${parts[2]}.255';
  }

  void _pruneLanPeers() {
    if (_peers.isEmpty && _reconnectTargets.isEmpty) return;
    final now = DateTime.now();
    var removed = false;
    for (final peerId in {..._peers.keys, ..._reconnectTargets.keys}) {
      final lastSeen = (_peers[peerId] ?? _reconnectTargets[peerId])!.lastSeen;
      if (now.difference(lastSeen) <= peerTimeout ||
          _shouldKeepLanPeer(peerId)) {
        continue;
      }
      _peers.remove(peerId);
      _reconnectTargets.remove(peerId);
      _dialStates.remove(peerId);
      removed = true;
    }
    if (removed) notifyListeners();
  }

  bool _shouldKeepLanPeer(String peerId) {
    if (_connections.containsKey(peerId) || _pendingDials.contains(peerId)) {
      return true;
    }
    if (_handshaking.any((c) => c.targetsPeer(peerId))) return true;
    final dial = _dialStates[peerId];
    return dial != null &&
        dial.reconnecting &&
        dial.failures < _maxDialFailures;
  }

  void _touchPeer(String peerId) {
    final now = DateTime.now();
    final existing = _peers[peerId];
    if (existing != null) _peers[peerId] = existing.copyWith(lastSeen: now);
    final target = _reconnectTargets[peerId];
    if (target != null) {
      _reconnectTargets[peerId] = target.copyWith(lastSeen: now);
    }
  }

  // ---------------------------------------------------------------------
  // Dialing (per-peer exponential backoff)
  // ---------------------------------------------------------------------

  /// True when this device's id sorts first: its outgoing socket is the one
  /// both sides keep when they dial each other at the same time.
  bool _isPreferredDialer(String peerId) {
    final id = _deviceId;
    return id != null && id.compareTo(peerId) < 0;
  }

  void _maybeConnectToLanPeer(LanPeer peer) {
    if (!_running ||
        _connections.containsKey(peer.id) ||
        _pendingDials.contains(peer.id) ||
        _handshaking.any((c) => c.targetsPeer(peer.id))) {
      return;
    }
    final now = DateTime.now();
    var state = _dialStates[peer.id];
    if (state == null) {
      state = _DialState(
        notBefore: _isPreferredDialer(peer.id) ? now : now.add(_dialYield),
      );
      _dialStates[peer.id] = state;
    }
    if (now.isBefore(state.notBefore)) return;
    _pendingDials.add(peer.id);
    unawaited(_dial(peer, _generation));
  }

  Future<void> _dial(LanPeer peer, int gen) async {
    try {
      final socket = await Socket.connect(
        peer.address,
        peer.port,
        timeout: _dialTimeout,
      );
      if (gen != _generation) {
        socket.destroy();
        return;
      }
      _handleLanSocket(socket, outbound: true, expectedPeerId: peer.id);
    } catch (error) {
      if (gen != _generation) return;
      final failures = _noteDialFailure(peer.id);
      if (failures == 1 || failures % 4 == 0) {
        _addLog(
          'Could not reach ${peer.name} '
          '(${peer.address.address}:${peer.port}): $error',
        );
      }
    } finally {
      if (gen == _generation) _pendingDials.remove(peer.id);
    }
  }

  int _noteDialFailure(String peerId) {
    final state = _dialStates.putIfAbsent(
      peerId,
      () => _DialState(notBefore: DateTime.now()),
    );
    state.failures++;
    final exponent = state.failures.clamp(1, 6);
    final seconds = (1 << exponent).clamp(2, _maxDialBackoffSeconds);
    state.notBefore = DateTime.now().add(Duration(seconds: seconds));
    return state.failures;
  }

  // ---------------------------------------------------------------------
  // Connections + handshake
  // ---------------------------------------------------------------------

  void _handleLanSocket(
    Socket socket, {
    required bool outbound,
    String? expectedPeerId,
  }) {
    if (_key == null || _tag == null) {
      socket.destroy();
      return;
    }
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    final connection = _LanConnection(
      socket: socket,
      outbound: outbound,
      expectedPeerId: expectedPeerId,
      localNonce: ShopLanKeyService.newNonce(),
    );
    _handshaking.add(connection);
    connection.subscription = socket
        .cast<List<int>>()
        .map((bytes) {
          if (!connection.verified) {
            connection.unverifiedBytes += bytes.length;
            if (connection.unverifiedBytes > _maxHandshakeBytes) {
              throw const FormatException('Handshake too large.');
            }
          }
          return bytes;
        })
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) => _onLanLine(connection, line),
          onError: (Object error) =>
              _removeLanConnection(connection, error: error),
          onDone: () => _removeLanConnection(connection),
          cancelOnError: true,
        );

    final gen = _generation;
    connection.handshakeTimer = Timer(_handshakeTimeout, () {
      if (gen == _generation && !connection.verified) {
        _removeLanConnection(connection, error: 'LAN handshake timed out.');
      }
    });

    connection.sendJson(jsonEncode(<String, dynamic>{
      'type': 'lan_hello',
      'id': _deviceId,
      'protocolVersion': protocolVersion,
      'tag': _tag,
      'nonce': connection.localNonce,
      'port': _listenPort,
    }));
  }

  void _onLanLine(_LanConnection connection, String line) {
    if (connection.isClosed) return;
    connection.touch();

    if (!connection.verified) {
      _onHandshakeLine(connection, line);
      return;
    }
    if (line.length > _maxSealedLineChars) {
      _rejectFrame(connection, 'Dropped a frame that exceeded size limits.');
      return;
    }
    // Every frame after the handshake is sealed; open them strictly in
    // arrival order (the counter must match).
    connection.inbox.add(line);
    if (!connection.draining) unawaited(_drainInbox(connection));
  }

  /// Opens queued frames in order: small ones inline, runs of large ones
  /// (snapshot chunks) in one background isolate per batch.
  Future<void> _drainInbox(_LanConnection connection) async {
    final keys = connection.keys;
    if (keys == null) return;
    connection.draining = true;
    try {
      while (connection.inbox.isNotEmpty && !connection.isClosed) {
        if (connection.inbox.first.length <= _inlineCryptoMaxChars) {
          final line = connection.inbox.removeFirst();
          final String plain;
          try {
            plain = LanFrameCipher.open(
                keys.receive, connection.receiveCounter, line);
          } on LanFrameException catch (e) {
            _rejectFrame(connection, e.message);
            return;
          }
          connection.receiveCounter++;
          _onVerifiedLine(connection, plain);
          continue;
        }
        final batch = <String>[];
        var chars = 0;
        while (connection.inbox.isNotEmpty &&
            connection.inbox.first.length > _inlineCryptoMaxChars &&
            batch.length < _openBatchMaxFrames &&
            chars < _openBatchMaxChars) {
          final line = connection.inbox.removeFirst();
          batch.add(line);
          chars += line.length;
        }
        final first = connection.receiveCounter;
        connection.receiveCounter += batch.length;
        final opened = await compute(
          LanFrameCipher.openBatch,
          LanOpenRequest(key: keys.receive, firstCounter: first, lines: batch),
        );
        if (connection.isClosed) return;
        for (final plain in opened.lines) {
          _onVerifiedLine(connection, plain);
        }
        if (opened.error != null) {
          _rejectFrame(connection, opened.error!);
          return;
        }
      }
    } catch (e) {
      _rejectFrame(connection, 'Dropped an unreadable frame: $e');
    } finally {
      connection.draining = false;
    }
  }

  void _rejectFrame(_LanConnection connection, String message) {
    final name = connection.peerName ?? connection.peerId;
    _addLog(
      '$message Disconnected.',
      deviceId: connection.peerId,
      deviceName: name,
    );
    _removeLanConnection(connection);
  }

  /// One authenticated plaintext frame from a verified peer.
  void _onVerifiedLine(_LanConnection connection, String line) {
    if (connection.isClosed) return;
    // Large frames are always sync payloads/chunks — never decode them here:
    // this callback runs on the UI isolate for every received line.
    if (line.length > _inlineParseMaxChars) {
      unawaited(_handleIncomingPayload(line, connection));
      return;
    }

    final Object? data;
    try {
      data = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (data is! Map<String, dynamic>) return;

    switch (data['type']) {
      case 'lan_ping':
        _touchPeer(connection.peerId!);
        connection.sendJson(jsonEncode({
          'type': 'lan_pong',
          'id': _deviceId,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
        }));
        return;
      case 'lan_pong':
        _touchPeer(connection.peerId!);
        return;
      case 'lan_identity':
        final name = data['name'];
        if (name is String && name.trim().isNotEmpty) {
          _renamePeer(connection, name.trim());
        }
        return;
      case 'lan_hello':
      case 'lan_proof':
        return;
      default:
        unawaited(_handleIncomingPayload(line, connection));
    }
  }

  void _onHandshakeLine(_LanConnection connection, String line) {
    Map<String, dynamic>? data;
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map<String, dynamic>) data = decoded;
    } catch (_) {}
    final key = _key;
    final deviceId = _deviceId;
    if (data == null || key == null || deviceId == null) {
      _rejectHandshake(connection, 'Dropped data from an unverified device.');
      return;
    }

    switch (data['type']) {
      case 'lan_hello':
        if (connection.peerNonce != null) return;
        final id = data['id'];
        final nonce = data['nonce'];
        if (data['tag'] == _tag && data['protocolVersion'] != protocolVersion) {
          _rejectHandshake(
            connection,
            'Ignored a shop device running a different app version. '
            'Update the app on every phone.',
          );
          return;
        }
        if (data['protocolVersion'] != protocolVersion ||
            data['tag'] != _tag ||
            id is! String ||
            id.trim().isEmpty ||
            id.length > 128 ||
            nonce is! String ||
            nonce.isEmpty ||
            nonce.length > 128) {
          _rejectHandshake(
            connection,
            'Ignored a device that is not part of this shop.',
          );
          return;
        }
        if (id == deviceId) {
          // Our own socket (e.g. a redial to our own address).
          _rejectHandshake(connection, null);
          return;
        }
        connection.claimedPeerId = id;
        connection.peerNonce = nonce;
        connection.peerListenPort = _validPort(data['port']);
        connection.sendJson(jsonEncode(<String, dynamic>{
          'type': 'lan_proof',
          'id': deviceId,
          'name': _deviceName,
          'proof': ShopLanKeyService.proofFor(key, nonce, deviceId),
        }));
        return;
      case 'lan_proof':
        final claimed = connection.claimedPeerId;
        final proof = data['proof'];
        if (claimed == null ||
            data['id'] != claimed ||
            proof is! String ||
            !_constantTimeEquals(
              proof,
              ShopLanKeyService.proofFor(key, connection.localNonce, claimed),
            )) {
          _rejectHandshake(
            connection,
            'Rejected a device that could not prove it belongs to this shop.',
          );
          return;
        }
        // Seal everything from here on with keys bound to this handshake
        // (both nonces + both ids), so a relaying device cannot read or
        // inject frames.
        connection.keys = LanFrameCipher.deriveKeys(
          shopKey: key,
          localId: deviceId,
          localNonce: connection.localNonce,
          peerId: claimed,
          peerNonce: connection.peerNonce!,
        );
        final name = data['name'];
        _registerLanConnection(
          connection,
          peerId: claimed,
          peerName:
              name is String && name.trim().isNotEmpty ? name.trim() : claimed,
        );
        return;
      default:
        _rejectHandshake(connection, 'Dropped data from an unverified device.');
    }
  }

  void _rejectHandshake(_LanConnection connection, String? message) {
    if (message != null) _addLog(message);
    _removeLanConnection(connection);
  }

  void _registerLanConnection(
    _LanConnection connection, {
    required String peerId,
    required String peerName,
  }) {
    connection.handshakeTimer?.cancel();
    final existing = _connections[peerId];
    if (existing != null && existing != connection) {
      // Both sides dialed. Keep the socket opened by the lower device id
      // (each side applies the same rule, so both keep the same socket).
      final keepNew = _isPreferredDialer(peerId)
          ? connection.outbound
          : !connection.outbound;
      if (!keepNew) {
        _handshaking.remove(connection);
        connection.removed = true;
        unawaited(connection.close());
        return;
      }
      existing.removed = true;
      unawaited(existing.close());
    }

    connection.peerId = peerId;
    connection.peerName = peerName;
    connection.verified = true;
    _handshaking.remove(connection);
    _connections[peerId] = connection;
    _pendingDials.remove(peerId);
    _dialStates.remove(peerId);

    final known = _peers[peerId] ?? _reconnectTargets[peerId];
    final peer = LanPeer(
      id: peerId,
      name: peerName,
      address: connection.outbound
          ? connection.socket.remoteAddress
          : (known?.address ?? connection.socket.remoteAddress),
      port: connection.peerListenPort ?? tcpPort,
      lastSeen: DateTime.now(),
    );
    _peers[peerId] = peer;
    _reconnectTargets[peerId] = peer;
    _lastError = null;
    _rememberPeer(peer);

    if (existing == null) {
      _addLog('LAN connected.', deviceId: peerId, deviceName: peerName);
      if (!_connectionEventController.isClosed) {
        _connectionEventController.add(LanConnectionEvent(
          type: LanConnectionEventType.connected,
          peerId: peerId,
          peerName: peerName,
        ));
      }
    }
    notifyListeners();
    triggerSync(reason: 'lan_connected');
  }

  void _renamePeer(_LanConnection connection, String name) {
    final peerId = connection.peerId!;
    connection.peerName = name;
    final peer = _peers[peerId];
    if (peer != null) _peers[peerId] = peer.copyWith(name: name);
    final target = _reconnectTargets[peerId];
    if (target != null) _reconnectTargets[peerId] = target.copyWith(name: name);
    notifyListeners();
  }

  void _removeLanConnection(_LanConnection connection, {Object? error}) {
    if (connection.removed) return;
    connection.removed = true;
    connection.handshakeTimer?.cancel();
    _handshaking.remove(connection);

    final peerId = connection.peerId;
    if (peerId != null && _connections[peerId] == connection) {
      _connections.remove(peerId);
      final name = connection.peerName ?? peerId;
      _addLog('LAN disconnected.', deviceId: peerId, deviceName: name);
      if (!_connectionEventController.isClosed) {
        _connectionEventController.add(LanConnectionEvent(
          type: LanConnectionEventType.disconnected,
          peerId: peerId,
          peerName: name,
        ));
      }
      if (_running) {
        final delay = _isPreferredDialer(peerId)
            ? _reconnectDelay
            : _reconnectDelay + _dialYield;
        _dialStates[peerId] = _DialState(
          notBefore: DateTime.now().add(delay),
          reconnecting: true,
        );
      }
    } else if (!connection.verified && connection.outbound && _running) {
      final target = connection.expectedPeerId ?? connection.claimedPeerId;
      if (target != null) _noteDialFailure(target);
    }

    if (error != null) _addLog('LAN socket error: $error');
    notifyListeners();
    unawaited(connection.close());
  }

  // ---------------------------------------------------------------------
  // Inbound data (verified peers only)
  // ---------------------------------------------------------------------

  Future<void> _handleIncomingPayload(
    String payload,
    _LanConnection connection,
  ) async {
    final sourceId = connection.peerId;
    final sourceName = connection.peerName;
    try {
      if (payload.isEmpty) return;

      // Cheap size guard: a string's UTF-8 size is always >= its char count,
      // so this only lets through payloads within ~1 frame of the limit
      // without paying a full UTF-8 encode just to measure.
      if (payload.length > _maxPayloadBytes) {
        _addLog('Dropped incoming frame that exceeded transport size limits.');
        return;
      }

      // Chunk envelopes are bounded (~a few hundred KB) and cheap to decode,
      // so they parse inline — spawning an isolate per chunk thrashes
      // low-RAM phones when a big snapshot arrives as dozens of chunks. Only
      // large non-chunk payloads (assembled or single-frame sync data) pay
      // for an isolate.
      final inlineParse = payload.length <= _inlineParseMaxChars ||
          _looksLikeChunkFrame(payload);
      final parsed = inlineParse
          ? SyncFrameCodec.parseInbound(payload)
          : await _parseInboundIsolated(payload);

      if (parsed.chunkEnvelope != null) {
        await _handleIncomingChunk(
          parsed.chunkEnvelope!,
          sourceId: sourceId,
          sourceName: sourceName,
        );
        return;
      }

      await _handleParsedSync(
        parsed,
        sourceId: sourceId,
        sourceName: sourceName,
      );
    } catch (e, st) {
      _addLog('Dropped incoming LAN payload: $e');
      debugPrint('LanSync: inbound payload failed: $e\n$st');
    }
  }

  Future<void> _handleParsedSync(
    InboundParseResult parsed, {
    String? sourceId,
    String? sourceName,
  }) async {
    final syncData = parsed.syncData;
    if (syncData == null) return;

    // Attribute to the verified connection, not to what the frame claims.
    final fromId = sourceId ?? parsed.fromId ?? syncData.deviceId;
    if (fromId == _deviceId || syncData.deviceId == _deviceId) return;

    final messageKey = parsed.messageKey;
    if (messageKey != null) {
      if (_messageCache.isDuplicate(messageKey)) return;
      _messageCache.remember(messageKey);
    }

    final name = _resolveSourceDeviceName(
      deviceId: fromId,
      providedName: sourceName ?? parsed.fromName,
    );
    _addLog(
      'Received sync data (${_formatSyncDataSummary(syncData)}).',
      deviceId: fromId,
      deviceName: name,
    );
    await _queueImport(syncData,
        sourceDeviceId: fromId, sourceDeviceName: name);
  }

  Future<void> _handleIncomingChunk(
    Map<String, dynamic> chunkEnvelope, {
    String? sourceId,
    String? sourceName,
  }) async {
    final fromId = sourceId ?? chunkEnvelope['fromId']?.toString();
    if (fromId != null && fromId == _deviceId) return;

    final name = _resolveSourceDeviceName(
      deviceId: fromId,
      providedName: sourceName ?? chunkEnvelope['fromName']?.toString(),
    );

    final messageId = chunkEnvelope['messageId']?.toString().trim();
    if (messageId == null || messageId.isEmpty) {
      _addLog(
        'Dropped sync chunk missing message id.',
        deviceId: fromId,
        deviceName: name,
      );
      return;
    }

    final messageKey = SyncMessageUtils.buildMessageKey(
      messageId: messageId,
      payload: messageId,
    );
    if (_messageCache.isDuplicate(messageKey)) return;

    final assembly = _chunkAssembler.addEnvelope(chunkEnvelope);
    if (assembly.hasError) {
      _addLog(
        'Dropped sync chunk: ${assembly.error}',
        deviceId: fromId,
        deviceName: name,
      );
      return;
    }
    if (!assembly.isComplete || assembly.payload == null) return;

    // The assembled payload is the full multi-megabyte sync message — parse
    // it in a background isolate, serialized so overlapping snapshots cannot
    // spawn concurrent isolates.
    final parsed = await _parseInboundIsolated(assembly.payload!);
    await _handleParsedSync(parsed, sourceId: fromId, sourceName: name);
  }

  /// Our chunk frames always serialize `type` as the first key, so this cheap
  /// prefix check identifies them without a JSON decode. A foreign frame that
  /// fails the check merely falls back to the isolate path.
  static bool _looksLikeChunkFrame(String payload) =>
      payload.startsWith('{"type":"${SyncMessageUtils.syncChunkType}"');

  Future<InboundParseResult> _parseInboundIsolated(String payload) {
    final done = Completer<InboundParseResult>();
    _inboundComputeQueue = _inboundComputeQueue.then((_) async {
      try {
        done.complete(await compute(SyncFrameCodec.parseInbound, payload));
      } catch (e, st) {
        done.completeError(e, st);
      }
    }).catchError((_) {});
    return done.future;
  }

  Future<void> _queueImport(
    SyncData data, {
    String? sourceDeviceId,
    String? sourceDeviceName,
  }) async {
    // Tombstone- or settings-only deltas still carry changes.
    if (!data.hasContent) return;
    if (PeerImportBatcher.instance.holding) {
      // Idle in the background: imported with the next gathered batch. Not
      // awaited, so this link keeps reading (pings) meanwhile. If ALEX is
      // closed first, peers send the whole history when it reconnects.
      unawaited(_importNow(data,
          sourceDeviceId: sourceDeviceId, sourceDeviceName: sourceDeviceName));
      return;
    }
    _importQueue = _importQueue.then((_) => _importNow(data,
        sourceDeviceId: sourceDeviceId, sourceDeviceName: sourceDeviceName));
    return _importQueue;
  }

  Future<void> _importNow(
    SyncData data, {
    String? sourceDeviceId,
    String? sourceDeviceName,
  }) async {
    try {
      FreezeWatch.mark('lan import');
      final result = await PeerImportBatcher.instance.import(data);
      if (result.success && result.changed) {
        // Relay what peers sent to the cloud (no-op unless cloud sync
        // runs). Records older than the push watermark are queued by
        // SyncService.pendingCloudRelay.
        CloudSyncService().triggerSync(reason: 'lan_import');
        // And on to phones linked over Bluetooth.
        BluetoothSyncService().triggerSync(reason: 'lan_import');
      }
      _addLog(
        result.success
            ? 'Applied sync data (${_formatImportSummary(result)}).'
            : 'Import failed: ${result.message}',
        deviceId: sourceDeviceId ?? data.deviceId,
        deviceName: sourceDeviceName,
      );
    } catch (e) {
      _addLog(
        'Import failed: $e',
        deviceId: sourceDeviceId ?? data.deviceId,
        deviceName: sourceDeviceName,
      );
    }
  }

  // ---------------------------------------------------------------------
  // Outbound data
  // ---------------------------------------------------------------------

  Future<void> _flushPendingSync() async {
    if (!_running || !_pendingSync) return;
    // No peers: keep the request pending. A peer that connects gets a full
    // snapshot anyway.
    if (!isConnected || _sending) return;

    final now = DateTime.now();
    final last = _lastSyncAt;
    if (last != null && now.difference(last) < _minSyncInterval) {
      _scheduleFlush(_minSyncInterval - now.difference(last));
      return;
    }

    final gen = _generation;
    final requestSeq = _syncRequestSeq;
    final sent = await _sendSyncData(gen);
    if (gen != _generation) return;
    if (sent) {
      _lastSyncAt = DateTime.now();
      _retryAttempts = 0;
      _retryTimer?.cancel();
      _retryTimer = null;
      if (_syncRequestSeq == requestSeq) {
        _pendingSync = false;
      } else {
        // More changes (or a new peer) arrived while sending.
        _scheduleFlush(_syncDebounce);
      }
      return;
    }
    _scheduleSyncRetry();
  }

  void _scheduleSyncRetry() {
    if (!_running || !_pendingSync) return;
    if (_retryAttempts >= _maxSyncRetryAttempts) {
      // The health check retries every few seconds while something is
      // pending; stop the fast retry loop.
      _addLog('Sync retry paused after $_maxSyncRetryAttempts attempts.');
      _retryAttempts = 0;
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }
    _retryAttempts += 1;
    final seconds = (1 << (_retryAttempts - 1)).clamp(1, 30);
    final gen = _generation;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(seconds: seconds), () {
      if (gen != _generation) return;
      _retryTimer = null;
      unawaited(_flushPendingSync());
    });
    _addLog('Retrying sync in ${seconds}s.');
  }

  Future<bool> _sendSyncData(int gen) async {
    if (_sending || _connections.isEmpty) return false;
    _sending = true;
    try {
      await _ensureDeviceInfo();
      // Delta by default: one sale puts a few KB on the wire instead of the
      // full dataset, which is what keeps sync realtime on slow hotspot
      // Wi-Fi. The whole history goes out on peer connect / "Sync now" /
      // the first send; a bounded safety-net snapshot every
      // _fullSnapshotInterval.
      final exportStartedAt = DateTime.now();
      final since = _lastSentAt?.subtract(_deltaGrace);
      final lastFull = _lastFullSentAt;
      final historySeq = _fullHistoryRequestSeq;
      final fullHistory = historySeq != _fullHistorySentSeq ||
          since == null ||
          lastFull == null;
      final sendFull = fullHistory ||
          exportStartedAt.difference(lastFull) >= _fullSnapshotInterval;
      final exported = fullHistory
          ? await _syncService.exportAllData()
          : sendFull
              ? await _syncService.exportPeerSnapshot()
              : await _syncService.exportChangedSince(since);
      if (gen != _generation) return false;
      // Always stamp the LAN install id as the origin so peers never
      // mistake our data for their own.
      final data = exported.copyWith(deviceId: deviceId);
      final tombstoneCount = _tombstoneCountOf(data);
      final settingsMs =
          data.shopAppSettings?.updatedAt.millisecondsSinceEpoch ?? 0;
      // Settings ride with every export; they are news for a full snapshot
      // (a new peer) or when edited since the last send.
      final settingsNews = data.shopAppSettings != null &&
          (sendFull || settingsMs > _lastSentSettingsMs);
      if (data.isEmpty &&
          !settingsNews &&
          (sendFull || tombstoneCount == _lastSentTombstoneCount)) {
        // Nothing new to share (an item-less delta still goes out when the
        // tombstone total moved, so deletions propagate immediately).
        _markSent(exportStartedAt,
            full: sendFull,
            historySeq: fullHistory ? historySeq : null,
            tombstones: tombstoneCount,
            settingsMs: settingsMs);
        return true;
      }

      final messageId = SyncMessageUtils.nextMessageId(deviceId);
      // Encoding + chunking the full dataset can take hundreds of
      // milliseconds; run it in a background isolate so the UI never skips
      // a frame while syncing.
      final result = await compute(
        SyncFrameCodec.buildOutboundFrames,
        OutboundFrameRequest(
          data: data,
          messageId: messageId,
          fromName: deviceName,
          sentAtIso: DateTime.now().toIso8601String(),
          maxFrameBytes: _maxPayloadBytes,
          maxTotalBytes: _maxSyncPayloadBytes,
          chunkRawBytes: SyncMessageUtils.chunkRawBytes,
        ),
      );
      if (gen != _generation) return false;

      if (result.error != null) {
        // Never retry the same unsendable payload forever: count it as
        // handled so the next attempt is a (small) delta.
        _lastError = result.error;
        _addLog(result.error!);
        _markSent(exportStartedAt,
            full: sendFull,
            historySeq: fullHistory ? historySeq : null,
            tombstones: tombstoneCount,
            settingsMs: settingsMs);
        return true;
      }
      if (result.skippedItems > 0) {
        _addLog(
          'Skipped ${result.skippedItems} record(s) too large to share '
          'over LAN.',
        );
      }

      final delivered = await _sendFrameBatch(result.frames);
      if (gen != _generation) return false;
      if (delivered == 0) {
        _addLog('No connected device received the sync data.');
        return false;
      }

      for (final id in result.messageIds) {
        _messageCache.remember(
          SyncMessageUtils.buildMessageKey(messageId: id, payload: id),
        );
      }
      _markSent(exportStartedAt,
          full: sendFull,
          historySeq: fullHistory ? historySeq : null,
          tombstones: tombstoneCount,
          settingsMs: settingsMs);
      _lastError = null;
      final details = [
        _formatSyncDataSummary(data),
        if (result.partCount > 1) '${result.partCount} parts',
        if (result.chunkCount > result.partCount) '${result.chunkCount} frames',
      ].join(', ');
      _addLog(
        'Shared ${fullHistory ? 'full' : sendFull ? 'recent' : 'delta'} sync data ($details) to '
        '$delivered device(s).',
      );
      return true;
    } catch (e) {
      if (gen != _generation) return false;
      _lastError = 'Send failed: $e';
      _addLog('Send failed: $e');
      return false;
    } finally {
      if (gen == _generation) _sending = false;
    }
  }

  void _markSent(
    DateTime exportStartedAt, {
    required bool full,
    required int? historySeq,
    required int tombstones,
    required int settingsMs,
  }) {
    _lastSentAt = exportStartedAt;
    if (full) _lastFullSentAt = exportStartedAt;
    // Only the requests this send answered: one made meanwhile still waits.
    if (historySeq != null) _fullHistorySentSeq = historySeq;
    _lastSentTombstoneCount = tombstones;
    if (settingsMs > _lastSentSettingsMs) _lastSentSettingsMs = settingsMs;
  }

  int _tombstoneCountOf(SyncData data) {
    return data.deletedProductIds.length +
        data.deletedCategoryIds.length +
        data.deletedCustomerIds.length +
        data.deletedEmployeeIds.length +
        data.deletedExpenseIds.length +
        data.deletedStoreIds.length +
        data.deletedCustomerCreditEntryIds.length +
        data.deletedCustomerPaymentIds.length +
        data.deletedSaleIds.length;
  }

  /// Seals [frames] for every connected peer (in a background isolate when
  /// large) and writes them. Returns how many peers got them.
  Future<int> _sendFrameBatch(List<Uint8List> frames) async {
    if (frames.isEmpty) return 0;
    var bytes = 0;
    for (final frame in frames) {
      bytes += frame.length;
    }
    final inBackground = bytes > _inlineCryptoMaxBytes;
    final targets = _connections.values.toList();
    final sent = await Future.wait([
      for (final connection in targets)
        connection.sendFrames(frames, inBackground: inBackground),
    ]);
    var delivered = 0;
    for (var i = 0; i < targets.length; i++) {
      if (sent[i]) {
        delivered++;
      } else {
        _removeLanConnection(targets[i], error: 'Failed to send sync data.');
      }
    }
    return delivered;
  }

  // ---------------------------------------------------------------------
  // Health check
  // ---------------------------------------------------------------------

  void _runConnectionHealthCheck() {
    if (!_running) return;
    final gen = _generation;
    // Listing the network interfaces every 10 s is wasted while idle in the
    // background: once a minute then.
    if (!AppActivity.instance.isIdle || _healthChecks++ % 6 == 0) {
      unawaited(refreshLocalAddresses().then((changed) {
        if (changed && gen == _generation) _onLocalAddressesChanged();
      }));
    }

    final now = DateTime.now();
    _messageCache.prune(now);
    _chunkAssembler.prune(now);
    _pruneLanPeers();

    for (final connection in _connections.values.toList()) {
      if (connection.isClosed) continue;
      if (now.difference(connection.lastSeenAt) > _connectionIdleTimeout) {
        _removeLanConnection(connection, error: 'LAN connection became idle.');
        continue;
      }
      if (now.difference(connection.lastPingAt) >= _pingInterval) {
        connection.sendPing(_deviceId);
      }
    }

    // Redial remembered peers whose announces may not reach us (one-way
    // hotspot reachability); backoff decides whether it is time.
    for (final peer in _reconnectTargets.values.toList()) {
      _maybeConnectToLanPeer(peer);
    }

    if (_pendingSync && isConnected && !_sending && _retryTimer == null) {
      unawaited(_flushPendingSync());
    }
  }

  // ---------------------------------------------------------------------
  // Identity
  // ---------------------------------------------------------------------

  Future<void> _ensureDeviceInfo() async {
    _deviceId ??= await _deviceIdSource();
    await IdentityLabel.initialize();
    _subscribeToIdentity();
    _deviceName = IdentityLabel.current;
  }

  void _subscribeToIdentity() {
    _identitySubscription ??= IdentityLabel.changes.listen((name) {
      _deviceName = name;
      if (_running) {
        _sendLanAnnounce();
        final message = jsonEncode({
          'type': 'lan_identity',
          'id': _deviceId,
          'name': name,
        });
        for (final connection in _connections.values) {
          connection.sendJson(message);
        }
      }
      notifyListeners();
    });
  }

  // ---------------------------------------------------------------------
  // Platform
  // ---------------------------------------------------------------------

  Future<void> _acquireMulticastLock() async {
    if (kIsWeb || !Platform.isAndroid) return;
    _multicastLockHeld = true;
    try {
      await _lanChannel.invokeMethod('acquireLanMulticastLock');
    } catch (e) {
      _addLog('LAN multicast lock failed: $e');
    }
  }

  Future<void> _releaseMulticastLock() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _lanChannel.invokeMethod('releaseLanMulticastLock');
    } catch (_) {}
  }

  // ---------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------

  static int _validPort(Object? value) =>
      value is int && value > 0 && value < 65536 ? value : tcpPort;

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  String _resolveSourceDeviceName({
    required String? deviceId,
    String? providedName,
  }) {
    final name = providedName?.trim();
    if (name != null && name.isNotEmpty) return name;
    if (deviceId != null) {
      final connectionName = _connections[deviceId]?.peerName?.trim();
      if (connectionName != null && connectionName.isNotEmpty) {
        return connectionName;
      }
      final peerName = _peers[deviceId]?.name.trim();
      if (peerName != null && peerName.isNotEmpty) return peerName;
      if (deviceId == _deviceId) return deviceName;
      return deviceId;
    }
    return 'Unknown device';
  }

  String _formatSyncDataSummary(SyncData data) {
    return '${data.totalItems} items, expenses ${data.expenses.length}';
  }

  String _formatImportSummary(SyncResult result) {
    return '${result.totalImported} imported, '
        'expenses ${result.expensesImported}';
  }

  void _addLog(
    String message, {
    String? deviceId,
    String? deviceName,
  }) {
    const maxLogs = 50;
    const maxActions = 300;
    final normalizedDeviceId = (deviceId != null && deviceId.trim().isNotEmpty)
        ? deviceId.trim()
        : this.deviceId;
    final action = LanSyncAction(
      timestamp: DateTime.now(),
      message: message,
      deviceId: normalizedDeviceId,
      deviceName: _resolveSourceDeviceName(
        deviceId: normalizedDeviceId,
        providedName: deviceName,
      ),
    );

    _actions.add(action);
    if (_actions.length > maxActions) _actions.removeAt(0);
    _logs.add('[${action.deviceName}] ${action.message}');
    if (_logs.length > maxLogs) _logs.removeAt(0);
    if (kDebugMode) debugPrint('LanSync: ${action.message}');
    notifyListeners();
  }

  static int _peerSort(LanPeer a, LanPeer b) {
    final name = a.name.compareTo(b.name);
    if (name != 0) return name;
    return a.id.compareTo(b.id);
  }

  // ---------------------------------------------------------------------
  // Test hooks
  // ---------------------------------------------------------------------

  @visibleForTesting
  void pruneLanPeersForTesting() => _pruneLanPeers();

  @visibleForTesting
  void setPeerLastSeenForTesting(String peerId, DateTime lastSeen) {
    final existing = _peers[peerId];
    if (existing != null) {
      _peers[peerId] = existing.copyWith(lastSeen: lastSeen);
    }
    final target = _reconnectTargets[peerId];
    if (target != null) {
      _reconnectTargets[peerId] = target.copyWith(lastSeen: lastSeen);
    }
  }

  @visibleForTesting
  int? reconnectTargetPortForTesting(String peerId) =>
      _reconnectTargets[peerId]?.port ?? _peers[peerId]?.port;
}

@immutable
class LanSyncAction {
  const LanSyncAction({
    required this.timestamp,
    required this.message,
    required this.deviceId,
    required this.deviceName,
  });

  final DateTime timestamp;
  final String message;
  final String deviceId;
  final String deviceName;
}

enum LanConnectionEventType { connected, disconnected }

@immutable
class LanConnectionEvent {
  const LanConnectionEvent({
    required this.type,
    required this.peerId,
    required this.peerName,
  });

  final LanConnectionEventType type;
  final String peerId;
  final String peerName;
}

@immutable
class LanPeer {
  const LanPeer({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.lastSeen,
  });

  final String id;
  final String name;
  final InternetAddress address;

  /// The peer's TCP listen port (from its announce / hello), never the
  /// ephemeral source port of an inbound socket.
  final int port;
  final DateTime lastSeen;

  String get label => '$name (${address.address}:$port)';

  LanPeer copyWith({String? name, DateTime? lastSeen}) => LanPeer(
        id: id,
        name: name ?? this.name,
        address: address,
        port: port,
        lastSeen: lastSeen ?? this.lastSeen,
      );
}

class _DialState {
  _DialState({required this.notBefore, this.reconnecting = false});

  DateTime notBefore;
  int failures = 0;

  /// Set after a verified connection dropped: the peer is kept (even
  /// without fresh announces) until [LanSyncService._maxDialFailures].
  final bool reconnecting;
}

class _LanConnection {
  _LanConnection({
    required this.socket,
    required this.outbound,
    required this.localNonce,
    this.expectedPeerId,
  })  : connectedAt = DateTime.now(),
        lastSeenAt = DateTime.now(),
        lastPingAt = DateTime.fromMillisecondsSinceEpoch(0);

  final Socket socket;
  final bool outbound;
  final DateTime connectedAt;

  /// The peer we dialed (outbound from discovery), if any.
  final String? expectedPeerId;

  /// Our challenge for this socket; the peer must answer with
  /// `proofFor(key, localNonce, peerId)`.
  final String localNonce;

  // Handshake state.
  String? claimedPeerId;
  String? peerNonce;
  int? peerListenPort;
  int unverifiedBytes = 0;
  Timer? handshakeTimer;

  /// Proof verified; only then is [peerId] set and data exchanged.
  bool verified = false;
  bool removed = false;

  /// Session keys (set when the peer's proof verified). Once set, every
  /// frame is sealed / opened with them, counters starting at 0.
  LanSessionKeys? keys;
  int sendCounter = 0;
  int receiveCounter = 0;

  /// Sealed frames waiting to be opened in order.
  final Queue<String> inbox = Queue<String>();
  bool draining = false;

  // Sends wait behind any in-flight background seal so counters reach the
  // wire in order.
  Future<void> _sendTail = Future<void>.value();
  int _queuedSends = 0;

  String? peerId;
  String? peerName;
  StreamSubscription<String>? subscription;

  DateTime lastSeenAt;
  DateTime lastPingAt;
  bool _closed = false;

  String get displayName =>
      peerName ??
      peerId ??
      '${socket.remoteAddress.address}:${socket.remotePort}';

  bool get isClosed => _closed;

  bool targetsPeer(String id) => expectedPeerId == id || claimedPeerId == id;

  void touch() {
    lastSeenAt = DateTime.now();
  }

  /// Sends one JSON line: plain during the handshake, sealed afterwards.
  bool sendJson(String jsonMessage) {
    if (_closed) return false;
    final session = keys;
    if (session == null) {
      try {
        socket.add(utf8.encode(jsonMessage));
        socket.add(const [10]);
        return true;
      } catch (_) {
        return false;
      }
    }
    final plain = utf8.encode(jsonMessage);
    if (_queuedSends == 0) return _writeSealed(session, plain);
    unawaited(_enqueueSend(() async => _writeSealed(session, plain)));
    return true;
  }

  /// Seals and writes pre-encoded frames (UTF-8 JSON lines, each ending in
  /// a newline) in order; [inBackground] seals them in an isolate.
  Future<bool> sendFrames(List<Uint8List> frames,
      {required bool inBackground}) {
    final session = keys;
    if (_closed || session == null) return Future<bool>.value(false);
    bool writeInline() {
      for (final frame in frames) {
        if (!_writeSealed(session, _withoutNewline(frame))) return false;
      }
      return true;
    }

    if (!inBackground && _queuedSends == 0) {
      return Future<bool>.value(writeInline());
    }
    return _enqueueSend(() async {
      if (!inBackground) return writeInline();
      final first = sendCounter;
      sendCounter += frames.length;
      final sealed = await compute(
        LanFrameCipher.sealBatch,
        LanSealRequest(key: session.send, firstCounter: first, frames: frames),
      );
      if (_closed) return false;
      try {
        for (final frame in sealed) {
          socket.add(frame);
        }
        return true;
      } catch (_) {
        return false;
      }
    });
  }

  Future<bool> _enqueueSend(Future<bool> Function() step) {
    _queuedSends++;
    final result = _sendTail
        .then<bool>((_) => _closed ? Future<bool>.value(false) : step())
        .catchError((Object _) => false)
        .whenComplete(() => _queuedSends--);
    _sendTail = result.then<void>((_) {});
    return result;
  }

  bool _writeSealed(LanSessionKeys session, List<int> plain) {
    if (_closed) return false;
    try {
      socket.add(LanFrameCipher.sealFrame(session.send, sendCounter++, plain));
      return true;
    } catch (_) {
      return false;
    }
  }

  static List<int> _withoutNewline(Uint8List frame) =>
      frame.isNotEmpty && frame.last == 10
          ? Uint8List.sublistView(frame, 0, frame.length - 1)
          : frame;

  void sendPing(String? deviceId) {
    if (_closed) return;
    lastPingAt = DateTime.now();
    sendJson(jsonEncode({
      'type': 'lan_ping',
      'id': deviceId,
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    }));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    handshakeTimer?.cancel();
    await subscription?.cancel();
    socket.destroy();
  }
}
