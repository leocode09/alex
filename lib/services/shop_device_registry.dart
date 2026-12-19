import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../helpers/display_format.dart';
import '../models/account_state.dart';
import 'cloud/firebase_init.dart';
import 'cloud/firestore_paths.dart';

/// A phone or computer that uses ALEX in a shop, as the owner sees it when
/// choosing which phone to give its own PIN settings.
@immutable
class ShopDevice {
  const ShopDevice({
    required this.id,
    this.uid,
    this.memberName,
    this.owner = false,
    this.model,
    this.appVersion,
    this.lastSeenAt,
    this.member = true,
  });

  /// Install id: the key of the phone's entry in the PIN layout.
  final String id;
  final String? uid;
  final String? memberName;

  /// Signed in as the shop owner when it last listed itself.
  final bool owner;

  /// "samsung SM-A155F (Android 14)".
  final String? model;
  final String? appVersion;
  final DateTime? lastSeenAt;

  /// The person signed in on it is still a member of the shop (false once
  /// the owner removed them).
  final bool member;

  /// Who uses it, else its model.
  String get title => memberName ?? model ?? 'Unnamed device';

  /// The name saved with the phone's PIN settings.
  String get label => [memberName, model].whereType<String>().join(' · ');

  static ShopDevice fromDoc(String id, Map<String, dynamic> data) {
    String? text(String key) {
      final v = data[key];
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }

    final seen = data['lastSeenAt'];
    return ShopDevice(
      id: id,
      uid: text('uid'),
      memberName: text('memberName'),
      owner: data['role'] == 'owner',
      model: text('model'),
      appVersion: text('appVersion'),
      lastSeenAt: seen is Timestamp ? seen.toDate() : null,
    );
  }

  ShopDevice withMember({required bool member, String? memberName}) =>
      ShopDevice(
        id: id,
        uid: uid,
        memberName: memberName ?? this.memberName,
        owner: owner,
        model: model,
        appVersion: appVersion,
        lastSeenAt: lastSeenAt,
        member: member,
      );
}

/// `/shops/{shopId}/devices/{installId}`: every approved member's phone
/// lists itself there (written by `DeviceHeartbeatService` at most every
/// 12 h or when who uses it changes). Only the owner's PIN Preferences
/// page reads it, once per visit.
class ShopDeviceRegistry {
  const ShopDeviceRegistry._();

  static const Duration _timeout = Duration(seconds: 12);

  /// Test hook replacing [load].
  @visibleForTesting
  static Future<List<ShopDevice>> Function(String shopId)? debugLoad;

  /// What a phone writes about itself.
  static Map<String, dynamic> selfPayload({
    required String uid,
    required bool owner,
    String? memberName,
    String? model,
    String? platform,
    String? appVersion,
  }) {
    return <String, dynamic>{
      'uid': uid,
      'role': owner ? 'owner' : 'staff',
      'memberName': memberName,
      'model': model,
      'platform': platform,
      'appVersion': appVersion,
      'lastSeenAt': FieldValue.serverTimestamp(),
    };
  }

  static CollectionReference<Map<String, dynamic>> _devices(String shopId) =>
      FirebaseFirestore.instance
          .collection(FirestorePaths.shopsCollection)
          .doc(shopId)
          .collection(FirestorePaths.shopDevicesSubcollection);

  /// Lists itself; never awaited by callers that face the user.
  static Future<void> register({
    required String shopId,
    required String installId,
    required Map<String, dynamic> payload,
  }) {
    return _devices(shopId)
        .doc(installId)
        .set(payload, SetOptions(merge: true));
  }

  /// The shop's phones, most recently seen first, each marked with whether
  /// its user is still a member (names from the member list when it could
  /// be read). Throws when the list cannot be read.
  static Future<List<ShopDevice>> load(String shopId) async {
    final override = debugLoad;
    if (override != null) return override(shopId);
    if (!FirebaseInit.available) {
      throw StateError('firebase-unavailable');
    }
    final snap = await _devices(shopId).get().timeout(_timeout);
    final devices = [
      for (final d in snap.docs) ShopDevice.fromDoc(d.id, d.data()),
    ];
    Map<String, String>? members;
    try {
      final m = await FirebaseFirestore.instance
          .collection(FirestorePaths.shopsCollection)
          .doc(shopId)
          .collection(FirestorePaths.membersSubcollection)
          .get()
          .timeout(_timeout);
      members = {
        for (final d in m.docs)
          if (d.data()[AccountApproval.fieldStatus] !=
              AccountApproval.statusRejected)
            d.id: DisplayFormat.memberName(d.data(), uid: d.id),
      };
    } catch (e) {
      if (kDebugMode) debugPrint('ShopDeviceRegistry members: $e');
    }
    return sortDevices([
      for (final d in devices)
        if (members == null)
          d
        else
          d.withMember(
            member: d.uid != null && members.containsKey(d.uid),
            memberName: members[d.uid],
          ),
    ]);
  }

  /// Most recently seen first, then by name.
  static List<ShopDevice> sortDevices(List<ShopDevice> devices) {
    final out = List<ShopDevice>.of(devices);
    out.sort((a, b) {
      final at = a.lastSeenAt, bt = b.lastSeenAt;
      if (at != null && bt != null && at != bt) return bt.compareTo(at);
      if ((at == null) != (bt == null)) return at == null ? 1 : -1;
      return a.title.toLowerCase().compareTo(b.title.toLowerCase());
    });
    return out;
  }
}
