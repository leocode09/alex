import 'dart:math';

import 'package:alex/models/account_state.dart';
import 'package:alex/services/cloud/account_service.dart';
import 'package:flutter_test/flutter_test.dart';

const _uid = 'u1';
const _shopId = 's1';

AccountDocView _doc(Map<String, dynamic> data, {bool fromCache = false}) =>
    AccountDocView(exists: true, data: data, fromCache: fromCache);

const _missing = AccountDocView();
const _missingCached = AccountDocView(fromCache: true);

Map<String, dynamic> _shop({
  String status = AccountApproval.statusApproved,
  String ownerUid = 'owner',
  Map<String, dynamic> extra = const {},
}) =>
    {
      'name': 'Dime Shop',
      'code': 'ABC234',
      'ownerUid': ownerUid,
      'ownerName': 'Olive',
      AccountApproval.fieldStatus: status,
      ...extra,
    };

Map<String, dynamic> _member({
  String role = AccountApproval.roleStaff,
  String status = AccountApproval.statusApproved,
  Map<String, dynamic> extra = const {},
}) =>
    {
      'uid': _uid,
      'role': role,
      'displayName': 'Sam',
      AccountApproval.fieldStatus: status,
      ...extra,
    };

AccountReduction _reduce(
  AccountDocView shop,
  AccountDocView member, {
  Map<String, dynamic>? profile,
}) =>
    AccountReducer.reduce(
      uid: _uid,
      shopId: _shopId,
      shop: shop,
      member: member,
      profile: profile,
      phoneKey: '250781234567',
    );

void main() {
  group('AccountReducer — shop doc', () {
    test('server-confirmed missing shop is gone → noAccount', () {
      final r = _reduce(_missing, _doc(_member()));
      expect(r.gone, isTrue);
      expect(r.state?.stage, AccountStage.noAccount);
      expect(r.state?.uid, _uid);
    });

    test('soft-deleted shop is gone', () {
      final r = _reduce(_doc(_shop(extra: {'deleted': true})), _doc(_member()));
      expect(r.gone, isTrue);
    });

    test('missing shop from cache keeps the last state', () {
      final r = _reduce(_missingCached, _doc(_member()));
      expect(r.gone, isFalse);
      expect(r.state, isNull);
    });

    test('denied shop + confirmed-missing member → removed', () {
      final r = _reduce(AccountDocView.deniedView, _missing);
      expect(r.gone, isTrue);
    });

    test('denied shop with a member doc keeps the last state', () {
      expect(_reduce(AccountDocView.deniedView, _doc(_member())).state, isNull);
      expect(_reduce(AccountDocView.deniedView, _missingCached).gone, isFalse);
    });
  });

  group('AccountReducer — owner', () {
    test('pending business → businessPending owner', () {
      final r = _reduce(
        _doc(_shop(
            ownerUid: _uid, status: AccountApproval.statusPendingSystemAdmin)),
        _doc(_member(role: AccountApproval.roleOwner)),
      );
      expect(r.state?.stage, AccountStage.businessPending);
      expect(r.state?.role, AccountRole.owner);
      expect(r.repairOwner, isFalse);
    });

    test('rejected business carries the reason', () {
      final r = _reduce(
        _doc(_shop(
          ownerUid: _uid,
          status: AccountApproval.statusRejected,
          extra: {AccountApproval.fieldRejectionReason: 'Bad name'},
        )),
        _missing,
      );
      expect(r.state?.stage, AccountStage.businessRejected);
      expect(r.state?.rejectionReason, 'Bad name');
      expect(r.gone, isFalse);
    });

    test('approved owner with a correct member doc', () {
      final r = _reduce(
        _doc(_shop(ownerUid: _uid)),
        _doc(_member(role: AccountApproval.roleOwner)),
      );
      expect(r.state?.stage, AccountStage.approved);
      expect(r.state?.isOwner, isTrue);
      expect(r.state?.shopCode, 'ABC234');
      expect(r.repairOwner, isFalse);
    });

    test('approved owner with missing (confirmed) member doc → repair', () {
      final r = _reduce(_doc(_shop(ownerUid: _uid)), _missing);
      expect(r.state?.stage, AccountStage.approved);
      expect(r.repairOwner, isTrue);
    });

    test('approved owner whose doc says staff/pending → repair', () {
      final r = _reduce(
        _doc(_shop(ownerUid: _uid)),
        _doc(_member(status: AccountApproval.statusPendingOwner)),
      );
      expect(r.state?.stage, AccountStage.approved);
      expect(r.repairOwner, isTrue);
    });

    test('owner member doc missing only in cache → no repair yet', () {
      final r = _reduce(_doc(_shop(ownerUid: _uid)), _missingCached);
      expect(r.state?.stage, AccountStage.approved);
      expect(r.state?.fromCache, isTrue);
      expect(r.repairOwner, isFalse);
    });
  });

  group('AccountReducer — staff', () {
    test('confirmed-missing member doc is noAccount, not pending', () {
      final r = _reduce(_doc(_shop()), _missing);
      expect(r.gone, isTrue);
      expect(r.state?.stage, AccountStage.noAccount);
      expect(r.state?.allowsAppAccess, isFalse);
    });

    test('member missing only in cache keeps the last state', () {
      final r = _reduce(_doc(_shop()), _missingCached);
      expect(r.state, isNull);
      expect(r.gone, isFalse);
    });

    test('pendingOwner → staffPending (app access, no shop approval)', () {
      final r = _reduce(
        _doc(_shop()),
        _doc(_member(status: AccountApproval.statusPendingOwner)),
      );
      expect(r.state?.stage, AccountStage.staffPending);
      expect(r.state?.allowsAppAccess, isTrue);
      expect(r.state?.hasShopApproval, isFalse);
      expect(r.state?.canShareWithShopPeers, isTrue);
    });

    test('rejected → staffRejected with reason', () {
      final r = _reduce(
        _doc(_shop()),
        _doc(_member(
          status: AccountApproval.statusRejected,
          extra: {AccountApproval.fieldRejectionReason: 'Unknown person'},
        )),
      );
      expect(r.state?.stage, AccountStage.staffRejected);
      expect(r.state?.rejectionReason, 'Unknown person');
    });

    test('approved staff', () {
      final r = _reduce(_doc(_shop()), _doc(_member()));
      expect(r.state?.stage, AccountStage.approved);
      expect(r.state?.role, AccountRole.staff);
      expect(r.state?.shopId, _shopId);
      expect(r.state?.fromCache, isFalse);
    });

    test('legacy member doc without status counts as approved', () {
      final r = _reduce(_doc(_shop()), _doc({'uid': _uid, 'role': 'staff'}));
      expect(r.state?.stage, AccountStage.approved);
    });

    test('staff of a business not approved by the admin → noAccount', () {
      final r = _reduce(
        _doc(_shop(status: AccountApproval.statusPendingSystemAdmin)),
        _doc(_member(status: AccountApproval.statusPendingOwner)),
      );
      expect(r.gone, isFalse);
      expect(r.state?.stage, AccountStage.noAccount);
      expect(r.state?.linkedShopId, isNull);
      expect(r.state?.rejectionReason, contains('Dime Shop'));
    });

    test('cached docs mark the state fromCache', () {
      final r = _reduce(
        _doc(_shop(), fromCache: true),
        _doc(_member()),
      );
      expect(r.state?.fromCache, isTrue);
    });
  });

  group('AccountReducer — identity fields', () {
    test('profile name/phone win over member doc', () {
      final r = _reduce(
        _doc(_shop()),
        _doc(_member(extra: {'phone': '0788000000'})),
        profile: {'displayName': 'Samuel', 'phone': '+250 781 234 567'},
      );
      expect(r.state?.displayName, 'Samuel');
      expect(r.state?.phone, '+250 781 234 567');
    });

    test('phone falls back to the trusted phone key', () {
      final r = _reduce(_doc(_shop()), _doc({'uid': _uid, 'role': 'staff'}));
      expect(r.state?.phone, '+250781234567');
    });
  });

  group('AccountService helpers', () {
    test('shop codes normalize to uppercase alphanumerics', () {
      expect(AccountService.normalizeShopCode(' abc-234 '), 'ABC234');
      expect(AccountService.normalizeShopCode('a b c 2 3 4'), 'ABC234');
    });

    test('generated codes use the unambiguous alphabet', () {
      final rng = Random(7);
      for (var i = 0; i < 200; i++) {
        final code = AccountService.generateShopCode(rng);
        expect(code.length, AccountService.codeLength);
        for (final ch in code.split('')) {
          expect(AccountService.codeAlphabet, contains(ch));
        }
        expect(code, isNot(matches(RegExp('[01OIL]'))));
      }
    });

    test('retry backoff doubles from 5 s and caps at 10 minutes', () {
      expect(AccountService.retryDelay(0), const Duration(seconds: 5));
      expect(AccountService.retryDelay(1), const Duration(seconds: 10));
      expect(AccountService.retryDelay(4), const Duration(seconds: 80));
      expect(AccountService.retryDelay(7), const Duration(minutes: 10));
      expect(AccountService.retryDelay(50), const Duration(minutes: 10));
    });
  });

  group('AccountState persistence round-trip', () {
    test('toJson/fromJson keeps the gate-relevant fields', () {
      const state = AccountState(
        stage: AccountStage.staffPending,
        shopId: _shopId,
        shopName: 'Dime Shop',
        shopCode: 'ABC234',
        role: AccountRole.staff,
        displayName: 'Sam',
        phone: '+250781234567',
        uid: _uid,
      );
      final restored = AccountState.fromJson(state.toJson());
      expect(restored, state);
      expect(restored?.copyWithFromCache(true).allowsAppAccess, isTrue);
    });
  });
}
