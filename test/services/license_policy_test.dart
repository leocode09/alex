import 'package:alex/models/license_policy.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LicensePolicy.fromDocs', () {
    test('missing docs mean unrestricted', () {
      final policy = LicensePolicy.fromDocs();
      expect(policy, LicensePolicy.unrestricted);
      expect(policy.blockReason(), isNull);
      for (final f in FeatureKey.values) {
        expect(policy.isFeatureEnabled(f), isTrue);
        expect(policy.isPinForced(f), isFalse);
      }
    });

    test('wrong field types are ignored instead of throwing', () {
      final policy = LicensePolicy.fromDocs(
        shop: {
          'enabled': 'no',
          'licenseExpiresAt': 42.5,
          'notice': 7,
          'featureFlags': ['sales'],
          'pinForcedFlags': 'sales',
        },
        device: {'blocked': 'true'},
      );
      expect(policy, LicensePolicy.unrestricted);
    });

    test('reads shop licence fields and the device block', () {
      final expiry = DateTime(2030, 1, 2, 23, 59, 59);
      final policy = LicensePolicy.fromDocs(
        shop: {
          'enabled': true,
          'licenseExpiresAt': Timestamp.fromDate(expiry),
          'notice': '  Pay your bill  ',
          'featureFlags': {'sales': false, 'unknownKey': false, 'reports': 1},
          'pinForcedFlags': {'printing': true, 'sales': false},
        },
        device: {'blocked': true},
      );
      expect(policy.expiresAt, expiry);
      expect(policy.notice, 'Pay your bill');
      expect(policy.shopFlags, {FeatureKey.sales: false});
      expect(policy.pinForced, {FeatureKey.printing});
      expect(policy.deviceBlocked, isTrue);
    });

    test('accepts ISO strings and epoch millis for the expiry', () {
      final at = DateTime(2031, 5, 6);
      expect(
        LicensePolicy.fromDocs(
          shop: {'licenseExpiresAt': at.toIso8601String()},
        ).expiresAt,
        at,
      );
      expect(
        LicensePolicy.fromDocs(
          shop: {'licenseExpiresAt': at.millisecondsSinceEpoch},
        ).expiresAt,
        at,
      );
      expect(
        LicensePolicy.fromDocs(shop: {'licenseExpiresAt': 'garbage'}).expiresAt,
        isNull,
      );
    });
  });

  group('LicensePolicy equality', () {
    test('equal content compares equal regardless of map order', () {
      final a = LicensePolicy.fromDocs(shop: {
        'featureFlags': {'sales': false, 'reports': true},
        'pinForcedFlags': {'printing': true, 'sales': true},
      });
      final b = LicensePolicy.fromDocs(shop: {
        'featureFlags': {'reports': true, 'sales': false},
        'pinForcedFlags': {'sales': true, 'printing': true},
      });
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('any field change breaks equality', () {
      const base = LicensePolicy();
      expect(base == const LicensePolicy(enabled: false), isFalse);
      expect(base == const LicensePolicy(deviceBlocked: true), isFalse);
      expect(base == const LicensePolicy(notice: 'x'), isFalse);
      expect(
        base == LicensePolicy(expiresAt: DateTime(2030)),
        isFalse,
      );
      expect(
        base == const LicensePolicy(shopFlags: {FeatureKey.sales: false}),
        isFalse,
      );
      expect(
        base == const LicensePolicy(pinForced: {FeatureKey.sales}),
        isFalse,
      );
    });
  });

  group('LicensePolicy blocks', () {
    test('disabled shop wins over everything', () {
      final policy = LicensePolicy(
        enabled: false,
        deviceBlocked: true,
        expiresAt: DateTime(2000),
      );
      expect(policy.blockReason()!.title, 'Application disabled');
      expect(policy.isFeatureEnabled(FeatureKey.sales), isFalse);
    });

    test('blocked device locks every feature', () {
      const policy = LicensePolicy(deviceBlocked: true);
      expect(policy.blockReason()!.title, 'Device blocked');
      expect(policy.isFeatureEnabled(FeatureKey.reports), isFalse);
    });

    test('expiry is evaluated against the given time', () {
      final policy = LicensePolicy(expiresAt: DateTime(2030, 1, 1));
      expect(policy.blockReason(now: DateTime(2029, 12, 31)), isNull);
      expect(
        policy.blockReason(now: DateTime(2030, 1, 2))!.title,
        'License expired',
      );
      expect(policy.isExpiredAt(DateTime(2030, 1, 1, 0, 0, 1)), isTrue);
    });

    test('feature flags only disable their own feature', () {
      const policy = LicensePolicy(shopFlags: {FeatureKey.cloudSync: false});
      expect(policy.isFeatureEnabled(FeatureKey.cloudSync), isFalse);
      expect(policy.isFeatureEnabled(FeatureKey.sales), isTrue);
    });
  });
}
