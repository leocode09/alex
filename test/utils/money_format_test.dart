import 'package:alex/models/shop_app_settings.dart';
import 'package:alex/providers/receipt_provider.dart';
import 'package:alex/services/shop_app_settings_service.dart';
import 'package:alex/utils/money_format.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => MoneyFormat.current = MoneyFormat.defaults);

  group('default format keeps the historical output', () {
    test('dollar sign and two decimals', () {
      expect(formatMoney(12.5), r'$12.50');
      expect(formatMoney(0), r'$0.00');
      expect(formatMoney(1234567.891), r'$1234567.89');
      // Same as the hardcoded '\$${x.toStringAsFixed(2)}' it replaces.
      for (final v in [0.005, 3.333, 99.999, 1e6 + 0.125]) {
        expect(formatMoney(v), '\$${v.toStringAsFixed(2)}');
      }
    });

    test('negative amounts keep the sign after the symbol', () {
      expect(formatMoney(-3), r'$-3.00');
      for (final v in [-3, -0.5, -12.345, -1e6]) {
        expect(formatMoney(v), '\$${v.toStringAsFixed(2)}');
      }
    });

    test('an amount that rounds to zero has no sign', () {
      expect(formatMoney(-0.001), r'$0.00');
      expect(formatMoney(-0.0), r'$0.00');
    });

    test('grouping is opt-in', () {
      expect(formatMoney(1234567.891, grouped: true), r'$1,234,567.89');
      expect(formatMoney(999, grouped: true), r'$999.00');
      expect(formatMoney(-1000, grouped: true), r'$-1,000.00');
    });
  });

  group('shop currency', () {
    test('codes get a space, no decimals for RWF', () {
      MoneyFormat.current = const MoneyFormat(symbol: 'RWF', decimalDigits: 0);
      expect(formatMoney(1500), 'RWF 1500');
      expect(formatMoney(1500.6, grouped: true), 'RWF 1,501');
      expect(formatMoney(-250), 'RWF -250');
      expect(formatMoney(-0.4), 'RWF 0');
    });

    test('an empty symbol prints the bare number', () {
      const f = MoneyFormat(symbol: '', decimalDigits: 1);
      expect(f.format(2.25), '2.3');
    });

    test('compact form', () {
      expect(MoneyFormat.defaults.compact(950), r'$950.00');
      expect(MoneyFormat.defaults.compact(12500), r'$12.5K');
      expect(MoneyFormat.defaults.compact(4000), r'$4K');
      expect(MoneyFormat.defaults.compact(3200000), r'$3.2M');
      expect(MoneyFormat.defaults.compact(-150000), r'$-150K');
      // Rounding up into the next unit moves to the next suffix.
      expect(MoneyFormat.defaults.compact(999950), r'$1M');
      expect(MoneyFormat.defaults.compact(999.96e6), r'$1B');
      expect(MoneyFormat.defaults.compact(99960), r'$100K');
      expect(
        const MoneyFormat(symbol: 'RWF', decimalDigits: 0).compact(2500000),
        'RWF 2.5M',
      );
    });

    test('printable drops non-ASCII symbol characters', () {
      expect(const MoneyFormat(symbol: '₣').printable.symbol, '');
      expect(const MoneyFormat(symbol: 'FRw').printable,
          const MoneyFormat(symbol: 'FRw'));
      expect(const MoneyFormat(symbol: '€ EUR').printable.symbol, 'EUR');
    });
  });

  group('stored with the receipt settings', () {
    test('missing keys (older devices) read as the default', () {
      expect(MoneyFormat.fromMap(null), MoneyFormat.defaults);
      expect(MoneyFormat.fromMap({'shopName': 'A'}), MoneyFormat.defaults);
      expect(
        ReceiptSettings.fromMap({'shopName': 'A'}).money,
        MoneyFormat.defaults,
      );
    });

    test('invalid values fall back or are clamped', () {
      expect(
        MoneyFormat.fromMap({
          MoneyFormat.symbolKey: 42,
          MoneyFormat.decimalsKey: 9,
        }),
        const MoneyFormat(decimalDigits: MoneyFormat.maxDecimalDigits),
      );
      expect(
        MoneyFormat.fromMap({MoneyFormat.decimalsKey: -1.0}).decimalDigits,
        0,
      );
    });

    test('round-trips without touching the other receipt keys', () {
      final settings = ReceiptSettings(
        shopName: 'Kigali Mart',
        money: const MoneyFormat(symbol: 'RWF', decimalDigits: 0),
      );
      final map = settings.toMap();
      expect(map['shopName'], 'Kigali Mart');
      expect(map[MoneyFormat.symbolKey], 'RWF');
      expect(map[MoneyFormat.decimalsKey], 0);
      final back = ReceiptSettings.fromMap(map);
      expect(back.money, settings.money);
      expect(back.shopName, 'Kigali Mart');
      expect(back.copyWith(phone: '1').money, settings.money);
    });

    test('a synced currency change updates MoneyFormat.current', () async {
      // No widget has built the receipt settings notifier here.
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final applied = await ShopAppSettingsService().mergeIncoming(
        ShopAppSettings(
          receipt: const {
            MoneyFormat.symbolKey: 'RWF',
            MoneyFormat.decimalsKey: 0,
          },
          updatedAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
      );
      expect(applied, isTrue);
      expect(
        MoneyFormat.current,
        const MoneyFormat(symbol: 'RWF', decimalDigits: 0),
      );
    });
  });
}
