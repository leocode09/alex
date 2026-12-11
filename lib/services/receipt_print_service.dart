import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/sale.dart';
import '../providers/receipt_provider.dart';
import 'admin/usage_recorder.dart';
import 'printer_service.dart';

/// How many times each receipt was printed on this device (the first copy
/// is the original, later ones print "REPRINT #n").
class ReceiptPrintService {
  static const String _receiptPrintCountsKey = 'receipt_print_counts';

  /// Counts kept at most; the oldest entries go first.
  static const int maxEntries = 2000;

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
    return counts[saleId] ?? 0;
  }

  Future<int> getNextPrintNumber(String saleId) async {
    final currentCount = await getPrintCount(saleId);
    return currentCount + 1;
  }

  Future<void> markPrinted(String saleId, {required int printNumber}) async {
    final counts = await _loadPrintCounts();
    final currentCount = counts[saleId] ?? 0;
    if (printNumber > currentCount) {
      // Re-insert so the newest prints sit at the end (pruned last).
      counts.remove(saleId);
      counts[saleId] = printNumber;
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

  Future<Map<String, int>> _loadPrintCounts() async {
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

      final parsed = <String, int>{};
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (value is num) {
          parsed[entry.key] = value.toInt();
        }
      }
      return parsed;
    } catch (_) {
      return {};
    }
  }

  Future<void> _savePrintCounts(Map<String, int> counts) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_receiptPrintCountsKey, jsonEncode(counts));
  }
}
