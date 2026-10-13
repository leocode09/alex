import 'package:alex/services/cloud/user_auth_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('UserAuthService.normalizePhone', () {
    test('every common Rwandan form maps to the same key', () {
      const forms = [
        '0781234567',
        '781234567',
        '+250 781 234 567',
        '+250 0781234567',
        '250781234567',
        '00250781234567',
        '(078) 123-4567',
      ];
      for (final raw in forms) {
        expect(UserAuthService.normalizePhone(raw), '250781234567',
            reason: raw);
      }
    });

    test('empty and non-digit input normalize to empty', () {
      expect(UserAuthService.normalizePhone(''), '');
      expect(UserAuthService.normalizePhone('abc'), '');
    });

    test('foreign international numbers are kept', () {
      expect(UserAuthService.normalizePhone('+254 712 345 678'),
          '254712345678');
      expect(UserAuthService.normalizePhone('0044 20 7946 0958'),
          '442079460958');
    });

    test('legacy normalization differs only for the new rules', () {
      expect(UserAuthService.legacyNormalizePhone('0781234567'),
          '250781234567');
      expect(UserAuthService.legacyNormalizePhone('781234567'), '781234567');
      expect(UserAuthService.legacyNormalizePhone('+250 0781234567'),
          '2500781234567');
    });
  });

  group('UserAuthService.phoneKeyFromEmail', () {
    test('reads the key from the synthetic email', () {
      final email = UserAuthService.syntheticEmail('250781234567');
      expect(email, '250781234567@phone.alex-pos.app');
      expect(UserAuthService.phoneKeyFromEmail(email), '250781234567');
    });

    test('rejects other domains and malformed values', () {
      expect(UserAuthService.phoneKeyFromEmail(null), isNull);
      expect(UserAuthService.phoneKeyFromEmail('admin@example.com'), isNull);
      expect(UserAuthService.phoneKeyFromEmail('@phone.alex-pos.app'), isNull);
      expect(UserAuthService.phoneKeyFromEmail('250781234567'), isNull);
    });
  });
}
