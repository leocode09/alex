import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/sale.dart';
import '../providers/receipt_provider.dart';
import 'admin/usage_recorder.dart';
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
    final counts = await _loadPrintCounts();
    final before = counts.length;
    counts.removeWhere((id, _) => ids.contains(id));
    if (counts.length != before) await _savePrintCounts(counts);
  }

  Future<int> getPrintCount(String saleId) async {
    final counts = await _loadPrintCounts();
    return counts[saleId]?.count ?? 0;
  }

  Future<int> getNextPrintNumber(String saleId) async {
    final currentCount = await getPrintCount(saleId);
    return currentCount + 1;
  }

  Future<void> markPrinted(String saleId, {required int printNumber}) async {
    final counts = await _loadPrintCounts();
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
      await _savePrintCounts(counts);
      unawaited(UsageRecorder().recordReceiptPrinted());
    }
  }

  String buildPrintLabel(int printNumber) {
    if (printNumber <= 1) {
      return 'Original Print';
    }
    return 'Reprint #$printNumber';
  }

  /// Saved as `{saleId: {"c": count, "t": lastPrintedMs}}`. Older versions
  /// saved a bare count; those entries are treated as printed now, so they
  /// are kept for a full [maxAge].
  Future<Map<String, ({int count, int printedAtMs})>>
      _loadPrintCounts() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_receiptPrintCountsKey);
    if (raw == null || raw.isEmpty) {
      return {};
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return {};
      }

      final now = _clock().millisecondsSinceEpoch;
      final parsed = <String, ({int count, int printedAtMs})>{};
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
      return parsed;
    } catch (_) {
      return {};
    }
  }

  Future<void> _savePrintCounts(
      Map<String, ({int count, int printedAtMs})> counts) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _receiptPrintCountsKey,
      jsonEncode({
        for (final e in counts.entries)
          e.key: {'c': e.value.count, 't': e.value.printedAtMs},
      }),
    );
  }
}
