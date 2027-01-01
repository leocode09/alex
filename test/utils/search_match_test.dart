import 'package:alex/models/product.dart';
import 'package:alex/utils/search_match.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  int? rank(String q, String name, {String? code}) =>
      searchRank(q, names: [name], codes: [code]);

  test('letters in order find a name', () {
    for (final q in ['dp', 'DZ', 'dm', 'd z', 'damp', 'zm', 'dpzm', ' DP ']) {
      expect(rank(q, 'DAMP ZM'), isNotNull, reason: q);
    }
    for (final q in ['pd', 'zd', 'dpx', 'ddd']) {
      expect(rank(q, 'DAMP ZM'), isNull, reason: q);
    }
  });

  test('as typed first, then from the first letter, then anywhere', () {
    expect(rank('amp', 'DAMP ZM'), 0);
    expect(rank('dz', 'DAMP ZM'), 1);
    expect(rank('az', 'DAMP ZM'), 2);
    expect(rank('', 'DAMP ZM'), 0);
    expect(rank('?', 'DAMP ZM'), isNull);
  });

  test('codes match only as typed', () {
    expect(rank('789', 'Soap', code: '6001789'), 0);
    expect(rank('617', 'Soap', code: '6001789'), isNull);
  });

  test('products: by name, barcode or category', () {
    final p = Product(
        id: 'p',
        name: 'PET440ML',
        price: 1,
        stock: 1,
        barcode: '6001',
        category: 'Drinks');
    for (final q in ['p4', 'petml', '600', 'drink']) {
      expect(productMatchesQuery(p, q), isTrue, reason: q);
    }
    expect(productMatchesQuery(p, 'dnk'), isFalse);
  });

  test('a list falls back to letters only when nothing matches as typed', () {
    List<String> find(String q) => searchOrLetters(
        ['Rice', 'Premium juice', 'Soap'], q,
        exact: (s) => s.toLowerCase().contains(q), names: (s) => [s]);
    expect(find('rice'), ['Rice']);
    expect(find('sp'), ['Soap']);
    expect(find('pmj'), ['Premium juice']);
    expect(find('zz'), isEmpty);
    expect(find(''), hasLength(3));
  });
}
