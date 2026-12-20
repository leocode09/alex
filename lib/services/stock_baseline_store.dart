import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'data_slot.dart';

/// When this phone first received each product from sync, keyed by product
/// id, as that record's `updatedAt`. Movements created at or before it are
/// already included in the received stock (see StockReconciler). Entries
/// older than [_keep] are dropped: movements that old no longer arrive.
class StockBaselineStore {
  StockBaselineStore._();
  static final StockBaselineStore instance = StockBaselineStore._();

  static const String _prefsKey = 'stock_sync_baselines';
  static const Duration _keep = Duration(days: 60);

  Map<String, DateTime>? _cache;

  Future<Map<String, DateTime>> load() async {
    final cached = _cache;
    if (cached != null) return Map.of(cached);
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(DataSlot.key(_prefsKey));
    final map = <String, DateTime>{};
    if (raw != null) {
      try {
        (jsonDecode(raw) as Map<String, dynamic>).forEach((id, ms) {
          if (ms is int) map[id] = DateTime.fromMillisecondsSinceEpoch(ms);
        });
      } catch (_) {
        // Corrupt entry: start over (worst case a few deltas apply twice).
      }
    }
    _cache = map;
    return Map.of(map);
  }

  /// Drops the in-memory copy (the data slot changed).
  void resetCache() => _cache = null;

  /// Forgets every baseline (local data wiped).
  Future<void> clear() async {
    _cache = <String, DateTime>{};
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(DataSlot.key(_prefsKey));
  }

  Future<void> record(Map<String, DateTime> baselines) async {
    if (baselines.isEmpty) return;
    final map = await load();
    map.addAll(baselines);
    final cutoff = DateTime.now().subtract(_keep);
    map.removeWhere((_, at) => at.isBefore(cutoff));
    _cache = map;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      DataSlot.key(_prefsKey),
      jsonEncode({
        for (final e in map.entries) e.key: e.value.millisecondsSinceEpoch,
      }),
    );
  }
}
