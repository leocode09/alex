import 'package:alex/models/category.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/providers/category_provider.dart';
import 'package:alex/providers/product_provider.dart';
import 'package:alex/repositories/category_repository.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Product _product(String id, String? category) =>
    Product(id: id, name: id, price: 1, stock: 1, category: category);

void main() {
  test('countProductsByCategory skips products without a category', () {
    expect(
      countProductsByCategory([
        _product('a', 'Food'),
        _product('b', 'Food'),
        _product('c', 'Drinks'),
        _product('d', null),
        _product('e', ''),
      ]),
      {'Food': 2, 'Drinks': 1},
    );
  });

  test('mergeCategoryNames unions, drops blanks and sorts', () {
    expect(
      mergeCategoryNames(['food', 'Drinks', ' '], ['Drinks', 'apples']),
      ['apples', 'Drinks', 'food'],
    );
  });

  test('productSaleLines lists one product\'s lines, newest first', () {
    Sale sale(String id, DateTime at, List<String> productIds) => Sale(
          id: id,
          items: [
            for (final p in productIds)
              SaleItem(productId: p, productName: p, quantity: 1, price: 1),
          ],
          total: productIds.length.toDouble(),
          paymentMethod: 'Cash',
          employeeId: 'e',
          createdAt: at,
        );
    final lines = productSaleLines([
      sale('s1', DateTime(2026, 1, 1), ['a', 'b']),
      sale('s2', DateTime(2026, 1, 3), ['a']),
      sale('s3', DateTime(2026, 1, 2), ['b']),
    ], 'a');
    expect([for (final l in lines) l.sale.id], ['s2', 's1']);
  });

  group('live categories', () {
    late ProviderContainer container;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await CategoryRepository().replaceAllCategories(const []);
      await ProductRepository().replaceAllProducts(const []);
      container = ProviderContainer();
    });
    tearDown(() => container.dispose());

    test('a category added on the Categories page is offered at once',
        () async {
      container.listen(categoryChoicesProvider, (_, __) {});
      await container.read(categoriesListProvider.notifier).loadCategories();
      expect(container.read(categoryChoicesProvider), isNot(contains('Tools')));

      final ok = await container.read(categoriesListProvider.notifier).addCategory(
            Category(id: 'cat_tools', name: 'Tools'),
          );
      expect(ok, isTrue);
      expect(container.read(categoryNamesProvider).value, contains('Tools'));
      expect(container.read(categoryChoicesProvider), contains('Tools'));
    });

    test('product counts follow local product changes', () async {
      container.listen(categoryProductCountsProvider, (_, __) {});
      expect(await container.read(categoryProductCountsProvider.future),
          isEmpty);

      final added = await container
          .read(productNotifierProvider.notifier)
          .addProduct(_product('hammer', 'Tools'));
      expect(added, isTrue);
      expect(await container.read(categoryProductCountsProvider.future),
          {'Tools': 1});
    });
  });
}
