import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/sync_data.dart';
import 'admin/install_id_service.dart';
import 'cloud/cloud_sync_service.dart';
import 'cloud/shop_lan_key_service.dart';
import 'identity_label.dart';
import 'lan_sync_service.dart';
import 'peer_import_batcher.dart';
import 'printer_service.dart';
import 'sync_frame_codec.dart';
import 'sync_message_utils.dart';
import 'sync_service.dart';

/// What a paired Bluetooth device says it is (its Bluetooth major device
/// class). Shop sync dials only phones and computers: printers, keyboards,
/// mice, headsets and watches cannot run ALEX.
enum BtDeviceKind {
  phone,
  computer,
  printer,
  keyboardOrMouse,
  audio,
  wearable,
  other,
  unknown;

  /// From Android's `BluetoothClass.Device.Major` value (-1: no class).
  static BtDeviceKind fromMajorClass(int major) => switch (major) {
        < 0 => unknown,
        0x0100 => computer,
        0x0200 => phone,
        0x0400 => audio,
        0x0500 => keyboardOrMouse,
        0x0600 => printer,
        0x0700 => wearable,
        _ => other,
      };
}

/// A device paired with this one in Android's Bluetooth settings.
class BtDevice {
  const BtDevice({
    required this.name,
    required this.address,
    this.majorClass = -1,
    this.type = 0,
  });

  final String name;
  final String address;

  /// Android's `BluetoothClass` major device class, -1 when unknown.
  final int majorClass;

  /// Android's device type: 0 unknown, 1 classic, 2 low energy only, 3 dual.
  final int type;

  static const int typeLowEnergyOnly = 2;

  BtDeviceKind get kind => BtDeviceKind.fromMajorClass(majorClass);

  /// Whether ALEX may run on it: a phone or a computer (Android tablets
  /// report as computers) with classic Bluetooth. A device that gives no
  /// class is tried as well. Low-energy-only devices (most receipt
  /// printers, tags, bands) cannot hold the sync link.
  bool get mayRunAlex =>
      type != typeLowEnergyOnly &&
      (kind == BtDeviceKind.phone ||
          kind == BtDeviceKind.computer ||
          kind == BtDeviceKind.unknown);
}

/// Raw Bluetooth link (RFCOMM between paired phones). The Android side is
/// `BluetoothSync.kt`; tests use a fake.
abstract class BtTransport {
  /// connected {id, address, name, incoming}, data {id, data}, closed {id},
  /// adapter {on}, server_closed.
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
          majorClass: (raw['major'] as num?)?.toInt() ?? -1,
          type: (raw['type'] as num?)?.toInt() ?? 0,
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
/// but without Wi-Fi. Always on while the shop is set ([setShop]).
///
/// The phone listens, and every [tickInterval] it dials each paired phone
/// or computer it has no link with ([pairedDevices]: printers, keyboards,
/// mice, headsets, the receipt printer ALEX prints to and other devices
/// that cannot run ALEX are left out). A phone that does not answer is
/// tried less often ([retryDelay]). On each link:
///  1. `bt_hello` (protocol version, shop tag, device id, nonce) and
///     `bt_proof` (HMAC of the peer's nonce with the shop key, as LAN): a
///     phone of another shop is dropped, and the key and shop id never go
///     on the air.
///  2. Each side sends what changed since its last sync with that phone
///     (everything the first time) as the LAN sync frames, then `bt_done`.
///     The other imports ([SyncService.importData], sliced so the screen
///     never freezes) and answers `bt_ack`.
///  3. Between two phones of version 2 the link then stays open: each
///     change on this phone ([triggerSync], debounced) goes out as another
///     round of frames and `bt_done`, and what a phone imports from one
///     link is passed on to its other links, so phones paired in a chain
///     reach each other. Several phones can be linked at once. Older
///     phones (version 1) close after step 2 and are synced again every
///     [legacyInterval].
/// When two phones dial each other at once, both keep the link dialled by
/// the phone with the smaller id. A link that drops is dialled again within
/// seconds, and soon after Bluetooth comes back on. Imports reach the cloud
/// and LAN peers through their usual relays.
class BluetoothSyncService extends ChangeNotifier {
  factory BluetoothSyncService() => _instance;
  BluetoothSyncService._(this._transport,
      {Future<SyncData> Function(DateTime? since)? exporter,
      Future<SyncResult> Function(SyncData data)? importer,
      Future<String> Function()? deviceId,
      String Function()? deviceName,
      Future<Set<String>> Function()? excludedAddresses,
      SharedPreferences? prefs})
      : _exporter = exporter,
        _importer = importer,
        _deviceIdSource = deviceId ?? InstallIdService.ensure,
        _deviceNameSource = deviceName,
        _excludedSource = excludedAddresses ?? _printerAddresses,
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
    Set<String> excludedAddresses = const {},
  }) =>
      BluetoothSyncService._(transport,
          exporter: exporter,
          importer: importer,
          deviceId: () async => deviceId,
          deviceName: () => deviceName,
          excludedAddresses: () async => excludedAddresses);

  /// Version 2 keeps links open and passes imports on; version 1 (ALEX
  /// 1.0.25 to 1.0.29) syncs once per link.
  static const int protocolVersion = 2;

  /// How often paired phones without a link are dialled.
  static const Duration tickInterval = Duration(seconds: 30);

  /// How often a phone that only speaks version 1 is synced again.
  static const Duration legacyInterval = Duration(minutes: 3);

  /// Changes made within this window go out together (tests shorten it).
  static Duration pushDebounce = const Duration(milliseconds: 1500);

  /// An open link sends a tiny ping this often, so a dead link is noticed.
  static const Duration pingInterval = Duration(minutes: 2);

  // Generous: a big shop's first exchange (thousands of records, imported
  // in slices) can take minutes over Bluetooth. A link that really died is
  // noticed sooner, by its socket.
  static const Duration _firstRoundTimeout = Duration(minutes: 15);
  static const Duration _ackTimeout = Duration(minutes: 10);
  /// How soon a dropped link is dialled again (tests shorten it).
  static Duration reconnectDelay = const Duration(seconds: 5);
  static const Duration _retryRoundDelay = Duration(seconds: 30);
  static const Duration _deltaGrace = Duration(minutes: 2);
  static const Duration _liveGrace = Duration(seconds: 10);
  static const Duration _peerSaveDelay = Duration(seconds: 30);
  static const int _maxQueuedRelays = 200;
  static const String _peersKey = 'bt_sync_peers_v1';

  final BtTransport _transport;
  final Future<SyncData> Function(DateTime? since)? _exporter;
  final Future<SyncResult> Function(SyncData data)? _importer;
  final Future<String> Function() _deviceIdSource;
  final String Function()? _deviceNameSource;
  final Future<Set<String>> Function() _excludedSource;
  final SharedPreferences? _prefsOverride;

  StreamSubscription<Map<String, Object?>>? _eventsSub;
  final Map<int, _BtLink> _links = {};
  final Map<String, _BtPeer> _peers = {};
  final Map<String, _Retry> _retries = {};
  final Set<String> _dialing = {};
  Timer? _tickTimer;
  Timer? _soonTimer;
  Timer? _pushTimer;
  Timer? _peerSaveTimer;
  String? _shopKey;
  String? _deviceId;
  bool _listening = false;
  bool _ticking = false;
  bool _tickAgain = false;
  bool _peersLoaded = false;
  final List<String> _logs = [];
  String? _lastError;

  bool get isEnabled => _shopKey != null;
  bool get isListening => _listening;
  String? get lastError => _lastError;
  List<String> get logs => List.unmodifiable(_logs);

  /// Whether a sync with [address] is running (connecting, first exchange,
  /// or changes on their way).
  bool isSyncing(String address) {
    if (_dialing.contains(address)) return true;
    final link = _linkTo(address);
    return link != null && (!link.live || link.pushing);
  }

  /// Whether this phone holds an open link with [address], which sends
  /// changes as they happen.
  bool isConnected(String address) => _linkTo(address)?.live ?? false;

  /// How many phones are linked right now.
  int get connectedCount => _links.values.where((l) => l.live).length;

  /// When this phone last got changes through to the phone at [address].
  DateTime? lastSyncedWith(String address) => _peers[address]?.lastSyncAt;

  Future<SharedPreferences> _prefs() async =>
      _prefsOverride ?? await SharedPreferences.getInstance();

  String get _deviceName =>
      _deviceNameSource?.call() ??
      (IdentityLabel.current.trim().isEmpty ? 'Phone' : IdentityLabel.current);

  static Future<Set<String>> _printerAddresses() async {
    final printer = await PrinterService.rememberedPrinterAddress();
    return {if (printer != null) printer};
  }

  /// Called by the sync coordinator with the shop LAN sharing is allowed
  /// for (null: not allowed, stop).
  Future<void> setShop(String? shopId) async {
    final key = shopId == null ? null : ShopLanKeyService.keyForShop(shopId);
    if (key == _shopKey) return;
    final wasOn = _shopKey != null;
    _shopKey = null;
    if (wasOn) await _stop();
    _shopKey = key;
    if (key != null) await _start();
    notifyListeners();
  }

  Future<void> _start() async {
    _deviceId ??= await _deviceIdSource();
    await _loadPeers();
    _eventsSub ??= _transport.events.listen(_onEvent, onError: (_) {});
    _tickTimer?.cancel();
    _tickTimer = Timer.periodic(tickInterval, (_) => unawaited(_tick()));
    await _tick();
  }

  Future<void> _stop() async {
    _tickTimer?.cancel();
    _tickTimer = null;
    _soonTimer?.cancel();
    _soonTimer = null;
    _pushTimer?.cancel();
    _pushTimer = null;
    for (final link in _links.values.toList()) {
      link.dropped = true;
      await _closeLink(link);
    }
    _retries.clear();
    if (_listening) {
      try {
        await _transport.stopServer();
      } catch (_) {}
      _listening = false;
    }
    await _flushPeers();
  }

  /// Starts listening for paired phones (needs Bluetooth on and, on
  /// Android 12+, the nearby devices permission). Safe to call again.
  Future<bool> startListening() async {
    if (_shopKey == null) return false;
    final before = (_listening, _lastError);
    try {
      _listening = await _transport.startServer();
      if (_listening && _lastError != null && _links.isEmpty) {
        _lastError = null;
      }
    } catch (e) {
      _listening = false;
      _lastError = _plain(e);
    }
    if ((_listening, _lastError) != before) notifyListeners();
    return _listening;
  }

  Future<({bool available, bool enabled, bool listening})> adapterState() =>
      _transport.state();

  /// The paired devices: [phones] are the phones and computers this phone
  /// syncs with (any device synced before counts, whatever its class);
  /// [leftOut] are the rest (printers, keyboards, mice, headsets, watches,
  /// and the receipt printer ALEX prints to).
  Future<({List<BtDevice> phones, List<BtDevice> leftOut})>
      pairedDevices() async {
    final List<BtDevice> bonded;
    try {
      bonded = await _transport.bondedDevices();
    } catch (e) {
      _lastError = _plain(e);
      notifyListeners();
      return (phones: const <BtDevice>[], leftOut: const <BtDevice>[]);
    }
    Set<String> excluded;
    try {
      excluded = {for (final a in await _excludedSource()) a.toUpperCase()};
    } catch (_) {
      excluded = const {};
    }
    final synced = <BtDevice>[];
    final others = <BtDevice>[];
    final leftOut = <BtDevice>[];
    for (final device in bonded) {
      if (device.address.isEmpty ||
          excluded.contains(device.address.toUpperCase())) {
        leftOut.add(device);
      } else if (_peers.containsKey(device.address)) {
        synced.add(device);
      } else if (device.mayRunAlex) {
        others.add(device);
      } else {
        leftOut.add(device);
      }
    }
    return (phones: [...synced, ...others], leftOut: leftOut);
  }

  /// The paired phones and computers this phone syncs with.
  Future<List<BtDevice>> pairedPhones() async => (await pairedDevices()).phones;

  Future<void> openBluetoothSettings() => _transport.openSettings();

  /// Syncs both ways with [device] now: over its open link, or by
  /// connecting. Completes when the exchange ends; true when the other
  /// phone took this phone's changes (and, on a new link, both imported).
  Future<bool> syncWith(BtDevice device) async {
    if (_shopKey == null) {
      _log('Bluetooth sync is off: this phone is not in a shop yet.');
      return false;
    }
    final open = _linkTo(device.address);
    if (open != null) {
      if (open.live) return _requestPush(open);
      return open.firstRound.future;
    }
    _retries.remove(device.address);
    final link = await _dial(device, manual: true);
    if (link == null) return false;
    return link.firstRound.future;
  }

  /// Sends this phone's changes to every linked phone, debounced by
  /// [pushDebounce]. Never connects; a no-op while off.
  void triggerSync({String reason = 'update'}) {
    if (_shopKey == null) return;
    _pushTimer?.cancel();
    _pushTimer = Timer(pushDebounce, () {
      _pushTimer = null;
      for (final link in _links.values.toList()) {
        if (link.verified && link.peerVersion >= 2) {
          unawaited(_requestPush(link));
        }
      }
    });
  }

  /// When ALEX next dials a paired device that did not answer
  /// [failures] times in a row: soon for a phone synced before, rarely for
  /// a device that never answered (a phone without ALEX).
  @visibleForTesting
  static Duration retryDelay(int failures, {required bool knownPeer}) {
    final base =
        knownPeer ? const Duration(seconds: 30) : const Duration(minutes: 3);
    final cap = knownPeer ? const Duration(minutes: 5) : const Duration(hours: 1);
    final shift = (failures - 1).clamp(0, 10);
    final delay = base * (1 << shift);
    return delay > cap ? cap : delay;
  }

  // -------------------------------------------------------------- dialling

  Future<void> _tick() async {
    if (_shopKey == null) return;
    if (_ticking) {
      _tickAgain = true;
      return;
    }
    _ticking = true;
    try {
      do {
        _tickAgain = false;
        await _dialDue();
      } while (_tickAgain && _shopKey != null);
    } finally {
      _ticking = false;
    }
  }

  void _tickSoon(Duration delay) {
    if (_shopKey == null) return;
    _soonTimer?.cancel();
    _soonTimer = Timer(delay, () {
      _soonTimer = null;
      unawaited(_tick());
    });
  }

  Future<void> _dialDue() async {
    if (!await startListening()) return;
    final devices = (await pairedDevices()).phones;
    for (final device in devices) {
      if (_shopKey == null) return;
      final address = device.address;
      if (_linkTo(address) != null || _dialing.contains(address)) continue;
      final retry = _retries[address];
      if (retry != null && DateTime.now().isBefore(retry.nextAt)) continue;
      await _dial(device, manual: false);
    }
  }

  /// Connects to [device]; the link then runs on its own. Completes once
  /// connected (with the link) or failed (null).
  Future<_BtLink?> _dial(BtDevice device, {required bool manual}) async {
    final address = device.address;
    if (!_dialing.add(address)) return null;
    notifyListeners();
    try {
      if (manual) _log('Connecting to ${device.name}...');
      final int id;
      try {
        id = await _transport.connect(address);
      } catch (e) {
        final known = _peers.containsKey(address);
        final failures = _failed(address);
        if (manual) {
          _lastError = 'Could not reach ${device.name}. Is ALEX open on it, '
              'with Bluetooth on? (${_plain(e)})';
          _log(_lastError!);
        } else if (known && failures == 1) {
          _log('${device.name} is out of reach. ALEX keeps trying.');
        }
        return null;
      }
      if (_shopKey == null) {
        unawaited(_transport.close(id).catchError((_) {}));
        return null;
      }
      return _links[id] ??
          _openLink(id, address: address, name: device.name, outgoing: true);
    } finally {
      _dialing.remove(address);
      notifyListeners();
    }
  }

  int _failed(String address) {
    final failures = (_retries[address]?.failures ?? 0) + 1;
    _retries[address] = _Retry(
      failures,
      DateTime.now().add(
          retryDelay(failures, knownPeer: _peers.containsKey(address))),
    );
    return failures;
  }

  _BtLink? _linkTo(String address) {
    for (final link in _links.values) {
      if (!link.closed && link.address == address) return link;
    }
    return null;
  }

  // ---------------------------------------------------------------- links

  _BtLink _openLink(
    int id, {
    required String address,
    required String name,
    required bool outgoing,
  }) {
    final link =
        _BtLink(id: id, address: address, name: name, outgoing: outgoing);
    _links[id] = link;
    link.timeout = Timer(_firstRoundTimeout, () {
      if (link.live) return;
      _log('Sync with ${link.name} timed out.');
      unawaited(_closeLink(link));
    });
    unawaited(_sendJson(link, {
      'type': 'bt_hello',
      'v': protocolVersion,
      'id': _deviceId,
      'name': _deviceName,
      'tag': ShopLanKeyService.tagFor(_shopKey!),
      'nonce': link.nonce,
    }));
    notifyListeners();
    return link;
  }

  void _onEvent(Map<String, Object?> event) {
    switch (event['type']) {
      case 'adapter':
        if (event['on'] == true) {
          // Bluetooth is back: try every phone again at once.
          _retries.clear();
          _tickSoon(const Duration(seconds: 2));
        } else {
          _listening = false;
          notifyListeners();
        }
        return;
      case 'server_closed':
        _listening = false;
        notifyListeners();
        _tickSoon(reconnectDelay);
        return;
    }
    final id = event['id'];
    if (id is! int) return;
    switch (event['type']) {
      case 'connected':
        if (_shopKey == null) {
          unawaited(_transport.close(id).catchError((_) {}));
          return;
        }
        _links[id] ??= _openLink(
          id,
          address: event['address']?.toString() ?? '',
          name: event['name']?.toString() ?? 'Phone',
          outgoing: event['incoming'] != true,
        );
      case 'data':
        final link = _links[id];
        final data = event['data'];
        if (link == null || data is! Uint8List) return;
        _onBytes(link, data);
      case 'closed':
        final link = _links.remove(id);
        if (link == null) return;
        if (link.draining || link.lines.isNotEmpty) {
          // Lines that came before the close (the last ack) still count.
          link.remoteClosed = true;
          _drain(link);
        } else {
          _finish(link);
        }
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
        if (link.remoteClosed) _finish(link);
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
          link.peerVersion = (msg['v'] as num?)?.toInt() ?? 1;
          final name = msg['name']?.toString();
          if (name != null && name.trim().isNotEmpty) link.name = name.trim();
          if (_dropDuplicate(link)) return;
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
          unawaited(_requestPush(link));
        case 'bt_reject':
          _lastError = '${link.name} belongs to another shop.';
          _log(_lastError!);
          await _closeLink(link);
        case 'bt_done':
          if (!link.verified) return;
          final ok = await link.imports && !link.importFailed;
          final received = link.received;
          link
            ..imports = Future<bool>.value(true)
            ..importFailed = false
            ..received = 0;
          await _sendJson(link, {'type': 'bt_ack', 'ok': ok, 'r': msg['r']});
          if (!link.gotFirstDone) {
            link
              ..gotFirstDone = true
              ..importOk = ok
              ..firstReceived = received;
            await _maybeLive(link);
          } else if (received > 0) {
            _log(ok
                ? 'Received $received changes from ${link.name}.'
                : 'Changes from ${link.name} were not all saved; they '
                    'come again.');
          }
        case 'bt_ack':
          await _onAck(link, msg['ok'] == true);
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
    if (!batch.hasContent) return;
    // Started now, not after the previous batch: while ALEX is idle in the
    // background the batches of a round are gathered into one import
    // (PeerImportBatcher), and imports keep their order anyway.
    final importing =
        (_importer?.call(batch) ?? PeerImportBatcher.instance.import(batch))
            .catchError((Object e) =>
                SyncResult(success: false, message: 'Sync failed: $e'));
    link.imports = link.imports.then((ok) async {
      final result = await importing;
      if (result.success && result.changed) {
        if (_importer == null) {
          CloudSyncService().triggerSync(reason: 'bluetooth_import');
          LanSyncService().triggerSync(reason: 'bluetooth_import');
        }
        _relay(batch, from: link);
      }
      return ok && result.success;
    });
  }

  /// Two phones that dial each other at once get two links. Both phones
  /// keep the one dialled by the phone with the smaller id (the newer one
  /// when the same phone dialled twice: it dropped the older). True when
  /// [link] itself was dropped.
  bool _dropDuplicate(_BtLink link) {
    if (link.peerVersion < 2 || link.peerId == null) return false;
    for (final other in _links.values.toList()) {
      if (identical(other, link) ||
          other.closed ||
          other.peerVersion < 2 ||
          other.peerId != link.peerId) {
        continue;
      }
      final mine = _initiatorOf(link);
      final theirs = _initiatorOf(other);
      final keepLink = mine == theirs ? true : mine.compareTo(theirs) < 0;
      final loser = keepLink ? other : link;
      loser.dropped = true;
      unawaited(_closeLink(loser));
      if (identical(loser, link)) return true;
    }
    return false;
  }

  String _initiatorOf(_BtLink link) =>
      link.outgoing ? (_deviceId ?? '') : (link.peerId ?? '');

  /// Passes what [from] sent on to the other linked phones.
  void _relay(SyncData batch, {required _BtLink from}) {
    for (final link in _links.values.toList()) {
      if (identical(link, from) ||
          link.closed ||
          !link.verified ||
          link.peerVersion < 2 ||
          (link.peerId != null && link.peerId == from.peerId)) {
        continue;
      }
      link.relays.add(batch);
      if (link.relays.length > _maxQueuedRelays) link.relays.removeAt(0);
      unawaited(_requestPush(link));
    }
  }

  /// Sends a round of changes on [link] (or, while one is on its way, one
  /// more right after it). Completes with the other phone's answer.
  Future<bool> _requestPush(_BtLink link) {
    if (link.closed || !link.verified) return Future<bool>.value(false);
    if (link.sentFirst && link.peerVersion < 2) {
      return Future<bool>.value(link.peerOk);
    }
    if (link.pushing) {
      return (link.again ??= Completer<bool>()).future;
    }
    final done = Completer<bool>();
    unawaited(_runPush(link, done));
    return done.future;
  }

  Future<void> _runPush(_BtLink link, Completer<bool> done) async {
    link.pushing = true;
    link.ackWaiter = done;
    final first = !link.sentFirst;
    link.sentFirst = true;
    notifyListeners();
    try {
      final sent = await _sendRound(link, first: first);
      if (link.closed) return;
      if (!sent) {
        link.pushing = false;
        link.ackWaiter = null;
        if (!done.isCompleted) done.complete(true);
        _afterPush(link);
        return;
      }
      link.ackTimer = Timer(_ackTimeout, () {
        _log('${link.name} stopped answering.');
        unawaited(_closeLink(link));
      });
    } catch (e) {
      _log('Bluetooth sync with ${link.name} failed: ${_plain(e)}');
      await _closeLink(link);
    }
  }

  /// Exports and writes one round. False when an open link had nothing new
  /// to send (nothing was written).
  Future<bool> _sendRound(_BtLink link, {required bool first}) async {
    final startedAt = DateTime.now();
    final since = link.lastPushAt?.subtract(_liveGrace) ??
        _peers[link.address]?.lastSyncAt?.subtract(_deltaGrace);
    final exported = await (_exporter?.call(since) ??
        (since == null
            ? SyncService().exportAllData()
            : SyncService().exportChangedSince(since)));
    if (link.closed) return false;
    final data = exported.copyWith(deviceId: _deviceId);
    final relays = List<SyncData>.of(link.relays);
    final signature = _signatureOf(data);
    final records = _countOf(data);
    if (!first &&
        records == 0 &&
        relays.isEmpty &&
        signature == link.lastSignature) {
      return false;
    }
    link.round = _Round(
      startedAt: startedAt,
      signature: signature,
      relayCount: relays.length,
      count: relays.fold<int>(records, (n, r) => n + _countOf(r)),
    );
    for (final payload in [if (data.hasContent) data, ...relays]) {
      await _writeFrames(link, payload);
      if (link.closed) return false;
    }
    link.roundNo++;
    await _sendJson(link, {'type': 'bt_done', 'r': link.roundNo});
    return true;
  }

  Future<void> _writeFrames(_BtLink link, SyncData data) async {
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
      return;
    }
    for (final frame in result.frames) {
      if (link.closed) return;
      await _transport.write(link.id, frame);
    }
  }

  Future<void> _onAck(_BtLink link, bool ok) async {
    link.ackTimer?.cancel();
    link.ackTimer = null;
    final round = link.round;
    link.round = null;
    link.pushing = false;
    if (ok && round != null) {
      link
        ..lastPushAt = round.startedAt
        ..lastSignature = round.signature;
      link.relays.removeRange(0, round.relayCount.clamp(0, link.relays.length));
      _peers[link.address] = _BtPeer(
        address: link.address,
        name: link.name,
        lastSyncAt: round.startedAt,
      );
      _savePeersSoon();
      if (link.firstAckReceived && round.count > 0) {
        _log('Sent ${round.count} changes to ${link.name}.');
      }
      if (!link.firstAckReceived) link.firstSent = round.count;
    } else if (!ok && link.live) {
      // The other phone could not save it all: send it again shortly.
      link.retry?.cancel();
      link.retry = Timer(_retryRoundDelay, () {
        if (!link.closed) unawaited(_requestPush(link));
      });
    }
    final waiter = link.ackWaiter;
    link.ackWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete(ok);
    if (!link.firstAckReceived) {
      link
        ..firstAckReceived = true
        ..peerOk = ok;
      await _maybeLive(link);
    }
    _afterPush(link);
    notifyListeners();
  }

  void _afterPush(_BtLink link) {
    final again = link.again;
    if (link.closed || link.peerVersion < 2) {
      link.again = null;
      if (again != null && !again.isCompleted) again.complete(false);
      return;
    }
    if (again != null) {
      link.again = null;
      unawaited(_runPush(link, again));
    }
  }

  /// After the first exchange both ways: a version 2 phone stays linked, an
  /// older one is closed and synced again later.
  Future<void> _maybeLive(_BtLink link) async {
    if (!link.gotFirstDone || !link.firstAckReceived) return;
    if (link.firstRound.isCompleted) return;
    final both = link.importOk && link.peerOk;
    link.success = both;
    if (both) {
      _lastError = null;
      _retries.remove(link.address);
    }
    _log(both
        ? 'Synced with ${link.name}: received ${link.firstReceived}, '
            'sent ${link.firstSent}.'
        : 'Sync with ${link.name} was not complete; it will retry.');
    if (both && link.peerVersion >= 2) {
      link.live = true;
      link.timeout?.cancel();
      link.ping = Timer.periodic(pingInterval, (_) {
        unawaited(_sendJson(link, {'type': 'bt_ping'}));
      });
      _log('${link.name} stays connected: changes now sync as they happen.');
      link.firstRound.complete(true);
      notifyListeners();
      return;
    }
    link.firstRound.complete(both);
    if (link.peerVersion < 2 && both) {
      // ALEX 1.0.29 or older on the other phone: sync again later.
      _retries[link.address] =
          _Retry(0, DateTime.now().add(legacyInterval));
    }
    await _closeLink(link);
  }

  Future<void> _sendJson(_BtLink link, Map<String, Object?> msg) async {
    if (link.closed) return;
    try {
      await _transport.write(
          link.id, Uint8List.fromList(utf8.encode('${jsonEncode(msg)}\n')));
    } catch (e) {
      if (!link.closed) {
        _log('Bluetooth link to ${link.name} dropped: ${_plain(e)}');
      }
      await _closeLink(link);
    }
  }

  Future<void> _closeLink(_BtLink link) async {
    if (link.closed) return;
    _links.remove(link.id);
    _finish(link);
    try {
      await _transport.close(link.id);
    } catch (_) {}
  }

  void _finish(_BtLink link) {
    if (link.finished) return;
    link.finished = true;
    final wasLive = link.live;
    link
      ..closed = true
      ..live = false
      ..pushing = false;
    link.timeout?.cancel();
    link.ackTimer?.cancel();
    link.ping?.cancel();
    link.retry?.cancel();
    if (!link.firstRound.isCompleted) link.firstRound.complete(false);
    for (final waiter in [link.ackWaiter, link.again]) {
      if (waiter != null && !waiter.isCompleted) waiter.complete(false);
    }
    link
      ..ackWaiter = null
      ..again = null;
    if (_shopKey != null && !link.dropped) {
      if (wasLive) {
        _log('${link.name} disconnected. ALEX reconnects when it is back.');
        _retries.remove(link.address);
        _tickSoon(reconnectDelay);
      } else if (!link.success && link.outgoing) {
        _failed(link.address);
      }
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- store

  Future<void> _loadPeers() async {
    if (_peersLoaded) return;
    _peersLoaded = true;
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

  /// Open links ack every change: the peer list is saved at most every
  /// [_peerSaveDelay], and when sync stops.
  void _savePeersSoon() {
    _peerSaveTimer ??= Timer(_peerSaveDelay, () {
      _peerSaveTimer = null;
      unawaited(_savePeers());
    });
  }

  Future<void> _flushPeers() async {
    if (_peerSaveTimer == null) return;
    _peerSaveTimer!.cancel();
    _peerSaveTimer = null;
    await _savePeers();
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

  /// What an open link resends only when it changes: tombstones and shop
  /// settings ship with every export.
  static String _signatureOf(SyncData d) {
    final tombstones = d
        .tombstonesByCollection()
        .values
        .fold<int>(0, (n, ids) => n + ids.length);
    final settings = d.shopAppSettings;
    return '$tombstones|${settings == null ? '' : jsonEncode(settings.toJson())}';
  }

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
      d.customerPayments.length +
      d.stockInvoices.length;
}

class _BtPeer {
  _BtPeer({required this.address, required this.name, this.lastSyncAt});
  final String address;
  final String name;
  final DateTime? lastSyncAt;
}

class _Retry {
  _Retry(this.failures, this.nextAt);
  final int failures;
  final DateTime nextAt;
}

class _Round {
  _Round({
    required this.startedAt,
    required this.signature,
    required this.relayCount,
    required this.count,
  });
  final DateTime startedAt;
  final String signature;
  final int relayCount;
  final int count;
}

class _BtLink {
  _BtLink({
    required this.id,
    required this.address,
    required this.name,
    required this.outgoing,
  });
  final int id;
  final String address;
  String name;

  /// This phone dialled the link.
  final bool outgoing;
  final String nonce = ShopLanKeyService.newNonce();
  final BytesBuilder pending = BytesBuilder(copy: false);
  final List<String> lines = [];
  final SyncChunkAssembler assembler = SyncChunkAssembler();

  /// Completes after the first exchange both ways (true: both imported).
  final Completer<bool> firstRound = Completer<bool>();
  Future<bool> imports = Future<bool>.value(true);
  Timer? timeout;
  Timer? ackTimer;
  Timer? ping;
  Timer? retry;
  String? peerId;
  int peerVersion = 1;
  bool draining = false;
  bool verified = false;
  bool closed = false;
  bool finished = false;

  /// The other phone closed while lines were still being handled.
  bool remoteClosed = false;

  /// Closed on purpose (duplicate link, sync stopped): no retry, no log.
  bool dropped = false;

  /// Open after the first exchange, sending changes as they happen.
  bool live = false;
  bool sentFirst = false;
  bool pushing = false;
  bool gotFirstDone = false;
  bool firstAckReceived = false;
  bool importOk = false;
  bool peerOk = false;
  bool importFailed = false;
  bool success = false;
  int roundNo = 0;
  int received = 0;
  int firstReceived = 0;
  int firstSent = 0;
  DateTime? lastPushAt;
  String? lastSignature;
  _Round? round;
  Completer<bool>? ackWaiter;
  Completer<bool>? again;

  /// Batches imported from other links, to pass on in the next round.
  final List<SyncData> relays = [];
}
