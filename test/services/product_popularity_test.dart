import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/inventory_movement.dart';
import 'package:alex/models/product.dart';
import 'package:alex/services/product_popularity.dart';

final DateTime now = DateTime(2026, 12, 14, 12);

Product product(String id, String name, {int addedDaysAgo = 100}) => Product(
  id: id,
  name: name,
  price: 1000,
  stock: 10,
  createdAt: now.subtract(Duration(days: addedDaysAgo)),
);

InventoryMovement sold(
  String productId, {
  double daysAgo = 1,
  String reason = 'sale',
}) => InventoryMovement(
  id: 'm-$productId-$daysAgo-$reason',
  productId: productId,
  productName: productId,
  delta: -1,
  stockBefore: 11,
  stockAfter: 10,
  reason: reason,
  createdAt: now.subtract(Duration(minutes: (daysAgo * 24 * 60).round())),
);

List<String> names(List<Product> products) => [
  for (final p in products) p.name,
];

void main() {
  final redBull = product('rb', 'Red Bull');
  final arachide = product('ar', 'Arachide');
  final arabica = product('ab', 'Arabica coffee');
  final fanta = product('fa', 'Fanta');

  test('most sold first; never sold after, newest added first', () {
    final newItem = product('nw', 'New item', addedDaysAgo: 1);
    final p = ProductPopularity.fromMovements([
      sold('fa', daysAgo: 1),
      sold('fa', daysAgo: 2),
      sold('fa', daysAgo: 3),
      sold('rb', daysAgo: 1),
    ], now: now);
    expect(names(p.sort([arachide, redBull, newItem, fanta])), [
      'Fanta',
      'Red Bull',
      'New item',
      'Arachide',
    ]);
  });

  test('recent sales outweigh older ones', () {
    final p = ProductPopularity.fromMovements([
      // Three sales a month ago against two this week.
      sold('rb', daysAgo: 30),
      sold('rb', daysAgo: 31),
      sold('rb', daysAgo: 32),
      sold('fa', daysAgo: 1),
      sold('fa', daysAgo: 2),
    ], now: now);
    expect(names(p.sort([redBull, fanta])), ['Fanta', 'Red Bull']);
  });

  test('only sale lines count (no restocks, deletes or counts)', () {
    final p = ProductPopularity.fromMovements([
      sold('rb', reason: 'restock'),
      sold('rb', reason: 'sale_delete'),
      sold('rb', reason: 'variance_count'),
      sold('fa'),
    ], now: now);
    expect(p.scoreOf('rb'), 0);
    expect(names(p.sort([redBull, fanta])), ['Fanta', 'Red Bull']);
  });

  test('search keeps every match, best seller on top', () {
    final p = ProductPopularity.fromMovements([
      sold('ab', daysAgo: 1),
      sold('ab', daysAgo: 2),
      sold('ar', daysAgo: 1),
    ], now: now);
    // "ara" matches all three names below.
    final matches = [arachide, product('ca', 'Caramel bar'), arabica];
    expect(names(p.sort(matches, 'Ara')), [
      'Arabica coffee',
      'Arachide',
      'Caramel bar',
    ]);
  });

  test('a name that only holds the letters goes last, best seller or not', () {
    final p = ProductPopularity.fromMovements([sold('ab', daysAgo: 1)],
        now: now);
    expect(names(p.sort([arabica, product('rb', 'RB Cola')], 'rb')),
        ['RB Cola', 'Arabica coffee']);
  });

  test('equal popularity: a name starting with the search comes first', () {
    final p = ProductPopularity.empty;
    final caramel = product('ca', 'Caramel bar', addedDaysAgo: 1);
    expect(names(p.sort([caramel, arachide], 'ara')), [
      'Arachide',
      'Caramel bar',
    ]);
    // Without a search: newest added first.
    expect(names(p.sort([arachide, caramel])), ['Caramel bar', 'Arachide']);
  });
}
