import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show inMemoryDatabasePath;

import 'package:alex/models/account_state.dart';
import 'package:alex/models/product.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/json_blob_store.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/data_slot.dart';
import 'package:alex/services/database_helper.dart';
import 'package:alex/services/db/app_database.dart';
import 'package:alex/services/pin_service.dart';
import 'package:alex/services/shop_pin_service.dart';
import 'package:alex/services/shop_switch_service.dart';
import 'package:alex/services/stock_baseline_store.dart';
import 'package:alex/services/sync_service.dart';
import 'package:alex/ui/pages/sales/sales_cart.dart';
import 'package:alex/utils/money_format.dart';

const _a = 'shopA';
const _b = 'shopB';
const _uid = 'owner-uid';

ShopSelection _select(String active) =>
    ShopSelection(homeShopId: _a, activeShopId: active, uid: _uid);

Sale _sale(String id) => Sale(
      id: id,
      items: [
        SaleItem(productId: 'p', productName: 'Soap', quantity: 1, price: 1),
      ],
      total: 1,
      paymentMethod: 'cash',
      employeeId: 'tester',
      createdAt: DateTime.now(),
    );

Future<List<String>> _productIds() async =>
    [for (final p in await ProductRepository().getAllProducts()) p.id];

Future<List<String>> _saleIds() async =>
    [for (final s in await SaleRepository().getAllSales()) s.id];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Directory? tmp;

  Future<void> reset({required bool files}) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DataSlot.debugReset();
    tmp = await Directory.systemTemp.createTemp('alex_slots_');
    StorageHelper.debugDirectory = files ? tmp : null;
    StorageHelper.debugReset();
    JsonBlobStore.resetAllCaches();
    StockBaselineStore.instance.resetCache();
    await AppDatabase.instance
        .debugReset(path: '${tmp!.path}${Platform.pathSeparator}ledger.db');
    SaleRepository.debugReset();
  }

  tearDown(() async {
    await AppDatabase.instance.debugReset(path: inMemoryDatabasePath);
    SaleRepository.debugReset();
    StorageHelper.debugDirectory = null;
    StorageHelper.debugReset();
    JsonBlobStore.resetAllCaches();
    DataSlot.debugReset();
    try {
      await tmp?.delete(recursive: true);
    } catch (_) {}
  });

  test('slot names, keys and file names', () {
    expect(DataSlot.slotFor(_a, homeShopId: _a), '');
    expect(DataSlot.slotFor('x/y.z', homeShopId: _a), 'xyz');
    expect(DataSlot.key('cart'), 'cart');
    expect(DataSlot.storeFolder, ['store']);
    expect(DataSlot.databaseFileName('alex_pos.db'), 'alex_pos.db');
  });

  for (final files in [true, false]) {
    test(
        'each shop keeps its own catalog, sales and settings '
        '(${files ? 'files' : 'preferences'})', () async {
      await reset(files: files);
      final now = DateTime.now();
      await ProductRepository().insertProduct(
          Product(id: 'a1', name: 'Soap', price: 1, stock: 5, updatedAt: now));
      await SaleRepository().insertSale(_sale('sa1'));
      await SyncService().setLocalDataShopId(_a);
      await StockBaselineStore.instance.record({'a1': now});
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('receipt_settings',
          jsonEncode({'shopName': 'Alex Shop', 'currencySymbol': 'US\$'}));

      await ShopDataSlots.switchTo(_select(_b));

      expect(DataSlot.current, _b);
      expect(DataSlot.key('cart'), 'slot.$_b.cart');
      expect(await _productIds(), isEmpty);
      expect(await _saleIds(), isEmpty);
      expect(await SyncService().localDataShopId(), isNull);
      expect(await StockBaselineStore.instance.load(), isEmpty);
      // The new shop has no currency yet: the default, not the old shop's.
      expect(MoneyFormat.current, MoneyFormat.defaults);
      if (files) {
        expect(
            Directory([tmp!.path, 'shops', _b, 'store']
                    .join(Platform.pathSeparator))
                .existsSync(),
            isTrue);
      }

      await ProductRepository().insertProduct(
          Product(id: 'b1', name: 'Salt', price: 2, stock: 3, updatedAt: now));
      await SaleRepository().insertSale(_sale('sb1'));
      await SyncService().setLocalDataShopId(_b);

      await ShopDataSlots.switchTo(_select(_a));

      expect(DataSlot.current, '');
      expect(await _productIds(), ['a1']);
      expect(await _saleIds(), ['sa1']);
      expect(await SyncService().localDataShopId(), _a);
      expect((await StockBaselineStore.instance.load()).keys, ['a1']);
      expect(MoneyFormat.current.symbol, 'US\$');

      await ShopDataSlots.switchTo(_select(_b));
      expect(await _productIds(), ['b1']);
      expect(await _saleIds(), ['sb1']);
      expect(await SyncService().localDataShopId(), _b);

      // A restart opens the shop picked last.
      DataSlot.debugReset();
      await DataSlot.load();
      expect(DataSlot.current, _b);
      expect(DataSlot.selectedShopFor(_uid), _b);
      expect(DataSlot.selectedShopFor('someone-else'), isNull);
    });
  }

  test('a write made right before the switch stays in its own shop', () async {
    await reset(files: true);
    final repo = ProductRepository();
    // Not awaited: the switch must let it land in shop A first.
    final pending = repo
        .insertProduct(Product(id: 'late', name: 'Late', price: 1, stock: 1));
    await ShopDataSlots.switchTo(_select(_b));
    await pending;
    expect(await _productIds(), isEmpty);
    await ShopDataSlots.switchTo(_select(_a));
    expect(await _productIds(), ['late']);
  });

  test('the open cart belongs to its shop', () async {
    await reset(files: false);
    final cart = SalesCart();
    final soap = Product(id: 'a1', name: 'Soap', price: 1, stock: 5);
    expect(cart.add(soap), isTrue);
    await pumpEventQueue();

    await DataSlot.select(_select(_b));
    await pumpEventQueue();
    expect(cart.isEmpty, isTrue);

    await DataSlot.select(_select(_a));
    await pumpEventQueue();
    expect(cart.lines.map((l) => l.productId), ['a1']);
    cart.dispose();
  });

  group('PIN on a shop switch', () {
    final pin = PinService.instance;
    const owner = AccountState(
      stage: AccountStage.approved,
      shopId: _a,
      role: AccountRole.owner,
    );

    Future<void> setUpPin() async {
      SharedPreferences.setMockInitialValues({
        'user_pin': '1234',
        'pin_is_set': true,
        'pin_shop_id': _a,
        'pin_preferences': jsonEncode({'login': true}),
      });
      pin.resetForTest();
      pin.debugAccountOverride = () => owner;
      pin.debugInstallId = () async => 'this-phone';
      ShopPinService().resetForTest();
      await pin.load();
      expect(await pin.verifyPin('1234'), isTrue);
    }

    tearDown(pin.resetForTest);

    test('a shop without a PIN takes this phone\'s, still unlocked', () async {
      await setUpPin();
      await pin.prepareShopSwitch(_b, const ShopPinFetchResult.missing());
      expect(pin.current.shopId, _b);
      expect(await pin.getStoredPin(), '1234');
      expect(pin.current.sessionVerified, isTrue);
    });

    test("a shop with a PIN gives the owner that shop's PIN", () async {
      await setUpPin();
      await pin.prepareShopSwitch(
          _b,
          const ShopPinFetchResult.found(
              ShopPinConfig(pin: '9999', preferences: {'login': true})));
      expect(pin.current.shopId, _b);
      expect(await pin.getStoredPin(), '9999');
      expect(pin.current.usesShopOwnerPin, isFalse);
      // The owner who switched keeps working.
      expect(pin.current.sessionVerified, isTrue);
    });
  });
}
