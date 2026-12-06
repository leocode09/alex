import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../../helpers/license_gate.dart';
import '../../models/license_policy.dart';
import '../../models/sale.dart';
import 'account_service.dart';
import 'cloud_entity_mapper.dart';
import 'firebase_init.dart';
import 'firestore_paths.dart';

/// Result of a bounded cloud history read.
class CloudHistoryResult {
  const CloudHistoryResult({required this.sales, required this.truncated});

  static const CloudHistoryResult empty =
      CloudHistoryResult(sales: [], truncated: false);

  /// Newest first.
  final List<Sale> sales;

  /// True when the range held more sales than the read cap; [sales] then
  /// holds the newest ones.
  final bool truncated;
}

/// On-demand reader for historical sales that have been evicted from local
/// storage but still live in the cloud backup.
///
/// Reports and the receipts search use this to surface data older than the
/// local retention window. It is read-only: returned sales are for display
/// only and are never written back into local storage.
///
/// Reads are bounded: pages of [pageSize] (newest first) up to [maxDocs]
/// per range, and results are cached for [_cacheTtl] so switching report
/// periods back and forth does not re-read. Queries range over the
/// `createdAt` ISO-8601 string (sorts chronologically), so Firestore's
/// automatic single-field index is sufficient.
class CloudHistoryService {
  CloudHistoryService._internal();

  static final CloudHistoryService instance = CloudHistoryService._internal();

  static const int pageSize = 300;
  static const int maxDocs = 1500;
  static const Duration _cacheTtl = Duration(minutes: 10);

  final Map<String, (DateTime, CloudHistoryResult)> _cache = {};

  /// Whether on-demand cloud history is usable on this device right now
  /// (no network involved).
  Future<bool> isAvailable() async => _shopId() != null;

  String? _shopId() {
    if (!FirebaseInit.available) return null;
    if (!LicenseGate.isAllowed(FeatureKey.cloudSync)) return null;
    if (FirebaseAuth.instance.currentUser == null) return null;
    final account = AccountService().current;
    if (!account.hasShopApproval) return null;
    return account.linkedShopId;
  }

  /// Sales whose `createdAt` falls within [start, end] (inclusive), newest
  /// first, capped at [maxDocs]. Empty when cloud history is unavailable.
  Future<List<Sale>> fetchSalesByDateRange(DateTime start, DateTime end) async {
    return (await fetchHistory(start, end)).sales;
  }

  Future<CloudHistoryResult> fetchHistory(DateTime start, DateTime end) async {
    final shopId = _shopId();
    if (shopId == null) return CloudHistoryResult.empty;
    final cacheKey =
        '$shopId|${start.millisecondsSinceEpoch}|${end.millisecondsSinceEpoch}';
    final cached = _cache[cacheKey];
    if (cached != null && DateTime.now().difference(cached.$1) < _cacheTtl) {
      return cached.$2;
    }

    try {
      final base = FirebaseFirestore.instance
          .collection(FirestorePaths.shopsCollection)
          .doc(shopId)
          .collection(FirestorePaths.salesSubcollection)
          .where('createdAt', isGreaterThanOrEqualTo: start.toIso8601String())
          .where('createdAt', isLessThanOrEqualTo: end.toIso8601String())
          .orderBy('createdAt', descending: true);

      final sales = <Sale>[];
      var read = 0;
      var truncated = false;
      DocumentSnapshot<Map<String, dynamic>>? last;
      while (true) {
        final remaining = maxDocs - read;
        if (remaining <= 0) {
          truncated = true;
          break;
        }
        final limit = remaining < pageSize ? remaining : pageSize;
        var query = base.limit(limit);
        if (last != null) query = query.startAfterDocument(last);
        final snap = await query.get();
        read += snap.docs.length;
        for (final doc in snap.docs) {
          final data = doc.data();
          if (CloudEntityMapper.isDeleted(data)) continue;
          final sale = CloudEntityMapper.saleFromDoc(data);
          if (sale != null) sales.add(sale);
        }
        if (snap.docs.length < limit) break;
        last = snap.docs.last;
      }

      final result = CloudHistoryResult(sales: sales, truncated: truncated);
      _cache[cacheKey] = (DateTime.now(), result);
      return result;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('CloudHistoryService.fetchHistory failed -> $e');
      }
      return CloudHistoryResult.empty;
    }
  }
}
