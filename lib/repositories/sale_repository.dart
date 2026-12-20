import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'package:uuid/uuid.dart';

import '../models/customer_payment_entry.dart';
import '../models/sale.dart';
import '../models/sync_data.dart';
import '../services/admin/install_id_service.dart';
import '../services/admin/usage_recorder.dart';
import '../services/customer_ledger.dart';
import '../services/db/app_database.dart';
import '../services/diag/freeze_watch.dart';
import 'customer_credit_repository.dart';
import 'customer_payment_repository.dart';
import 'json_blob_store.dart';
import '../services/data_slot.dart';

/// Outcome of [SaleRepository.recordCustomerPayment]. Contains the freshly
/// mutated sales (so callers can reprint each receipt) plus any leftover
/// overpayment that fell outside the customer's outstanding balance.
class CustomerPaymentResult {
  final List<Sale> updatedSales;
  final double leftover;
  final double totalApplied;

  /// The payment log entry recorded for this repayment (null when nothing
  /// was applied and nothing was kept as credit).
  final CustomerPaymentEntry? payment;

  const CustomerPaymentResult({
    required this.updatedSales,
    required this.leftover,
    required this.totalApplied,
    this.payment,
  });

  bool get didApplyAnything => updatedSales.isNotEmpty;
}

/// Above this many rows the ledger is decoded in a background isolate.
const int _decodeInIsolateThreshold = 200;

/// Receipts read per SQLite query when the whole ledger loads.
const int _ledgerPageRows = 1000;

/// Decodes stored sale JSON rows, skipping (not failing on) corrupt rows.
/// Top-level so it can run through [compute].
List<Sale> _decodeSaleRows(List<String> rows) {
  final sales = <Sale>[];
  for (final row in rows) {
    try {
      sales
          .add(Sale.fromMap(Map<String, dynamic>.from(jsonDecode(row) as Map)));
    } catch (_) {
      // A corrupt row is skipped; the rest of the ledger stays readable.
    }
  }
  return sales;
}

int _newestFirst(Sale a, Sale b) => b.createdAt.compareTo(a.createdAt);

/// Sales ledger repository.
///
/// Storage is the SQLite `sales` table ([AppDatabase]), shared by every
/// instance: once SQLite has opened, every read and write goes to it and an
/// error is reported to the caller (never silently redirected to another
/// store, where the sale would be invisible and never synced). Only while
/// SQLite cannot be opened does the repository use the fallback
/// SharedPreferences blob; the open is retried every [_sqliteRetryAfter],
/// and the first successful open merges the fallback blob into SQLite.
///
/// The decoded ledger is cached in memory (newest first): it is read from
/// the table once, in a background isolate when large, and every write
/// updates the cache after it commits. Reads return shallow copies.
class SaleRepository {
  final AppDatabase _appDb = AppDatabase.instance;

  static const String _unpaidReuploadFlag = 'sales_unpaid_reupload_v1';
  static const double _epsilon = 0.000001;

  /// How long after a failed SQLite open the next attempt waits.
  static const Duration _sqliteRetryAfter = Duration(seconds: 30);

  // ---- shared state (static: repositories are instantiated everywhere) ----
  static bool _sqliteOpen = false;
  static Future<bool>? _sqliteProbe;
  static DateTime? _sqliteFailedAt;
  static List<Sale>? _cache;
  static Future<List<Sale>>? _loading;

  /// Bumped after every committed write, so a load that raced a write is
  /// discarded and redone instead of caching a stale ledger.
  static int _generation = 0;
  static Set<String>? _deletedCache;

  // Fallback store, used only while SQLite cannot be opened.
  static final JsonBlobStore<Sale> _fallbackSales = JsonBlobStore.records<Sale>(
    key: AppDatabase.fallbackSalesKey,
    fromMap: Sale.fromMap,
    toMap: (s) => s.toMap(),
    compare: _newestFirst,
  );
  static final TombstoneStore _fallbackDeleted =
      TombstoneStore(AppDatabase.fallbackDeletedSaleIdsKey);

  /// Whether the SQLite ledger is in use. Only success is remembered: after
  /// a failed open the fallback blob is used and the open is retried once
  /// [_sqliteRetryAfter] has passed.
  Future<bool> _useSqlite() {
    if (_sqliteOpen) return Future<bool>.value(true);
    final inFlight = _sqliteProbe;
    if (inFlight != null) return inFlight;
    final failedAt = _sqliteFailedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < _sqliteRetryAfter) {
      return Future<bool>.value(false);
    }
    late final Future<bool> probe;
    probe = _probeSqlite().whenComplete(() {
      if (identical(_sqliteProbe, probe)) _sqliteProbe = null;
    });
    return _sqliteProbe = probe;
  }

  Future<bool> _probeSqlite() async {
    try {
      // Fallback writes must be on disk before the open merges them.
      await _fallbackSales.flush();
      await _fallbackDeleted.flush();
      await _appDb.database;
    } catch (e) {
      debugPrint('SaleRepository: SQLite unavailable, using prefs: $e');
      _sqliteFailedAt = DateTime.now();
      return false;
    }
    if (_sqliteFailedAt != null) {
      // Switching over mid-session: the open merged (and removed) the
      // fallback blob, so read everything again from SQLite.
      _fallbackSales.resetCache();
      _fallbackDeleted.resetCache();
      _cache = null;
      _loading = null;
      _deletedCache = null;
      _generation++;
    }
    _sqliteFailedAt = null;
    _sqliteOpen = true;
    return true;
  }

  /// Tests: lets the next call retry a failed SQLite open right away.
  @visibleForTesting
  static void debugExpireSqliteRetry() {
    if (_sqliteFailedAt != null) {
      _sqliteFailedAt = DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  /// The data slot changed (AppDatabase was closed): forget every cached
  /// row and decision, so the next read opens the active slot's ledger.
  static void resetForDataSlot() => debugReset();

  /// Tests: forget every cached decision and row.
  @visibleForTesting
  static void debugReset() {
    _sqliteOpen = false;
    _sqliteProbe = null;
    _sqliteFailedAt = null;
    _cache = null;
    _loading = null;
    _deletedCache = null;
    _generation++;
    _fallbackSales.resetCache();
    _fallbackDeleted.resetCache();
  }

  /// Tests: drop the cached ledger only (as after an app restart).
  @visibleForTesting
  static void debugDropCache() {
    _cache = null;
    _loading = null;
    _generation++;
  }

  /// Tests: whether the whole ledger is held in memory.
  @visibleForTesting
  static bool get debugLedgerCached => _cache != null;

  // ======================= READS =======================

  /// All locally kept sales, newest first. After the retention policy runs
  /// this is bounded (recent window plus unpaid sales).
  Future<List<Sale>> getAllSales() async => List<Sale>.of(await _ledger());

  Future<Sale?> getSaleById(String id) async {
    for (final sale in await _ledger()) {
      if (sale.id == id) return sale;
    }
    return null;
  }

  /// Sales of [customerId], newest first.
  Future<List<Sale>> getSalesByCustomer(String customerId) async {
    return [
      for (final sale in await _ledger())
        if (sale.customerId == customerId) sale,
    ];
  }

  Future<int> getTotalSalesCount() async => (await _ledger()).length;

  Future<double> getCustomerAmountDue(String customerId) async {
    var due = 0.0;
    for (final sale in await _ledger()) {
      if (sale.customerId == customerId) due += sale.amountDue;
    }
    return due;
  }

  /// The cached ledger itself (never handed out: callers copy).
  Future<List<Sale>> _ledger() async {
    if (!await _useSqlite()) return _fallbackSales.readAll();
    final cached = _cache;
    if (cached != null) return cached;
    final inFlight = _loading;
    if (inFlight != null) return inFlight;
    late final Future<List<Sale>> started;
    started = _loadLedger().whenComplete(() {
      if (identical(_loading, started)) _loading = null;
    });
    return _loading = started;
  }

  /// The local sales whose id is in [ids] (any order), without loading the
  /// whole ledger when it is not cached yet: a SQLite lookup by id.
  Future<List<Sale>> _salesWithIds(Set<String> ids) async {
    if (ids.isEmpty) return const <Sale>[];
    final cached = _cache;
    if (cached != null || !await _useSqlite()) {
      return [
        for (final s in cached ?? await _ledger())
          if (ids.contains(s.id)) s,
      ];
    }
    final db = await _appDb.database;
    final raw = <String>[];
    final list = ids.toList(growable: false);
    // SQLite allows at most 999 bound variables in older versions.
    const chunk = 500;
    for (var i = 0; i < list.length; i += chunk) {
      final part = list.sublist(i, math.min(i + chunk, list.length));
      final rows = await db.query(
        AppDatabase.tableSales,
        columns: ['data'],
        where: 'id IN (${List.filled(part.length, '?').join(',')})',
        whereArgs: part,
      );
      for (final r in rows) {
        raw.add(r['data'] as String);
      }
    }
    return raw.length > _decodeInIsolateThreshold
        ? await compute(_decodeSaleRows, raw)
        : _decodeSaleRows(raw);
  }

  Future<List<Sale>> _loadLedger() async {
    while (true) {
      final generation = _generation;
      final db = await _appDb.database;
      // In pages: each reply crosses the platform channel and is decoded on
      // the main thread (the UI isolate shares it on Android), so one reply
      // holding every receipt froze the phone; between pages it can answer
      // touches and draw.
      final raw = <String>[];
      while (true) {
        final rows = await db.query(
          AppDatabase.tableSales,
          columns: ['data'],
          orderBy: 'created_at DESC, id',
          limit: _ledgerPageRows,
          offset: raw.length,
        );
        for (final r in rows) {
          raw.add(r['data'] as String);
        }
        if (rows.length < _ledgerPageRows || generation != _generation) break;
      }
      if (generation != _generation) continue; // A write landed: read again.
      FreezeWatch.mark('ledger read ${raw.length}');
      final sales = raw.length > _decodeInIsolateThreshold
          ? await compute(_decodeSaleRows, raw)
          : _decodeSaleRows(raw);
      if (generation == _generation) {
        _cache = sales;
        return sales;
      }
      // A write committed while reading: read again.
    }
  }

  // ---- cache maintenance (after a committed SQLite write) ----

  static void _cacheUpsert(Iterable<Sale> sales) {
    _generation++;
    final cache = _cache;
    if (cache == null) return;
    final byId = {for (final s in sales) s.id: s};
    cache.removeWhere((s) => byId.containsKey(s.id));
    cache
      ..addAll(byId.values)
      ..sort(_newestFirst);
  }

  static void _cacheRemove(Iterable<String> ids) {
    _generation++;
    final dead = ids.toSet();
    _cache?.removeWhere((s) => dead.contains(s.id));
  }

  // ======================= WRITES =======================

  /// Records a new sale. False when it could not be saved (the caller must
  /// report the failure; nothing is written elsewhere).
  Future<bool> insertSale(Sale sale) async {
    try {
      if (await _useSqlite()) {
        final db = await _appDb.database;
        await _writeSale(db, sale);
        _cacheUpsert([sale]);
      } else if (!await _fallbackSave(sale)) {
        return false;
      }
      unawaited(UsageRecorder().recordSale(amount: sale.total));
      return true;
    } catch (e) {
      debugPrint('SaleRepository: insert failed: $e');
      return false;
    }
  }

  /// Saves an edited sale (stamping `updatedAt`). False when the sale does
  /// not exist or could not be saved.
  Future<bool> updateSale(Sale updatedSale) async {
    final stamped = updatedSale.copyWith(updatedAt: DateTime.now());
    try {
      if (await _useSqlite()) {
        final db = await _appDb.database;
        var found = false;
        await db.transaction((txn) async {
          final existing = await txn.query(
            AppDatabase.tableSales,
            columns: ['id'],
            where: 'id = ?',
            whereArgs: [stamped.id],
            limit: 1,
          );
          if (existing.isEmpty) return;
          found = true;
          final batch = txn.batch();
          _appDb.writeSaleMapToBatch(batch, stamped.toMap(), backedUp: false);
          await batch.commit(noResult: true);
        });
        if (found) _cacheUpsert([stamped]);
        return found;
      }
      var found = false;
      final saved = await _fallbackSales.mutate((sales) {
        final index = sales.indexWhere((s) => s.id == stamped.id);
        if (index == -1) return false;
        sales[index] = stamped;
        found = true;
        return true;
      });
      return found && saved;
    } catch (e) {
      debugPrint('SaleRepository: update failed: $e');
      return false;
    }
  }

  /// Deletes a sale and records its tombstone in one transaction, so a
  /// deleted receipt can never come back from a peer. False when the sale
  /// does not exist or the delete failed.
  Future<bool> deleteSale(String id) async {
    try {
      if (await _useSqlite()) {
        final db = await _appDb.database;
        var removed = false;
        await db.transaction((txn) async {
          final count = await txn.delete(
            AppDatabase.tableSales,
            where: 'id = ?',
            whereArgs: [id],
          );
          if (count == 0) return;
          await txn.insert(
            AppDatabase.tableDeletedSaleIds,
            {'id': id},
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
          removed = true;
        });
        if (removed) {
          _cacheRemove([id]);
          _deletedCache?.add(id);
        }
        return removed;
      }
      var removed = false;
      final saved = await _fallbackSales.mutate((sales) {
        final before = sales.length;
        sales.removeWhere((s) => s.id == id);
        removed = sales.length < before;
        return removed;
      });
      if (!removed || !saved) return false;
      return await _fallbackDeleted.addAll([id]);
    } catch (e) {
      debugPrint('SaleRepository: delete failed: $e');
      return false;
    }
  }

  /// Sync import: upsert [incoming] sales by id, newest `updatedAt` wins.
  ///
  /// Runs as one SQLite transaction that reads the current row versions
  /// itself, so a checkout inserting a sale at the same time can never be
  /// wiped by a stale snapshot. Tombstoned ids are skipped, and so are
  /// unknown paid sales older than the retention watermark (evicted
  /// locally); a newer version of a row we still hold always applies (e.g. a
  /// payment recorded on another device). Rows written from a cloud import
  /// are marked backed up (the cloud already holds that version); when the
  /// cloud echoes the exact version we already hold, the row is just marked
  /// backed up.
  ///
  /// Returns the ids that were inserted or replaced. Errors propagate so
  /// callers do not advance their sync cursor.
  Future<List<String>> upsertSalesFromSync(
    List<Sale> incoming, {
    required bool fromCloud,
  }) async {
    if (incoming.isEmpty) return const [];
    final watermark = await getRetentionWatermark();
    bool evicted(Sale s) =>
        watermark != null && s.isPaidInFull && s.createdAt.isBefore(watermark);

    if (await _useSqlite()) {
      final db = await _appDb.database;
      final applied = <String, Sale>{};
      await db.transaction((txn) async {
        final ids = incoming.map((s) => s.id).toSet().toList();
        final deleted = <String>{};
        final current = <String, (int, int)>{}; // id -> (updated_at, backed_up)
        for (var i = 0; i < ids.length; i += 400) {
          final chunk = ids.sublist(i, (i + 400).clamp(0, ids.length));
          final marks = List.filled(chunk.length, '?').join(',');
          final deadRows = await txn.query(
            AppDatabase.tableDeletedSaleIds,
            columns: ['id'],
            where: 'id IN ($marks)',
            whereArgs: chunk,
          );
          deleted.addAll(deadRows.map((r) => r['id'] as String));
          final rows = await txn.query(
            AppDatabase.tableSales,
            columns: ['id', 'updated_at', 'backed_up'],
            where: 'id IN ($marks)',
            whereArgs: chunk,
          );
          for (final r in rows) {
            current[r['id'] as String] = (
              (r['updated_at'] as int?) ?? 0,
              (r['backed_up'] as int?) ?? 0,
            );
          }
        }

        final batch = txn.batch();
        for (final sale in incoming) {
          if (deleted.contains(sale.id)) continue;
          final version = sale.updatedAt.millisecondsSinceEpoch;
          final existing = current[sale.id];
          if (existing == null && evicted(sale)) continue;
          if (existing == null || version > existing.$1) {
            _appDb.writeSaleMapToBatch(batch, sale.toMap(),
                backedUp: fromCloud);
            current[sale.id] = (version, fromCloud ? 1 : 0);
            applied[sale.id] = sale;
          } else if (fromCloud && version == existing.$1 && existing.$2 == 0) {
            batch.update(
              AppDatabase.tableSales,
              {'backed_up': 1},
              where: 'id = ? AND updated_at = ?',
              whereArgs: [sale.id, version],
            );
            current[sale.id] = (version, 1);
          }
        }
        await batch.commit(noResult: true);
      });
      if (applied.isNotEmpty) _cacheUpsert(applied.values);
      return applied.keys.toList();
    }

    // Fallback blob (no SQLite): same newest-wins rules.
    final deletedIds = (await _fallbackDeleted.readAll()).toSet();
    var applied = const <String>[];
    final saved = await _fallbackSales.mutate((sales) {
      final outcome = SyncMerge.newerWins<Sale>(
        existing: sales,
        incoming: incoming,
        idOf: (s) => s.id,
        versionOf: (s) => s.updatedAt,
        deletedIds: deletedIds,
        skipInsert: evicted,
      );
      if (!outcome.changed) return false;
      sales
        ..clear()
        ..addAll(outcome.merged);
      applied = outcome.applied.map((s) => s.id).toList();
      return true;
    });
    if (!saved) throw StateError('Failed to save synced sales.');
    return applied;
  }

  /// Drops every local sale row (not the tombstones).
  Future<void> clearAllLocalSales() async {
    if (await _useSqlite()) {
      final db = await _appDb.database;
      await db.transaction((txn) async {
        await txn.delete(AppDatabase.tableSales);
        await txn.delete(AppDatabase.tableSaleItems);
      });
      _generation++;
      _cache = <Sale>[];
      return;
    }
    await _fallbackSales.clear();
  }

  // ======================= CUSTOMER PAYMENTS =======================

  /// Applies a repayment of [amount] to [customerId]'s unpaid sales, oldest
  /// first (or only to [saleId]).
  ///
  /// The repayment is first written as one append-only, synced
  /// [CustomerPaymentEntry] (amount, time, device, per-sale allocation),
  /// then each sale's `amountPaid` is raised (still written for older
  /// versions). Two phones repaying the same receipt before they sync both
  /// keep their payment: [reconcilePayments] rebuilds the paid amount from
  /// the entries after every import. With [keepLeftoverAsCredit] the entry
  /// also records the leftover as store credit (the caller writes the
  /// credit ledger line).
  ///
  /// Throws when the payment entry cannot be saved: nothing is applied.
  Future<CustomerPaymentResult> recordCustomerPayment({
    required String customerId,
    required double amount,
    String? saleId,
    bool keepLeftoverAsCredit = false,
    String? note,
    DateTime? at,
  }) async {
    if (amount <= 0) {
      return const CustomerPaymentResult(
          updatedSales: [], leftover: 0.0, totalApplied: 0.0);
    }

    final unpaid = [
      for (final s in await _ledger())
        if (s.customerId == customerId &&
            s.amountDue > _epsilon &&
            (saleId == null || s.id == saleId))
          s,
    ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));

    final allocations = <PaymentAllocation>[];
    final updatedSales = <Sale>[];
    var remaining = amount;
    for (var i = 0; i < unpaid.length && remaining > _epsilon; i++) {
      final sale = unpaid[i];
      final due = sale.amountDue;
      final applied = remaining < due ? remaining : due;
      allocations.add(PaymentAllocation(
        saleId: sale.id,
        amount: applied,
        paidBefore: sale.amountPaid,
      ));
      updatedSales.add(sale.copyWith(amountPaid: sale.amountPaid + applied));
      remaining -= applied;
    }
    final leftover = remaining > _epsilon ? remaining : 0.0;
    final applied = amount - leftover;
    final credited = keepLeftoverAsCredit ? leftover : 0.0;
    if (allocations.isEmpty && credited <= 0) {
      return CustomerPaymentResult(
          updatedSales: const [], leftover: leftover, totalApplied: 0.0);
    }

    final payment = CustomerPaymentEntry(
      id: 'pay-${const Uuid().v4()}',
      customerId: customerId,
      amount: applied,
      creditedAmount: credited,
      allocations: allocations,
      deviceId: await InstallIdService.ensure(),
      note: note,
      createdAt: at ?? DateTime.now(),
    );
    if (!await CustomerPaymentRepository().insertEntry(payment)) {
      throw StateError('Could not save the payment.');
    }
    // The payment itself is already on record: a row that could not be
    // written is rebuilt from it straight away ([reconcilePayments]), so
    // the receipt does not keep showing as due and get paid twice. Rows
    // still failing are repaired by the reconcile at start-up and after
    // each sync import.
    final failed = <String>{};
    for (final sale in updatedSales) {
      if (!await updateSale(sale)) failed.add(sale.id);
    }
    if (failed.isNotEmpty) {
      try {
        await reconcilePayments(saleIds: failed);
      } catch (e) {
        debugPrint('SaleRepository: payment rows not repaired yet: $e');
      }
    }
    final saved = <Sale>[
      for (final sale in updatedSales) (await getSaleById(sale.id)) ?? sale,
    ];
    return CustomerPaymentResult(
      updatedSales: saved,
      leftover: leftover,
      totalApplied: applied,
      payment: payment,
    );
  }

  /// Raises each local sale's `amountPaid` to what its payment entries
  /// show ([PaymentLedger.effectiveAmountPaid]), so concurrent repayments
  /// from several phones all count. Only [saleIds] are checked when given.
  /// Repaid money that receipt edits already kept as store credit
  /// (`refund-<saleId>…` lines) is not counted again: the smaller receipt
  /// gave it back, so growing the receipt later books the new items as due.
  ///
  /// Every raise re-reads the row inside its write, so a newer version
  /// stored meanwhile (an import, a receipt edit) is never overwritten: the
  /// paid amount is only ever raised on the row as it is now.
  ///
  /// * [bump] (default): the raised row gets a new `updatedAt` and is
  ///   pushed, so it syncs on to every phone (older versions included).
  ///   Only for rows known to be the newest version: rows just imported,
  ///   and this phone's own repayments.
  /// * `bump: false`: a local repair. The stored `updatedAt` and backed-up
  ///   flag are kept, so a stale copy of a receipt reached only through a
  ///   newly synced payment never outranks the newer version the paying
  ///   phone pushes (which carries the payment already).
  ///
  /// Returns the raised sales.
  Future<List<Sale>> reconcilePayments({
    Set<String>? saleIds,
    bool bump = true,
  }) async {
    if (saleIds != null && saleIds.isEmpty) return const <Sale>[];
    final allocations = PaymentLedger.allocationsBySale(
      await CustomerPaymentRepository().getAll(),
    );
    if (allocations.isEmpty) return const <Sale>[];
    // Only sales a payment points at can change.
    final targets = <String>{
      for (final id in allocations.keys)
        if (saleIds == null || saleIds.contains(id)) id,
    };
    if (targets.isEmpty) return const <Sale>[];
    final keptBySale = CustomerLedger.repaidKeptBySale(
      await CustomerCreditRepository().getAll(),
    );
    final raised = <Sale>[];
    for (final sale in await _salesWithIds(targets)) {
      final mine = allocations[sale.id];
      if (mine == null) continue;
      final kept = keptBySale[sale.id] ?? 0;
      final effective =
          PaymentLedger.effectiveAmountPaid(sale, mine, keptAsCredit: kept);
      if (effective <= sale.amountPaid + _epsilon) continue;
      final updated =
          await _raisePaid(sale.id, mine, keptAsCredit: kept, bump: bump);
      if (updated != null) raised.add(updated);
    }
    return raised;
  }

  /// Start-up repair of a crash or failed write between a repayment's log
  /// entry and its sale rows. Rows reached by this phone's own payments
  /// ([deviceId]) are stamped and pushed (this phone recorded them, so its
  /// row is the one the others need); every other row is repaired locally
  /// only (`bump: false`). Returns the raised sales.
  ///
  /// Reads only the receipts payments point at, never the whole ledger: it
  /// runs at every start, and on Android the UI isolate shares the main
  /// thread, so loading thousands of receipts here froze the start screen.
  Future<List<Sale>> repairPaymentRows({required String deviceId}) async {
    final payments = await CustomerPaymentRepository().getAll();
    final own = <String>{
      for (final e in payments)
        if (e.deviceId == deviceId) ...e.saleIds,
    };
    if (own.isEmpty) return reconcilePayments(bump: false);
    final raised = await reconcilePayments(saleIds: own);
    final others = <String>{
      for (final id in PaymentLedger.allocationsBySale(payments).keys)
        if (!own.contains(id)) id,
    };
    return [
      ...raised,
      ...await reconcilePayments(saleIds: others, bump: false)
    ];
  }

  /// Raises sale [id]'s paid amount to what [allocations] show (less
  /// [keptAsCredit], see [reconcilePayments]), on the row
  /// as stored right now (read inside the write). With [bump] the row is
  /// stamped and marked for upload like [updateSale]; otherwise its
  /// `updatedAt` and backed-up flag are kept. Null when the row is gone,
  /// already paid that much, or could not be written.
  Future<Sale?> _raisePaid(
    String id,
    List<PaymentAllocation> allocations, {
    required double keptAsCredit,
    required bool bump,
  }) async {
    Sale? raise(Sale current) {
      final effective = PaymentLedger.effectiveAmountPaid(current, allocations,
          keptAsCredit: keptAsCredit);
      if (effective <= current.amountPaid + _epsilon) return null;
      return current.copyWith(
        amountPaid: effective,
        updatedAt: bump ? DateTime.now() : current.updatedAt,
      );
    }

    try {
      if (await _useSqlite()) {
        final db = await _appDb.database;
        Sale? written;
        await db.transaction((txn) async {
          final rows = await txn.query(
            AppDatabase.tableSales,
            columns: ['data', 'backed_up'],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );
          if (rows.isEmpty) return;
          final current = Sale.fromMap(Map<String, dynamic>.from(
              jsonDecode(rows.first['data'] as String) as Map));
          final next = raise(current);
          if (next == null) return;
          final backedUp =
              !bump && ((rows.first['backed_up'] as int?) ?? 0) == 1;
          final batch = txn.batch();
          _appDb.writeSaleMapToBatch(batch, next.toMap(), backedUp: backedUp);
          await batch.commit(noResult: true);
          written = next;
        });
        final result = written;
        if (result != null) _cacheUpsert([result]);
        return result;
      }
      Sale? written;
      final saved = await _fallbackSales.mutate((sales) {
        final index = sales.indexWhere((s) => s.id == id);
        if (index == -1) return false;
        final next = raise(sales[index]);
        if (next == null) return false;
        sales[index] = next;
        written = next;
        return true;
      });
      return saved ? written : null;
    } catch (e) {
      debugPrint('SaleRepository: paid amount not raised for $id: $e');
      return null;
    }
  }

  // ======================= TOMBSTONES =======================

  Future<List<String>> getDeletedSaleIds() async {
    if (!await _useSqlite()) return _fallbackDeleted.readAll();
    final cached = _deletedCache;
    if (cached != null) return cached.toList();
    final db = await _appDb.database;
    final rows = await db.query(
      AppDatabase.tableDeletedSaleIds,
      columns: ['id'],
    );
    final ids = {for (final r in rows) r['id'] as String};
    _deletedCache = ids;
    return ids.toList();
  }

  /// Applies tombstones from another device (row delete and tombstone in
  /// one transaction). Returns whether any local sale was removed; errors
  /// propagate so the import is retried.
  Future<bool> applyDeletedSaleIds(List<String> ids) async {
    if (ids.isEmpty) return false;
    if (await _useSqlite()) {
      final db = await _appDb.database;
      var removed = false;
      await db.transaction((txn) async {
        const countSql = 'SELECT COUNT(*) AS c FROM ${AppDatabase.tableSales}';
        final before = ((await txn.rawQuery(countSql)).first['c'] as int?) ?? 0;
        final batch = txn.batch();
        for (final id in ids) {
          batch
              .delete(AppDatabase.tableSales, where: 'id = ?', whereArgs: [id]);
          batch.insert(
            AppDatabase.tableDeletedSaleIds,
            {'id': id},
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
        await batch.commit(noResult: true);
        final after = ((await txn.rawQuery(countSql)).first['c'] as int?) ?? 0;
        removed = after < before;
      });
      _cacheRemove(ids);
      _deletedCache?.addAll(ids);
      return removed;
    }
    final dead = ids.toSet();
    var removed = false;
    final saved = await _fallbackSales.mutate((sales) {
      final before = sales.length;
      sales.removeWhere((s) => dead.contains(s.id));
      removed = sales.length < before;
      return removed;
    });
    if (!saved || !await _fallbackDeleted.addAll(dead)) {
      throw StateError('Failed to save deleted sales.');
    }
    return removed;
  }

  // ======================= RETENTION / BACKUP =======================

  /// Date below which paid sales are no longer kept locally (they remain in
  /// the cloud backup). Used by sync to avoid re-importing evicted rows.
  /// Null when retention has never run (or SQLite unavailable) so callers
  /// never skip importing data.
  Future<DateTime?> getRetentionWatermark() async {
    if (!await _useSqlite()) return null;
    final raw = await _appDb.getMeta(AppDatabase.metaRetentionFromMs);
    final ms = raw == null ? null : int.tryParse(raw);
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// Advances the retention watermark (never moves it backwards).
  Future<void> setRetentionWatermark(DateTime from) async {
    if (!await _useSqlite()) return;
    final current = await getRetentionWatermark();
    if (current != null && current.isAfter(from)) return;
    await _appDb.setMeta(
      AppDatabase.metaRetentionFromMs,
      from.millisecondsSinceEpoch.toString(),
    );
  }

  /// Sales whose current version has not been confirmed in the cloud yet
  /// (oldest edit first, at most [limit]). Returns null when SQLite is
  /// unavailable (no `backed_up` bookkeeping) so callers fall back to an
  /// `updatedAt` delta.
  Future<List<Sale>?> getSalesNotBackedUp({int limit = 900}) async {
    if (!await _useSqlite()) return null;
    final db = await _appDb.database;
    final rows = await db.query(
      AppDatabase.tableSales,
      columns: ['id'],
      where: 'backed_up = 0',
      orderBy: 'updated_at ASC',
      limit: limit,
    );
    if (rows.isEmpty) return const <Sale>[];
    final byId = {for (final s in await _ledger()) s.id: s};
    return [
      for (final r in rows)
        if (byId[r['id']] != null) byId[r['id']]!,
    ];
  }

  /// Marks sales as confirmed-backed-up after the cloud acknowledged the
  /// push. Only rows still at the pushed version are marked, so an edit made
  /// while the upload was in flight stays pending for the next push.
  Future<void> markSalesBackedUp(Map<String, DateTime> pushedVersions) async {
    if (pushedVersions.isEmpty || !await _useSqlite()) return;
    final db = await _appDb.database;
    final batch = db.batch();
    pushedVersions.forEach((id, version) {
      batch.update(
        AppDatabase.tableSales,
        {'backed_up': 1},
        where: 'id = ? AND updated_at <= ?',
        whereArgs: [id, version.millisecondsSinceEpoch],
      );
    });
    await batch.commit(noResult: true);
  }

  /// One-time migration (guarded by a prefs flag): older app versions
  /// uploaded sales without the `amountDue` field, so a new device's first
  /// sync (which queries `amountDue > 0` beyond the retention window) misses
  /// them. Marks local unpaid sales as not backed up so the next push
  /// re-uploads them with the field. Returns how many rows were re-queued.
  Future<int> requeueUnpaidSalesOnce() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(DataSlot.key(_unpaidReuploadFlag)) == true) return 0;
    var count = 0;
    if (await _useSqlite()) {
      final db = await _appDb.database;
      count = await db.update(
        AppDatabase.tableSales,
        {'backed_up': 0},
        where: 'amount_due > ? AND backed_up = 1',
        whereArgs: [_epsilon],
      );
    }
    // Without SQLite the first push selects sales by timestamp and uploads
    // every local sale anyway.
    await prefs.setBool(DataSlot.key(_unpaidReuploadFlag), true);
    return count;
  }

  /// Ids of paid, confirmed-backed-up sales created before [before].
  /// These are safe to evict locally (full history stays in the cloud).
  Future<List<String>> getEvictableSaleIds(DateTime before) async {
    if (!await _useSqlite()) return const [];
    final db = await _appDb.database;
    final rows = await db.query(
      AppDatabase.tableSales,
      columns: ['id'],
      where: 'created_at < ? AND amount_due <= ? AND backed_up = 1',
      whereArgs: [before.millisecondsSinceEpoch, _epsilon],
    );
    return rows.map((r) => r['id'] as String).toList();
  }

  /// Evict (drop locally) the given sales WITHOUT writing tombstones, so the
  /// cloud backup is preserved and the rows are not deleted on other devices.
  Future<int> evictSalesLocally(List<String> ids) async {
    if (ids.isEmpty || !await _useSqlite()) return 0;
    final db = await _appDb.database;
    var removed = 0;
    await db.transaction((txn) async {
      for (final id in ids) {
        removed += await txn.delete(
          AppDatabase.tableSales,
          where: 'id = ?',
          whereArgs: [id],
        );
      }
    });
    _cacheRemove(ids);
    return removed;
  }

  // ======================= INTERNALS =======================

  /// Upserts a single sale row. Any content write marks the row as not yet
  /// backed up so retention won't evict unsynced edits.
  Future<void> _writeSale(Database db, Sale sale) async {
    final batch = db.batch();
    _appDb.writeSaleMapToBatch(batch, sale.toMap(), backedUp: false);
    await batch.commit(noResult: true);
  }

  Future<bool> _fallbackSave(Sale sale) {
    return _fallbackSales.mutate((sales) {
      sales
        ..removeWhere((s) => s.id == sale.id)
        ..add(sale);
      return true;
    });
  }
}
