import '../config/phone_countries.dart';

/// Stateless formatting of people, devices and phone numbers for display
/// (admin, onboarding and team pages).
///
/// Not to be confused with `IdentityLabel` (lib/services/identity_label.dart),
/// the live store of the signed-in person's display name.
class DisplayFormat {
  const DisplayFormat._();

  static String deviceName(Map<String, dynamic> data) {
    return _nonEmpty(data['deviceName']) ?? 'Unregistered device';
  }

  static String memberName(
    Map<String, dynamic> data, {
    required String uid,
  }) {
    return _nonEmpty(data['displayName']) ??
        'Unnamed member (${shortId(uid)})';
  }

  static String shortId(String value) {
    final trimmed = value.trim();
    if (trimmed.length <= 8) {
      return trimmed;
    }
    return trimmed.substring(0, 8);
  }

  /// "+263 784 712 870" for a number written with its country code
  /// (`+…`, `00…`, or the bare digits of a phone key). A local number such
  /// as "0784712870" is shown as typed: which country it belongs to is not
  /// known here, so no code is guessed.
  static String phone(String? value) {
    final raw = value?.trim();
    if (raw == null || raw.isEmpty) {
      return '';
    }
    var digits = raw.replaceAll(RegExp(r'\D'), '');
    if (digits.startsWith('00')) {
      digits = digits.substring(2);
    } else if (digits.startsWith('0') || digits.length < 9) {
      return raw;
    }
    final country = _countryOf(digits);
    if (country == null) {
      return raw.startsWith('+') ? raw : '+$digits';
    }
    final rest = digits.substring(country.dialCode.length);
    final groups = <String>[];
    for (var i = 0; i < rest.length; i += 3) {
      groups.add(rest.substring(i, i + 3 > rest.length ? rest.length : i + 3));
    }
    return '+${country.dialCode} ${groups.join(' ')}';
  }

  static PhoneCountry? _countryOf(String digits) {
    PhoneCountry? best;
    for (final c in PhoneCountries.all) {
      if (digits.startsWith(c.dialCode) &&
          (best == null || c.dialCode.length > best.dialCode.length)) {
        best = c;
      }
    }
    return best;
  }

  static String? _nonEmpty(Object? value) {
    final text = value is String ? value.trim() : '';
    return text.isEmpty ? null : text;
  }
}
