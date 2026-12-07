import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A country whose local phone numbers (`07…`) sign-in understands.
@immutable
class PhoneCountry {
  const PhoneCountry(this.isoCode, this.name, this.dialCode);

  final String isoCode;
  final String name;

  /// Digits only, without `+`.
  final String dialCode;

  @override
  String toString() => '$name (+$dialCode)';
}

/// Countries offered on the sign-in and sign-up screens. A number typed
/// with its own `+` country code works whatever is selected.
class PhoneCountries {
  const PhoneCountries._();

  static const PhoneCountry rwanda = PhoneCountry('RW', 'Rwanda', '250');

  static const List<PhoneCountry> all = [
    rwanda,
    PhoneCountry('ZW', 'Zimbabwe', '263'),
    PhoneCountry('UG', 'Uganda', '256'),
    PhoneCountry('KE', 'Kenya', '254'),
    PhoneCountry('TZ', 'Tanzania', '255'),
    PhoneCountry('BI', 'Burundi', '257'),
    PhoneCountry('CD', 'DR Congo', '243'),
    PhoneCountry('ZM', 'Zambia', '260'),
    PhoneCountry('MW', 'Malawi', '265'),
    PhoneCountry('MZ', 'Mozambique', '258'),
    PhoneCountry('ZA', 'South Africa', '27'),
    PhoneCountry('BW', 'Botswana', '267'),
  ];

  static PhoneCountry? byDialCode(String? dialCode) {
    for (final c in all) {
      if (c.dialCode == dialCode) return c;
    }
    return null;
  }

  static PhoneCountry? byIso(String? iso) {
    if (iso == null) return null;
    final upper = iso.toUpperCase();
    for (final c in all) {
      if (c.isoCode == upper) return c;
    }
    return null;
  }

  static const String _prefsKey = 'auth_phone_country';

  /// The last country used on this phone, else the phone's region, else
  /// Rwanda.
  static Future<PhoneCountry> preferred() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = byDialCode(prefs.getString(_prefsKey));
      if (saved != null) return saved;
    } catch (_) {}
    final region =
        WidgetsBinding.instance.platformDispatcher.locale.countryCode;
    return byIso(region) ?? rwanda;
  }

  static Future<void> remember(PhoneCountry country) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, country.dialCode);
    } catch (_) {}
  }
}
