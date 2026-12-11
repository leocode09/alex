import 'package:alex/helpers/display_format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DisplayFormat', () {
    test('device name falls back to Unregistered device', () {
      expect(DisplayFormat.deviceName({'deviceName': 'Maggie'}), 'Maggie');
      expect(DisplayFormat.deviceName(const {}), 'Unregistered device');
    });

    test('formats numbers written with a country code', () {
      expect(DisplayFormat.phone('+250788123456'), '+250 788 123 456');
      expect(DisplayFormat.phone('00263784712870'), '+263 784 712 870');
      expect(DisplayFormat.phone('263784712870'), '+263 784 712 870');
      expect(DisplayFormat.phone('27821234567'), '+27 821 234 567');
    });

    test('groups a bare phone key after its longest dial code', () {
      // The login and register screens preview the account a number maps
      // to with the key UserAuthService.normalizePhone builds.
      expect(DisplayFormat.phone('263784712870'), '+263 784 712 870');
      expect(DisplayFormat.phone('250788123456'), '+250 788 123 456');
    });

    test('never guesses a country for a local number', () {
      expect(DisplayFormat.phone('0784712870'), '0784712870');
      expect(DisplayFormat.phone(''), '');
      expect(DisplayFormat.phone(null), '');
    });

    test('memberName never uses hardware ids as the title', () {
      expect(
        DisplayFormat.memberName(const {}, uid: 'abcdefghijklmnop'),
        'Unnamed member (abcdefgh)',
      );
    });
  });
}
