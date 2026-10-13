import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../../models/account_state.dart';
import '../../models/license_policy.dart';
import '../cloud/firestore_paths.dart';
import 'admin_auth_service.dart';
import 'usage_recorder.dart';

/// A Firestore doc as the admin panel sees it.
class AdminDoc {
  final String id;
  final Map<String, dynamic> data;

  const AdminDoc(this.id, this.data);
}

/// Totals of `/shops/{id}/usageDaily` over the last few days.
class AdminUsageTotals {
  final int days;
  final int appOpens;
  final int salesCount;
  final int salesAmountCents;
  final int receiptsPrinted;
  final int productsEdited;

  const AdminUsageTotals({
    required this.days,
    this.appOpens = 0,
    this.salesCount = 0,
    this.salesAmountCents = 0,
    this.receiptsPrinted = 0,
    this.productsEdited = 0,
  });
}

/// Every Firestore read/write the admin panel performs, plus a small
/// in-memory session cache of the shops and devices lists.
///
/// Reads are one-shot `get()`s (no live collection streams); lists are
/// fetched once per admin session and on pull-to-refresh. Writes go
/// through [AdminAuthService.db] so rules see the admin uid and wait at
/// most [_writeTimeout] for the server; pages then re-`get()` the one doc
/// they changed, which also refreshes its entry in the cached list.
class AdminDataService extends ChangeNotifier {
  AdminDataService._();
  static final AdminDataService instance = AdminDataService._();

  static const Duration _writeTimeout = Duration(seconds: 12);

  List<AdminDoc>? _shops;
  List<AdminDoc>? _devices;
  Future<void>? _shopsLoad;
  Future<void>? _devicesLoad;

  /// Cached shops list, or null until the first load.
  List<AdminDoc>? get shops => _shops;

  /// Cached devices list, or null until the first load.
  List<AdminDoc>? get devices => _devices;

  FirebaseFirestore _requireDb() {
    final db = AdminAuthService().db;
    if (db == null) {
      throw StateError('Admin is not signed in.');
    }
    return db;
  }

  /// Drops every cached doc (admin sign-out).
  void clear() {
    _shops = null;
    _devices = null;
    notifyListeners();
  }

  // ---------- lists ----------

  /// `GET /shops` (whole collection, admin only). Cached for the session.
  Future<void> loadShops({bool force = false}) {
    if (!force && _shops != null) return Future.value();
    return _shopsLoad ??= () async {
      try {
        final snap =
            await _requireDb().collection(FirestorePaths.shopsCollection).get();
        _shops = [for (final d in snap.docs) AdminDoc(d.id, d.data())];
        notifyListeners();
      } finally {
        _shopsLoad = null;
      }
    }();
  }

  /// `GET /devices` (whole collection, admin only). Not ordered server
  /// side: devices without `lastSeenAt` must still show up.
  Future<void> loadDevices({bool force = false}) {
    if (!force && _devices != null) return Future.value();
    return _devicesLoad ??= () async {
      try {
        final snap = await _requireDb()
            .collection(FirestorePaths.devicesCollection)
            .get();
        _devices = [for (final d in snap.docs) AdminDoc(d.id, d.data())];
        notifyListeners();
      } finally {
        _devicesLoad = null;
      }
    }();
  }

  AdminDoc? cachedShop(String id) => _find(_shops, id);
  AdminDoc? cachedDevice(String id) => _find(_devices, id);

  static AdminDoc? _find(List<AdminDoc>? docs, String id) {
    if (docs == null) return null;
    for (final d in docs) {
      if (d.id == id) return d;
    }
    return null;
  }

  // ---------- single docs ----------

  /// `GET /shops/{id}`.
  Future<AdminDoc?> fetchShop(String id) async {
    final snap = await _requireDb()
        .collection(FirestorePaths.shopsCollection)
        .doc(id)
        .get();
    final data = snap.data();
    if (data == null) return null;
    final doc = AdminDoc(id, data);
    _replace(_shops, doc);
    return doc;
  }

  /// `GET /devices/{installId}`.
  Future<AdminDoc?> fetchDevice(String id) async {
    final snap = await _requireDb()
        .collection(FirestorePaths.devicesCollection)
        .doc(id)
        .get();
    final data = snap.data();
    if (data == null) return null;
    final doc = AdminDoc(id, data);
    _replace(_devices, doc);
    return doc;
  }

  /// `GET /shops/{id}/members` (whole subcollection).
  Future<List<AdminDoc>> fetchShopMembers(String shopId) async {
    final snap = await _requireDb()
        .collection(FirestorePaths.shopsCollection)
        .doc(shopId)
        .collection(FirestorePaths.membersSubcollection)
        .get();
    return [for (final d in snap.docs) AdminDoc(d.id, d.data())];
  }

  /// `GET /devices where shopId == id` (single-field auto index).
  Future<List<AdminDoc>> fetchShopDevices(String shopId) async {
    final snap = await _requireDb()
        .collection(FirestorePaths.devicesCollection)
        .where('shopId', isEqualTo: shopId)
        .get();
    return [for (final d in snap.docs) AdminDoc(d.id, d.data())];
  }

  /// `GET /shops/{id}/usageDaily where day >= today-(days-1)` and sums the
  /// counters (≤ [days] doc reads).
  Future<AdminUsageTotals> fetchShopUsage(String shopId, {int days = 7}) async {
    final now = DateTime.now();
    final from = DateTime(now.year, now.month, now.day - (days - 1));
    final snap = await _requireDb()
        .collection(FirestorePaths.shopsCollection)
        .doc(shopId)
        .collection(FirestorePaths.usageDailySubcollection)
        .where('day', isGreaterThanOrEqualTo: _dayKey(from))
        .get();
    var appOpens = 0;
    var salesCount = 0;
    var salesCents = 0;
    var printed = 0;
    var edited = 0;
    for (final d in snap.docs) {
      final data = d.data();
      appOpens += _asInt(data[UsageRecorder.kAppOpens]);
      salesCount += _asInt(data[UsageRecorder.kSalesCount]);
      salesCents += _asInt(data[UsageRecorder.kSalesAmountCents]);
      printed += _asInt(data[UsageRecorder.kReceiptsPrinted]);
      edited += _asInt(data[UsageRecorder.kProductsEdited]);
    }
    return AdminUsageTotals(
      days: days,
      appOpens: appOpens,
      salesCount: salesCount,
      salesAmountCents: salesCents,
      receiptsPrinted: printed,
      productsEdited: edited,
    );
  }

  // ---------- writes ----------

  /// `UPDATE /shops/{id}` with [changes] (dot paths allowed, e.g.
  /// `featureFlags.sales`). Throws [TimeoutException] when the server did
  /// not confirm in time (the write stays queued).
  Future<void> updateShop(String id, Map<String, Object?> changes) async {
    await _requireDb()
        .collection(FirestorePaths.shopsCollection)
        .doc(id)
        .update(changes)
        .timeout(_writeTimeout);
  }

  Future<void> approveShop(String id) => updateShop(id, {
        AccountApproval.fieldStatus: AccountApproval.statusApproved,
        AccountApproval.fieldApprovedAt: DateTime.now().toIso8601String(),
        AccountApproval.fieldApprovedBy: AdminAuthService().currentUid,
        AccountApproval.fieldRejectedAt: FieldValue.delete(),
        AccountApproval.fieldRejectedBy: FieldValue.delete(),
        AccountApproval.fieldRejectionReason: FieldValue.delete(),
      });

  Future<void> rejectShop(String id, {String? reason}) {
    final trimmed = reason?.trim() ?? '';
    return updateShop(id, {
      AccountApproval.fieldStatus: AccountApproval.statusRejected,
      AccountApproval.fieldRejectedAt: DateTime.now().toIso8601String(),
      AccountApproval.fieldRejectedBy: AdminAuthService().currentUid,
      AccountApproval.fieldRejectionReason:
          trimmed.isEmpty ? FieldValue.delete() : trimmed,
    });
  }

  /// Extends `licenseExpiresAt` by [days] in a transaction that reads the
  /// CURRENT server value: from the existing expiry when it is still in
  /// the future, otherwise from today. Returns the new expiry (end of day).
  Future<DateTime> extendShopLicense(String id, {required int days}) async {
    final db = _requireDb();
    final ref = db.collection(FirestorePaths.shopsCollection).doc(id);
    final next = await db.runTransaction<DateTime>((tx) async {
      final snap = await tx.get(ref);
      final current =
          LicensePolicy.parseTimestamp(snap.data()?['licenseExpiresAt']);
      final next = extendedExpiry(current, days: days, now: DateTime.now());
      tx.update(ref, {'licenseExpiresAt': Timestamp.fromDate(next)});
      return next;
    });
    // No client-side timeout: a transaction that times out here may still
    // commit, and a retry would then extend the licence twice.
    return next;
  }

  /// Sets an exact licence expiry (end of [day]) or clears it (null).
  Future<void> setShopLicenseExpiry(String id, DateTime? day) {
    return updateShop(id, {
      'licenseExpiresAt':
          day == null ? FieldValue.delete() : Timestamp.fromDate(endOfDay(day)),
    });
  }

  /// `UPDATE /devices/{installId}` `{blocked}`.
  Future<void> setDeviceBlocked(String id, bool blocked) async {
    await _requireDb()
        .collection(FirestorePaths.devicesCollection)
        .doc(id)
        .update({'blocked': blocked}).timeout(_writeTimeout);
  }

  void _replace(List<AdminDoc>? docs, AdminDoc doc) {
    if (docs == null) return;
    final i = docs.indexWhere((d) => d.id == doc.id);
    if (i >= 0) {
      docs[i] = doc;
      notifyListeners();
    }
  }

  // ---------- small pure helpers ----------

  static DateTime endOfDay(DateTime day) =>
      DateTime(day.year, day.month, day.day, 23, 59, 59);

  /// New expiry after extending [current] by [days]: counted from
  /// [current] while it is still in the future, otherwise from [now].
  static DateTime extendedExpiry(
    DateTime? current, {
    required int days,
    required DateTime now,
  }) {
    final base = current != null && current.isAfter(now) ? current : now;
    return endOfDay(DateTime(base.year, base.month, base.day + days));
  }

  static int _asInt(Object? v) {
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? 0;
    return 0;
  }

  static String _dayKey(DateTime at) {
    final y = at.year.toString().padLeft(4, '0');
    final m = at.month.toString().padLeft(2, '0');
    final d = at.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }
}
