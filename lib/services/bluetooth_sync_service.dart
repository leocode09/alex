import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/sync_data.dart';
import 'cloud/cloud_sync_service.dart';
import 'cloud/shop_lan_key_service.dart';
import 'identity_label.dart';
import 'admin/install_id_service.dart';
import 'sync_frame_codec.dart';
import 'sync_message_utils.dart';
import 'sync_service.dart';

/// A phone paired with this one in Android's Bluetooth settings.
class BtDevice {
  const BtDevice({required this.name, required this.address});
  final String name;
  final String address;
}

/// Raw Bluetooth link (RFCOMM between paired phones). The Android side is
/// `BluetoothSync.kt`; tests use a fake.
abstract class BtTransport {
  /// connected {id, address, name, incoming}, data {id, data}, closed {id}.
  Stream<Map<String, Object?>> get events;
  Future<({bool available, bool enabled, bool listening})> state();
  Future<List<BtDevice>> bondedDevices();
  Future<bool> startServer();
  Future<void> stopServer();
  Future<int> connect(String address);
  Future<void> write(int id, Uint8List data);
  Future<void> close(int id);
  Future<void> openSettings();
}

class PlatformBtTransport implements BtTransport {
  static const MethodChannel _channel = MethodChannel('alex/bt_sync');
  static const EventChannel _events = EventChannel('alex/bt_sync/events');

  @override
  late final Stream<Map<String, Object?>> events = _events
      .receiveBroadcastStream()
      .map((e) => Map<String, Object?>.from(e as Map));

  @override
  Future<({bool available, bool enabled, bool listening})> state() async {
    final m = Map<String, Object?>.from(
        await _channel.invokeMethod<Map>('state') ?? const {});
    return (
      available: m['available'] == true,
      enabled: m['enabled'] == true,
      listening: m['listening'] == true,
    );
  }

  @override
  Future<List<BtDevice>> bondedDevices() async {
    final list = await _channel.invokeMethod<List>('bondedDevices') ?? const [];
    return [
      for (final raw in list)
        BtDevice(
          name: (raw as Map)['name']?.toString() ?? '',
          address: raw['address']?.toString() ?? '',
        ),
    ];
  }

  @override
  Future<bool> startServer() async =>
      await _channel.invokeMethod<bool>('startServer') ?? false;

  @override
  Future<void> stopServer() => _channel.invokeMethod('stopServer');

  @override
  Future<int> connect(String address) async =>
      (await _channel.invokeMethod<int>('connect', {'address': address}))!;

  @override
  Future<void> write(int id, Uint8List data) =>
      _channel.invokeMethod('write', {'id': id, 'data': data});

  @override
  Future<void> close(int id) => _channel.invokeMethod('close', {'id': id});

  @override
  Future<void> openSettings() => _channel.invokeMethod('openSettings');
}

/// Shop data sync over Bluetooth between paired phones, like LAN sharing
/// but without Wi-Fi.
///
/// While the shop is set ([setShop]) and Bluetooth is on, the phone
/// listens. [syncWith] connects to a paired phone; then, on both sides:
///  1. `bt_hello` (shop tag, device id, nonce) and `bt_proof` (HMAC of the
///     peer's nonce with the shop key, as LAN): a phone of another shop is
///     dropped, and the key and shop id never go on the air.
///  2. Each side sends what changed since the last sync with that phone
///     (everything the first time) as the LAN sync frames, then `bt_done`.
///  3. Each side imports what it got ([SyncService.importData], sliced so
///     the screen never freezes), answers `bt_ack`, and the link closes.
/// While the shop is set, every paired phone is synced on start and again
/// every [autoInterval]. That pass cannot be turned off. Imports reach the
/// cloud through the usual relay.
class BluetoothSyncService extends ChangeNotifier {
  factory BluetoothSyncService() => _instance;
  BluetoothSyncService._(this._transport,
      {Future<SyncData> Function(DateTime? since)? exporter,
      Future<SyncResult> Function(SyncData data)? importer,
      Future<String> Function()? deviceId,
      String Function()? deviceName,
      SharedPreferences? prefs})
      : _exporter = exporter,
        _importer = importer,
        _deviceIdSource = deviceId ?? InstallIdService.ensure,
        _deviceNameSource = deviceName,
        _prefsOverride = prefs;

  static final BluetoothSyncService _instance =
      BluetoothSyncService._(PlatformBtTransport());

  @visibleForTesting
  factory BluetoothSyncService.forTest(
    BtTransport transport, {
    required Future<SyncData> Function(DateTime? since) exporter,
    required Future<SyncResult> Function(SyncData data) importer,
    required String deviceId,
    String deviceName = 'Test phone',
  }) =>
      BluetoothSyncService._(transport,
          exporter: exporter,
          importer: importer,
          deviceId: () async => deviceId,
          deviceName: () => deviceName);

  static const Duration autoInterval = Duration(minutes: 3);
  static const Duration _linkTimeout = Duration(minutes: 5);
  static const Duration _deltaGrace = Duration(minutes: 2);
  static const String _peersKey = 'bt_sync_peers_v1';

  final BtTransport _transport;
  final Future<SyncData> Function(DateTime? since)? _exporter;
  final Future<SyncResult> Function(SyncData data)? _importer;
  final Future<String> Function() _deviceIdSource;
  final String Function()? _deviceNameSource;
  final SharedPreferences? _prefsOverride;

  StreamSubscription<Map<String, Object?>>? _eventsSub;
  final Map<int, _BtLink> _links = {};
  Timer? _autoTimer;
  String? _shopKey;
  String? _deviceId;
  bool _listening = false;
  bool _autoRunning = false;
  final Map<String, _BtPeer> _peers = {};
  final List<String> _logs = [];
  String? _lastError;
  final Set<String> _syncing = {};

  bool get isEnabled => _shopKey != null;
  bool get isListening => _listening;
  String? get lastError => _lastError;
  List<String> get logs => List.unmodifiable(_logs);
  bool isSyncing(String address) => _syncing.contains(address);

  /// When this phone last synced with the paired phone at [address].
  DateTime? lastSyncedWith(String address) => _peers[address]?.lastSyncAt;

  Future<SharedPreferences> _prefs() async =>
      _prefsOverride ?? await SharedPreferences.getInstance();

  String get _deviceName =>
      _deviceNameSource?.call() ??
      (IdentityLabel.current.trim().isEmpty ? 'Phone' : IdentityLabel.current);

  /// Called by the sync coordinator with the shop LAN sharing is allowed
  /// for (null: not allowed, stop).
  Future<void> setShop(String? shopId) async {
    final key = shopId == null ? null : ShopLanKeyService.keyForShop(shopId);
    if (key == _shopKey) return;
    _shopKey = key;
    if (key == null) {
      await _stop();
    } else {
      await _start();
    }
    notifyListeners();
  }

  Future<void> _start() async {
    _deviceId ??= await _deviceIdSource();
    await _loadPeers();
    _eventsSub ??= _transport.events.listen(_onEvent, onError: (_) {});
    await startListening();
    // Sync now, then keep going. The pass is part of being on: a saved
    // "auto off" preference must not stop it.
    await _autoRun();
    _autoTimer?.cancel();
    _autoTimer = Timer.periodic(autoInterval, (_) => unawaited(_autoRun()));
  }

  Future<void> _stop() async {
    _autoTimer?.cancel();
    _autoTimer = null;
    for (final link in _links.values.toList()) {
      await _closeLink(link);
    }
    if (_listening) {
      try {
        await _transport.stopServer();
      } catch (_) {}
      _listening = false;
    }
  }

  /// Starts listening for paired phones (needs Bluetooth on and, on
  /// Android 12+, the nearby devices permission). Safe to call again.
  Future<bool> startListening() async {
    if (_shopKey == null) return false;
    try {
      _listening = await _transport.startServer();
      if (_listening) _lastError = null;
    } catch (e) {
      _listening = false;
      _lastError = _plain(e);
    }
    notifyListeners();
    return _listening;
  }

  Future<({bool available, bool enabled, bool listening})> adapterState() =>
      _transport.state();

  Future<List<BtDevice>> pairedPhones() async {
    try {
      return await _transport.bondedDevices();
    } catch (e) {
      _lastError = _plain(e);
      notifyListeners();
      return const [];
    }
  }

  Future<void> openBluetoothSettings() => _transport.openSettings();

  /// Syncs both ways with the paired phone at [address]. Completes when the
  /// exchange ends; true when both sides imported.
  ///
  /// [quiet] is for the always-on pass trying a paired device that has never
  /// synced (a headset, a printer). A miss there must not cover the status
  /// line; a phone this shop has synced before still reports the failure.
  Future<bool> syncWith(BtDevice device, {bool quiet = false}) async {
    if (_shopKey == null) {
      _log('Bluetooth sync is off: this phone is not in a shop yet.');
      return false;
    }
    if (!_syncing.add(device.address)) return false;
    notifyListeners();
    try {
      if (!quiet) _log('Connecting to ${device.name}...');
      final int id;
      try {
        id = await _transport.connect(device.address);
      } catch (e) {
        if (!quiet) {
          _lastError = 'Could not reach ${device.name}. Is ALEX open on it, '
              'with Bluetooth on? (${_plain(e)})';
          _log(_lastError!);
        }
        return false;
      }
      final link = _links[id] ??
          _openLink(id, address: device.address, name: device.name);
      return await link.finished.future;
    } finally {
      _syncing.remove(device.address);
      notifyListeners();
    }
  }

  Future<void> _autoRun() async {
    if (_autoRunning || _shopKey == null) return;
    _autoRunning = true;
    try {
      if (!_listening) {
        await startListening();
        if (!_listening || _shopKey == null) return;
      }
      final known = _peers.values.map((p) => p.address).toSet();
      final devices = <BtDevice>[
        for (final peer in _peers.values)
          BtDevice(name: peer.name, address: peer.address),
      ];
      try {
        for (final device in await _transport.bondedDevices()) {
          if (_shopKey == null) return;
          if (!known.contains(device.address)) devices.add(device);
        }
      } catch (_) {}
      for (final device in devices) {
        if (_shopKey == null) return;
        if (_syncing.contains(device.address)) continue;
        if (_links.values.any((l) => l.address == device.address)) continue;
        await syncWith(device, quiet: !known.contains(device.address));
      }
    } finally {
      _autoRunning = false;
    }
  }

  // ---------------------------------------------------------------- links

  _BtLink _openLink(int id, {required String address, required String name}) {
    final link = _BtLink(id: id, address: address, name: name);
    _links[id] = link;
    link.timeout = Timer(_linkTimeout, () {
      _log('Sync with ${link.name} timed out.');
      unawaited(_closeLink(link));
    });
    unawaited(_sendJson(link, {
      'type': 'bt_hello',
      'id': _deviceId,
      'name': _deviceName,
      'tag': ShopLanKeyService.tagFor(_shopKey!),
      'nonce': link.nonce,
    }));
    return link;
  }

  void _onEvent(Map<String, Object?> event) {
    final id = event['id'];
    if (id is! int) return;
    switch (event['type']) {
      case 'connected':
        if (_shopKey == null) {
          unawaited(_transport.close(id));
          return;
        }
        _links[id] ??= _openLink(
          id,
          address: event['address']?.toString() ?? '',
          name: event['name']?.toString() ?? 'Phone',
        );
      case 'data':
        final link = _links[id];
        final data = event['data'];
        if (link == null || data is! Uint8List) return;
        _onBytes(link, data);
      case 'closed':
        final link = _links.remove(id);
        if (link != null) _finish(link);
    }
  }

  void _onBytes(_BtLink link, Uint8List bytes) {
    var start = 0;
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] != 10) continue;
      link.pending.add(Uint8List.sublistView(bytes, start, i));
      final line = utf8.decode(link.pending.takeBytes(), allowMalformed: true);
      start = i + 1;
      if (line.isNotEmpty) link.lines.add(line);
    }
    if (start < bytes.length) {
      link.pending.add(Uint8List.sublistView(bytes, start));
    }
    if (link.pending.length > SyncMessageUtils.maxFramePayloadBytes * 2) {
      _log('Dropped an oversized Bluetooth frame from ${link.name}.');
      unawaited(_closeLink(link));
      return;
    }
    _drain(link);
  }

  /// Handles received lines one at a time, in order.
  void _drain(_BtLink link) {
    if (link.draining) return;
    link.draining = true;
    unawaited(() async {
      try {
        while (link.lines.isNotEmpty && !link.closed) {
          await _onLine(link, link.lines.removeAt(0));
        }
      } catch (e) {
        _log('Bluetooth sync with ${link.name} failed: ${_plain(e)}');
        await _closeLink(link);
      } finally {
        link.draining = false;
      }
    }());
  }

  Future<void> _onLine(_BtLink link, String line) async {
    // Control lines are small; sync frames can be large.
    if (line.length < 4096 && line.startsWith('{"type":"bt_')) {
      final msg = jsonDecode(line) as Map<String, dynamic>;
      switch (msg['type']) {
        case 'bt_hello':
          if (msg['tag'] != ShopLanKeyService.tagFor(_shopKey!)) {
            _log('${link.name} belongs to another shop: not synced.');
            await _sendJson(link, {'type': 'bt_reject'});
            await _closeLink(link);
            return;
          }
          link.peerId = msg['id']?.toString();
          final name = msg['name']?.toString();
          if (name != null && name.trim().isNotEmpty) link.name = name.trim();
          await _sendJson(link, {
            'type': 'bt_proof',
            'proof': ShopLanKeyService.proofFor(
                _shopKey!, msg['nonce']?.toString() ?? '', _deviceId!),
          });
        case 'bt_proof':
          final peerId = link.peerId;
          if (peerId == null ||
              msg['proof'] !=
                  ShopLanKeyService.proofFor(_shopKey!, link.nonce, peerId)) {
            _log('${link.name} could not prove it is in this shop.');
            await _closeLink(link);
            return;
          }
          link.verified = true;
          await _sendOurData(link);
        case 'bt_reject':
          _lastError = '${link.name} belongs to another shop.';
          _log(_lastError!);
          await _closeLink(link);
        case 'bt_done':
          if (!link.verified) return;
          final ok = await link.imports && !link.importFailed;
          link.importOk = ok;
          await _sendJson(link, {'type': 'bt_ack', 'ok': ok});
          link.ackSent = true;
          await _maybeComplete(link);
        case 'bt_ack':
          link.peerOk = msg['ok'] == true;
          link.ackReceived = true;
          await _maybeComplete(link);
      }
      return;
    }
    if (!link.verified) return;
    final parsed = line.length > 32 * 1024
        ? await compute(SyncFrameCodec.parseInbound, line)
        : SyncFrameCodec.parseInbound(line);
    var data = parsed.syncData;
    final chunk = parsed.chunkEnvelope;
    if (chunk != null) {
      final assembly = link.assembler.addEnvelope(chunk);
      if (assembly.hasError) {
        _log('Dropped a sync part from ${link.name}: ${assembly.error}');
        link.importFailed = true;
        return;
      }
      if (!assembly.isComplete || assembly.payload == null) return;
      data = (await compute(SyncFrameCodec.parseInbound, assembly.payload!))
          .syncData;
    }
    if (data == null) return;
    final batch = data;
    link.received += _countOf(batch);
    link.imports = link.imports.then((ok) async {
      if (!batch.hasContent) return ok;
      final result =
          await (_importer?.call(batch) ?? SyncService().importData(batch));
      if (result.success && result.changed && _importer == null) {
        CloudSyncService().triggerSync(reason: 'bluetooth_import');
      }
      return ok && result.success;
    });
  }

  Future<void> _sendOurData(_BtLink link) async {
    final peerKey = link.address;
    final last = _peers[peerKey]?.lastSyncAt;
    final since = last?.subtract(_deltaGrace);
    link.exportStartedAt = DateTime.now();
    final exported = await (_exporter?.call(since) ??
        (since == null
            ? SyncService().exportAllData()
            : SyncService().exportChangedSince(since)));
    final data = exported.copyWith(deviceId: _deviceId);
    link.sent = _countOf(data);
    if (data.hasContent) {
      final result = await compute(
        SyncFrameCodec.buildOutboundFrames,
        OutboundFrameRequest(
          data: data,
          messageId: SyncMessageUtils.nextMessageId(_deviceId!),
          fromName: _deviceName,
          sentAtIso: DateTime.now().toIso8601String(),
          maxFrameBytes: SyncMessageUtils.maxFramePayloadBytes,
          maxTotalBytes: SyncMessageUtils.maxAssembledPayloadBytes,
          chunkRawBytes: SyncMessageUtils.chunkRawBytes,
        ),
      );
      if (result.error != null) {
        _log(result.error!);
      } else {
        for (final frame in result.frames) {
          if (link.closed) return;
          await _transport.write(link.id, frame);
        }
      }
    }
    await _sendJson(link, {'type': 'bt_done'});
  }

  Future<void> _maybeComplete(_BtLink link) async {
    if (!link.ackSent || !link.ackReceived) return;
    final both = link.importOk && link.peerOk;
    if (link.peerOk) {
      final started = link.exportStartedAt ?? DateTime.now();
      _peers[link.address] = _BtPeer(
        address: link.address,
        name: link.name,
        lastSyncAt: started,
      );
      await _savePeers();
    }
    _log(both
        ? 'Synced with ${link.name}: received ${link.received}, '
            'sent ${link.sent}.'
        : 'Sync with ${link.name} was not complete; it will retry.');
    if (both) _lastError = null;
    link.success = both;
    await _closeLink(link);
  }

  Future<void> _sendJson(_BtLink link, Map<String, Object?> msg) async {
    if (link.closed) return;
    try {
      await _transport.write(
          link.id, Uint8List.fromList(utf8.encode('${jsonEncode(msg)}\n')));
    } catch (e) {
      _log('Bluetooth link to ${link.name} dropped: ${_plain(e)}');
      await _closeLink(link);
    }
  }

  Future<void> _closeLink(_BtLink link) async {
    if (link.closed) return;
    link.closed = true;
    _links.remove(link.id);
    try {
      await _transport.close(link.id);
    } catch (_) {}
    _finish(link);
  }

  void _finish(_BtLink link) {
    link.closed = true;
    link.timeout?.cancel();
    if (!link.finished.isCompleted) link.finished.complete(link.success);
    notifyListeners();
  }

  // ---------------------------------------------------------------- store

  Future<void> _loadPeers() async {
    final prefs = await _prefs();
    final raw = prefs.getString(_peersKey);
    if (raw == null) return;
    try {
      for (final e in jsonDecode(raw) as List) {
        final m = e as Map<String, dynamic>;
        final at = DateTime.tryParse(m['lastSyncAt']?.toString() ?? '');
        final address = m['address']?.toString();
        if (address == null) continue;
        _peers[address] = _BtPeer(
          address: address,
          name: m['name']?.toString() ?? address,
          lastSyncAt: at,
        );
      }
    } catch (_) {}
  }

  Future<void> _savePeers() async {
    (await _prefs()).setString(
      _peersKey,
      jsonEncode([
        for (final p in _peers.values)
          {
            'address': p.address,
            'name': p.name,
            'lastSyncAt': p.lastSyncAt?.toIso8601String(),
          },
      ]),
    );
  }

  void _log(String message) {
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    _logs.insert(0, '${two(t.hour)}:${two(t.minute)}  $message');
    if (_logs.length > 40) _logs.removeLast();
    notifyListeners();
  }

  static String _plain(Object e) =>
      e is PlatformException ? (e.message ?? e.code) : e.toString();

  static int _countOf(SyncData d) =>
      d.products.length +
      d.categories.length +
      d.customers.length +
      d.employees.length +
      d.expenses.length +
      d.sales.length +
      d.stores.length +
      d.inventoryMovements.length +
      d.customerCreditEntries.length +
      d.customerPayments.length;
}

class _BtPeer {
  _BtPeer({required this.address, required this.name, this.lastSyncAt});
  final String address;
  final String name;
  final DateTime? lastSyncAt;
}

class _BtLink {
  _BtLink({required this.id, required this.address, required this.name});
  final int id;
  final String address;
  String name;
  final String nonce = ShopLanKeyService.newNonce();
  final BytesBuilder pending = BytesBuilder(copy: false);
  final List<String> lines = [];
  final SyncChunkAssembler assembler = SyncChunkAssembler();
  final Completer<bool> finished = Completer<bool>();
  Future<bool> imports = Future<bool>.value(true);
  Timer? timeout;
  String? peerId;
  DateTime? exportStartedAt;
  bool draining = false;
  bool verified = false;
  bool closed = false;
  bool ackSent = false;
  bool ackReceived = false;
  bool importOk = false;
  bool peerOk = false;
  bool importFailed = false;
  bool success = false;
  int received = 0;
  int sent = 0;
}
