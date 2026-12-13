import 'package:flutter/foundation.dart';

/// How money is written across the app: the shop's currency symbol and
/// the number of decimal digits.
///
/// Stored with the receipt settings (the synced shop settings `receipt`
/// map, keys [symbolKey] and [decimalsKey]) so every device of a shop
/// shows the same currency. The default reproduces the app's historical
/// output (`$12.50`, `$-3.00`), so nothing changes until the owner picks
/// a currency.
///
/// Widgets read it through `moneyFormatProvider`; code without a
/// `WidgetRef` (printing, exports) uses [MoneyFormat.current], which the
/// receipt settings keep up to date.
@immutable
class MoneyFormat {
  const MoneyFormat({
    this.symbol = defaultSymbol,
    this.decimalDigits = defaultDecimalDigits,
  });

  static const String defaultSymbol = r'$';
  static const int defaultDecimalDigits = 2;
  static const int maxDecimalDigits = 3;

  /// Keys in the receipt settings map.
  static const String symbolKey = 'currencySymbol';
  static const String decimalsKey = 'currencyDecimals';

  static const MoneyFormat defaults = MoneyFormat();

  /// Currency symbol or code, e.g. `$`, `RWF`, `FRw`.
  final String symbol;

  /// Digits after the decimal point (0 for currencies like RWF).
  final int decimalDigits;

  static MoneyFormat _current = defaults;

  /// The shop's format, for code that cannot watch a provider.
  static MoneyFormat get current => _current;
  static set current(MoneyFormat value) => _current = value;

  /// Reads the format from a receipt settings map; missing or invalid
  /// values fall back to the defaults (older devices never wrote them).
  factory MoneyFormat.fromMap(Map<String, dynamic>? map) {
    if (map == null) return defaults;
    final rawSymbol = map[symbolKey];
    final rawDecimals = map[decimalsKey];
    final symbol = rawSymbol is String ? rawSymbol.trim() : defaultSymbol;
    final decimals = rawDecimals is num
        ? rawDecimals.toInt().clamp(0, maxDecimalDigits)
        : defaultDecimalDigits;
    return MoneyFormat(symbol: symbol, decimalDigits: decimals);
  }

  Map<String, dynamic> toMap() => {
        symbolKey: symbol,
        decimalsKey: decimalDigits,
      };

  /// `$12.50`, `$-3.00`, `RWF 1,500` (with [grouped]).
  ///
  /// A one-character symbol is written against the number; a code such as
  /// `RWF` gets a space. [grouped] adds thousands separators. The minus
  /// sign follows the symbol, as the hardcoded `'\$${x.toStringAsFixed(2)}'`
  /// this replaces always printed it; an amount that rounds to zero has no
  /// sign (`$0.00`, not `$-0.00`).
  String format(num value, {bool grouped = false}) {
    final digits = _digits(value.abs(), grouped: grouped);
    final negative = value < 0 && double.parse(digits.replaceAll(',', '')) != 0;
    return _withSymbol('${negative ? '-' : ''}$digits');
  }

  static const _units = [(1e3, 'K'), (1e6, 'M'), (1e9, 'B')];

  /// Short form for tight spaces: `$950.00`, `$12.5K`, `$3.2M`.
  /// Values under a thousand use [format]. A value that rounds up to the
  /// next unit moves to the next suffix (`$1M`, not `$1000K`).
  String compact(num value) {
    final magnitude = value.abs();
    if (magnitude < 1000) return format(value);
    var unit = magnitude >= 1e9
        ? 2
        : magnitude >= 1e6
            ? 1
            : 0;
    String text;
    while (true) {
      final scaled = magnitude / _units[unit].$1;
      text = scaled.toStringAsFixed(scaled >= 100 ? 0 : 1);
      if (double.parse(text) < 1000 || unit == _units.length - 1) break;
      unit++;
    }
    if (text.endsWith('.0')) text = text.substring(0, text.length - 2);
    return _withSymbol('${value < 0 ? '-' : ''}$text${_units[unit].$2}');
  }

  /// The same format with a symbol a thermal printer can print: ESC/POS
  /// default code pages only cover ASCII, so other characters are dropped.
  MoneyFormat get printable {
    final ascii = String.fromCharCodes(
      symbol.runes.where((r) => r >= 0x20 && r < 0x7F),
    ).trim();
    return ascii == symbol
        ? this
        : MoneyFormat(
            symbol: ascii,
            decimalDigits: decimalDigits,
          );
  }

  String _withSymbol(String digits) {
    if (symbol.isEmpty) return digits;
    return symbol.runes.length == 1 ? '$symbol$digits' : '$symbol $digits';
  }

  String _digits(num magnitude, {required bool grouped}) {
    final fixed = magnitude.toStringAsFixed(decimalDigits);
    if (!grouped) return fixed;
    final dot = fixed.indexOf('.');
    final whole = dot < 0 ? fixed : fixed.substring(0, dot);
    final fraction = dot < 0 ? '' : fixed.substring(dot);
    final buffer = StringBuffer();
    for (var i = 0; i < whole.length; i++) {
      if (i > 0 && (whole.length - i) % 3 == 0) buffer.write(',');
      buffer.write(whole[i]);
    }
    return '$buffer$fraction';
  }

  @override
  bool operator ==(Object other) =>
      other is MoneyFormat &&
      other.symbol == symbol &&
      other.decimalDigits == decimalDigits;

  @override
  int get hashCode => Object.hash(symbol, decimalDigits);

  @override
  String toString() => 'MoneyFormat($symbol, $decimalDigits)';
}

/// [value] in the shop's currency, e.g. `$12.50`. See [MoneyFormat.format].
String formatMoney(num value, {bool grouped = false}) =>
    MoneyFormat.current.format(value, grouped: grouped);

/// Short form of [value], e.g. `$12.5K`. See [MoneyFormat.compact].
String formatMoneyCompact(num value) => MoneyFormat.current.compact(value);
