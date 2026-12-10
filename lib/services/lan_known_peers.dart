import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A shop device this phone has completed a verified LAN handshake with.
/// Remembered so sharing can redial it straight after an app restart or a
/// Wi-Fi change, without waiting for (possibly blocked) UDP broadcasts.
@immutable
class LanKnownPeer {
  const LanKnownPeer({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.lastConnectedAt,
  });

  final String id;
  final String name;

  /// IPv4 address the peer was last reached at.
  final String address;

  /// The peer's TCP listen port.
  final int port;
  final DateTime lastConnectedAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'address': address,
        'port': port,
        'lastConnectedAt': lastConnectedAt.toUtc().toIso8601String(),
      };

  static LanKnownPeer? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final address = raw['address'];
    final port = raw['port'];
    final at = DateTime.tryParse('${raw['lastConnectedAt']}');
    if (id is! String || id.isEmpty || id.length > 128) return null;
    if (address is! String || address.isEmpty || address.length > 64) {
      return null;
    }
    if (port is! int || port <= 0 || port >= 65536 || at == null) return null;
    final name = raw['name'];
    return LanKnownPeer(
      id: id,
      name: name is String && name.trim().isNotEmpty ? name.trim() : id,
      address: address,
      port: port,
      lastConnectedAt: at.toLocal(),
    );
  }
}

/// Per-shop list of [LanKnownPeer]s in SharedPreferences. Small (at most
/// [maxPeers]), newest first, entries older than [maxAge] dropped.
class LanKnownPeersStore {
  const LanKnownPeersStore();

  static const int maxPeers = 16;
  static const Duration maxAge = Duration(days: 14);

  static String prefsKey(String shopId) => 'lan_known_peers_$shopId';

  /// Parses the stored list, dropping malformed, duplicate and stale rows.
  @visibleForTesting
  static List<LanKnownPeer> decode(String? raw, DateTime now) {
    if (raw == null || raw.isEmpty) return const <LanKnownPeer>[];
    Object? data;
    try {
      data = jsonDecode(raw);
    } catch (_) {
      return const <LanKnownPeer>[];
    }
    if (data is! List) return const <LanKnownPeer>[];
    final seen = <String>{};
    final peers = <LanKnownPeer>[];
    for (final row in data) {
      final peer = LanKnownPeer.fromJson(row);
      if (peer == null || !seen.add(peer.id)) continue;
      if (now.difference(peer.lastConnectedAt) > maxAge) continue;
      peers.add(peer);
    }
    peers.sort((a, b) => b.lastConnectedAt.compareTo(a.lastConnectedAt));
    return peers.length > maxPeers ? peers.sublist(0, maxPeers) : peers;
  }

  /// [peers] with [peer] inserted (replacing any row with its id), newest
  /// first, capped at [maxPeers].
  @visibleForTesting
  static List<LanKnownPeer> upsert(
    List<LanKnownPeer> peers,
    LanKnownPeer peer,
  ) {
    final next = <LanKnownPeer>[
      peer,
      ...peers.where((p) => p.id != peer.id),
    ];
    return next.length > maxPeers ? next.sublist(0, maxPeers) : next;
  }

  Future<List<LanKnownPeer>> load(String shopId) async {
    final prefs = await SharedPreferences.getInstance();
    return decode(prefs.getString(prefsKey(shopId)), DateTime.now());
  }

  Future<void> remember(String shopId, LanKnownPeer peer) async {
    final prefs = await SharedPreferences.getInstance();
    final key = prefsKey(shopId);
    final next = upsert(decode(prefs.getString(key), DateTime.now()), peer);
    await prefs.setString(
      key,
      jsonEncode(next.map((p) => p.toJson()).toList()),
    );
  }
}
