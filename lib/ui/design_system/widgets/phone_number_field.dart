import 'package:flutter/material.dart';

import '../../../config/phone_countries.dart';
import '../../../helpers/display_format.dart';
import '../../../services/cloud/user_auth_service.dart';

/// Phone input with a country picker for local numbers (`07…`). Below the
/// field it shows the full number the account will use, so a Zimbabwe
/// number is never silently read as Rwandan.
class PhoneNumberField extends StatelessWidget {
  const PhoneNumberField({
    super.key,
    required this.controller,
    required this.country,
    required this.onCountryChanged,
    this.textInputAction = TextInputAction.next,
    this.previewLabel = 'Account number',
  });

  final TextEditingController controller;
  final PhoneCountry country;
  final ValueChanged<PhoneCountry> onCountryChanged;
  final TextInputAction textInputAction;

  /// Prefix of the line that shows the resulting number.
  final String previewLabel;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final key = UserAuthService.normalizePhone(
          value.text,
          countryCode: country.dialCode,
        );
        return TextFormField(
          controller: controller,
          keyboardType: TextInputType.phone,
          textInputAction: textInputAction,
          decoration: InputDecoration(
            labelText: 'Phone number',
            prefixIcon: _CountryPicker(
              country: country,
              onChanged: onCountryChanged,
            ),
            helperText: key.length >= 9
                ? '$previewLabel: ${DisplayFormat.phone(key)}'
                : 'Numbers starting with 0 use the country on the left.',
          ),
          validator: (v) {
            final t = v?.trim() ?? '';
            if (t.isEmpty) return 'Phone number is required';
            if (!RegExp(r'\d').hasMatch(t)) {
              return 'Enter a valid phone number';
            }
            return null;
          },
        );
      },
    );
  }
}

class _CountryPicker extends StatelessWidget {
  const _CountryPicker({required this.country, required this.onChanged});

  final PhoneCountry country;
  final ValueChanged<PhoneCountry> onChanged;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<PhoneCountry>(
      tooltip: 'Country',
      initialValue: country,
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (final c in PhoneCountries.all)
          PopupMenuItem(value: c, child: Text('${c.name}  +${c.dialCode}')),
      ],
      child: Padding(
        padding: const EdgeInsets.only(left: 12, right: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('+${country.dialCode}',
                style: const TextStyle(fontWeight: FontWeight.w600)),
            const Icon(Icons.arrow_drop_down, size: 20),
          ],
        ),
      ),
    );
  }
}
