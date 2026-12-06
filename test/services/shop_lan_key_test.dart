import 'package:alex/services/cloud/shop_lan_key_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('phones of the same shop derive the same LAN key without a network',
      () {
    final a = ShopLanKeyService.keyForShop('shop-123');
    final b = ShopLanKeyService.keyForShop('shop-123');
    expect(a, b);
    expect(ShopLanKeyService.tagFor(a), ShopLanKeyService.tagFor(b));
  });

  test('different shops get different keys and tags', () {
    final a = ShopLanKeyService.keyForShop('shop-123');
    final b = ShopLanKeyService.keyForShop('shop-456');
    expect(a, isNot(b));
    expect(ShopLanKeyService.tagFor(a), isNot(ShopLanKeyService.tagFor(b)));
  });

  test('the key does not contain the shop id', () {
    expect(ShopLanKeyService.keyForShop('shop-123'), isNot(contains('shop-123')));
  });
}
