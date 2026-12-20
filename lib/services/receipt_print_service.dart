import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/sale.dart';
import '../providers/receipt_provider.dart';
import 'admin/usage_recorder.dart';
import 'database_helper.dart';
import 'printer_service.dart';

/// How many times each receipt was printed on this device (the first copy
/// is the original, later ones print "REPRINT #n").
///
/// Counts are dropped by age, not by number: a receipt's count must
/// outlive its local copy (cloud history can still be reopened and
/// reprinted), and a lost count would print a second "original" without
/// the reprint PIN.
class ReceiptPrintService {
  ReceiptPrintService({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  static const String _receiptPrintCountsKey = 'receipt_print_counts';

  /// Counts of receipts last printed longer ago than this are forgotten.
  static const Duration maxAge = Duration(days: 180);

  /// Safety cap on the number of counts kept (the least recently printed
  /// go first), far above what [maxAge] leaves in a busy shop.
  static const int maxEntries = 50000;

  /// Prints [sale] on [printer] and records the copy, as one job on the
  /// printer's queue ([PrinterService.printNumbered]), so two prints of the
  /// same receipt fired together get numbers 1 and 2, never 1 twice.
  /// Returns the print number used.
  Future<int> printSale(
    PrinterService printer,
    Sale sale,
    ReceiptSettings settings,
  ) {
    return printer.printNumbered(
      sale,
      settings,
      nextNumber: () => getNextPrintNumber(sale.id),
      markPrinted: (n) => markPrinted(sale.id, printNumber: n),
    );
  }

  /// Forgets the counts of [saleIds] (deleted or evicted receipts).
  Future<void> remove(Iterable<String> saleIds) async {
    final ids = saleIds.toSet();
    if (ids.isEmpty) return;
    final counts = await _counts();
    final before = counts.length;
    counts.removeWhere((id, _) => ids.contains(id));
    if (counts.length != before) await _persist();
  }

  Future<int> getPrintCount(String saleId) async {
    final counts = await _counts();
    return counts[saleId]?.count ?? 0;
  }

  Future<int> getNextPrintNumber(String saleId) async {
    final currentCount = await getPrintCount(saleId);
    return currentCount + 1;
  }

  Future<void> markPrinted(String saleId, {required int printNumber}) async {
    final counts = await _counts();
    final currentCount = counts[saleId]?.count ?? 0;
    if (printNumber > currentCount) {
      final now = _clock();
      final cutoff = now.subtract(maxAge).millisecondsSinceEpoch;
      counts.removeWhere((_, c) => c.printedAtMs < cutoff);
      // Re-insert so the newest prints sit at the end (capped last).
      counts.remove(saleId);
      counts[saleId] =
          (count: printNumber, printedAtMs: now.millisecondsSinceEpoch);
      while (counts.length > maxEntries) {
        counts.remove(counts.keys.first);
      }
      await _persist();
      unawaited(UsageRecorder().recordReceiptPrinted());
    }
  }

  String buildPrintLabel(int printNumber) {
    if (printNumber <= 1) {
      return 'Original Print';
    }
    return 'Reprint #$printNumber';
  }

  // The counts are read once and kept in memory: a shop that printed every
  // receipt for months holds tens of thousands of them, and decoding and
  // re-encoding that JSON on the UI isolate several times per printed
  // receipt froze the till. Saves are encoded off the UI isolate when large
  // and run one at a time, each writing the latest counts.
  static Map<String, PrintCount>? _cache;
  static Future<Map<String, PrintCount>>? _loading;
  static Future<bool> _saveTail = Future<bool>.value(true);
  static bool _dirty = false;
  static bool _readFailed = false;

  /// The data slot is changing: waits for the queued save, then drops the
  /// counts so the next print reads the active slot's.
  static Future<void> resetForDataSlot() async {
    await _saveTail;
    _cache = null;
    _loading = null;
    _dirty = false;
    _readFailed = false;
  }

  /// Whether counts are waiting to be saved.
  static bool get hasUnsaved => _dirty;

  /// Tests: forget the in-memory counts (SharedPreferences was reset).
  @visibleForTesting
  static void debugReset() {
    _cache = null;
    _loading = null;
    _dirty = false;
    _readFailed = false;
    _saveTail = Future<bool>.value(true);
  }

  Future<Map<String, PrintCount>> _counts() {
    final cached = _cache;
    if (cached != null) return Future.value(cached);
    return _loading ??= () async {
      try {
        // A save still queued must land before the stored value is read.
        await _saveTail;
        final String? raw;
        try {
          raw = await StorageHelper().getData(_receiptPrintCountsKey);
        } catch (e) {
          // Printing must keep working; the stored counts are left alone
          // (not overwritten by this session's) and read again next start.
          if (kDebugMode) debugPrint('ReceiptPrintService: read failed: $e');
          _readFailed = true;
          return _cache ??= <String, PrintCount>{};
        }
        final now = _clock().millisecondsSinceEpoch;
        final parsed = raw == null || raw.isEmpty
            ? <String, PrintCount>{}
            : raw.length > _isolateChars
                ? await compute(_parsePrintCounts, (raw, now))
                : _parsePrintCounts((raw, now));
        return _cache ??= parsed;
      } finally {
        _loading = null;
      }
    }();
  }

  Future<bool> _persist() {
    _dirty = true;
    final next = _saveTail.then((_) async {
      final snapshot = _cache;
      if (!_dirty || snapshot == null || _readFailed) return true;
      _dirty = false;
      try {
        // compute() copies the map when it is called, so later changes to
        // the cache cannot reach the encode.
        final encoded = snapshot.length > _isolateEntries
            ? await compute(_encodePrintCounts, snapshot)
            : _encodePrintCounts(snapshot);
        if (await StorageHelper().saveData(_receiptPrintCountsKey, encoded)) {
          return true;
        }
      } catch (e) {
        if (kDebugMode) debugPrint('ReceiptPrintService: save failed: $e');
      }
      _dirty = true; // Retried by the next save.
      return false;
    });
    _saveTail = next;
    return next;
  }

  static const int _isolateChars = 50000;
  static const int _isolateEntries = 1000;
}

/// One receipt's print count and when it was last printed.
typedef PrintCount = ({int count, int printedAtMs});

/// Parses `{saleId: {"c": count, "t": lastPrintedMs}}`. Older versions saved
/// a bare count; those entries are treated as printed at [input].$2, so they
/// are kept for a full [ReceiptPrintService.maxAge]. Unreadable data counts
/// as empty. Top-level so it can run in a background isolate.
Map<String, PrintCount> _parsePrintCounts((String, int) input) {
  final (raw, now) = input;
  final parsed = <String, PrintCount>{};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return parsed;
    for (final entry in decoded.entries) {
      final value = entry.value;
      if (value is num) {
        parsed[entry.key] = (count: value.toInt(), printedAtMs: now);
      } else if (value is Map && value['c'] is num) {
        final at = value['t'];
        parsed[entry.key] = (
          count: (value['c'] as num).toInt(),
          printedAtMs: at is num ? at.toInt() : now,
        );
      }
    }
  } catch (_) {
    return <String, PrintCount>{};
  }
  return parsed;
}

String _encodePrintCounts(Map<String, PrintCount> counts) => jsonEncode({
      for (final e in counts.entries)
        e.key: {'c': e.value.count, 't': e.value.printedAtMs},
    });
