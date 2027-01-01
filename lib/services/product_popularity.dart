import 'dart:math' as math;

import '../models/inventory_movement.dart';
import '../models/product.dart';

/// How popular each product is, from the stock movement log: every sale
/// line ('sale' movement) counts once, weighted by age so last week's best
/// sellers beat last month's (the weight halves every [halfLife]). The log
/// keeps the last 35 days of a busy shop (see InventoryMovementRepository),
/// it syncs between phones, and it is already in memory for the stock
/// pages, so this costs one pass over at most 4000 entries.
///
/// Order ([compare]): most popular first; equal scores by the most recent
/// sale; products never sold (in the log) newest added first; then by name.
/// With a search query, among equals a name that starts with the query
/// comes before one that only contains it.
class ProductPopularity {
  ProductPopularity._(this._scores, this._lastSoldMs);

  /// No sales known: newest added first, then by name.
  static final ProductPopularity empty = ProductPopularity._(
    const <String, double>{},
    const <String, int>{},
  );

  /// Sale lines this old count half as much.
  static const Duration halfLife = Duration(days: 14);

  factory ProductPopularity.fromMovements(
    Iterable<InventoryMovement> movements, {
    required DateTime now,
  }) {
    final nowMs = now.millisecondsSinceEpoch;
    final halfLifeMs = halfLife.inMilliseconds;
    final scores = <String, double>{};
    final lastSold = <String, int>{};
    for (final m in movements) {
      if (m.reason != 'sale' || m.productId.isEmpty) continue;
      final atMs = m.createdAt.millisecondsSinceEpoch;
      final ageMs = math.max(0, nowMs - atMs);
      scores[m.productId] =
          (scores[m.productId] ?? 0) + math.pow(0.5, ageMs / halfLifeMs);
      final last = lastSold[m.productId];
      if (last == null || atMs > last) lastSold[m.productId] = atMs;
    }
    return ProductPopularity._(scores, lastSold);
  }

  final Map<String, double> _scores;
  final Map<String, int> _lastSoldMs;

  /// Age-weighted sale count of [productId] (0 when never sold).
  double scoreOf(String productId) => _scores[productId] ?? 0;

  /// When [productId] last sold (epoch ms), or null.
  int? lastSoldMs(String productId) => _lastSoldMs[productId];

  /// Negative when [a] goes before [b]. [query] is the search text (any
  /// case), or empty.
  int compare(Product a, Product b, [String query = '']) {
    final byScore = scoreOf(b.id).compareTo(scoreOf(a.id));
    if (byScore != 0) return byScore;
    final bySale = (lastSoldMs(b.id) ?? 0).compareTo(lastSoldMs(a.id) ?? 0);
    if (bySale != 0) return bySale;
    final q = query.trim().toLowerCase();
    if (q.isNotEmpty) {
      final aPrefix = a.name.toLowerCase().startsWith(q);
      final bPrefix = b.name.toLowerCase().startsWith(q);
      if (aPrefix != bPrefix) return aPrefix ? -1 : 1;
    }
    final byAdded = b.createdAt.compareTo(a.createdAt);
    if (byAdded != 0) return byAdded;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  /// [products] in [compare] order (a new list). In a search, names that
  /// only hold its letters go after everything that contains it.
  List<Product> sort(Iterable<Product> products, [String query = '']) {
    final q = query.trim().toLowerCase();
    final list = List<Product>.of(products);
    if (q.isEmpty) return list..sort(compare);
    final ranks = {for (final p in list) p.id: productSearchRank(p, q) ?? 3};
    return list
      ..sort((a, b) {
        final byRank = ranks[a.id]!.compareTo(ranks[b.id]!);
        return byRank != 0 ? byRank : compare(a, b, q);
      });
  }
}
