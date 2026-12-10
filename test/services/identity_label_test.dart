import 'package:alex/helpers/display_format.dart';
import 'package:alex/models/account_state.dart';
import 'package:alex/services/identity_label.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await IdentityLabel.update('Device');
  });

  group('IdentityLabel', () {
    test('falls back to Device when nothing is cached', () async {
      await IdentityLabel.initialize();
      expect(IdentityLabel.current, IdentityLabel.fallback);
    });

    test('persists the display name', () async {
      await IdentityLabel.update('Maggie');
      expect(IdentityLabel.current, 'Maggie');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(IdentityLabel.preferenceKey), 'Maggie');
    });

    test('updateFromAccount ignores empty names', () async {
      await IdentityLabel.update('Maggie');
      await IdentityLabel.updateFromAccount(AccountState.signedOut);
      expect(IdentityLabel.current, 'Maggie');
    });

    test('updateFromAccount applies a signed-in display name', () async {
      await IdentityLabel.updateFromAccount(
        const AccountState(
          stage: AccountStage.approved,
          displayName: '  Kudzi  ',
        ),
      );
      expect(IdentityLabel.current, 'Kudzi');
    });

    test('never uses a blank update', () async {
      await IdentityLabel.update('Maggie');
      await IdentityLabel.update('   ');
      expect(IdentityLabel.current, 'Maggie');
    });
  });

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
