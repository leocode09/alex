import 'package:alex/models/account_state.dart';
import 'package:alex/services/shop_peer_gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ShopPeerGate.evaluate', () {
    test('allows an approved member with a shop id', () {
      const account = AccountState(
        stage: AccountStage.approved,
        shopId: 'shop-a',
      );

      final result = ShopPeerGate.evaluate(account);

      expect(result.isAllowed, isTrue);
      expect(result.shopId, 'shop-a');
      expect(result.statusCode, isNull);
    });

    test('lets staff awaiting owner approval share with their shop', () {
      const account = AccountState(
        stage: AccountStage.staffPending,
        shopId: 'shop-a',
      );

      final result = ShopPeerGate.evaluate(account);

      expect(result.isAllowed, isTrue);
      expect(result.shopId, 'shop-a');
    });

    test('allows local sharing when cloud is down but a shop is linked', () {
      const account = AccountState(
        stage: AccountStage.unknown,
        shopId: 'shop-offline',
        firebaseUnavailable: true,
      );

      final result = ShopPeerGate.evaluate(account);

      expect(result.isAllowed, isTrue);
      expect(result.shopId, 'shop-offline');
    });

    test('matches AccountState.canShareWithShopPeers for every stage', () {
      for (final stage in AccountStage.values) {
        for (final shopId in [null, '', ' shop-a ']) {
          final account = AccountState(stage: stage, shopId: shopId);
          expect(
            ShopPeerGate.evaluate(account).isAllowed,
            account.canShareWithShopPeers,
            reason: '${stage.name} / "$shopId"',
          );
        }
      }
    });

    test('uses the trimmed linked shop id', () {
      const account = AccountState(
        stage: AccountStage.approved,
        shopId: ' shop-a ',
      );
      expect(ShopPeerGate.evaluate(account).shopId, 'shop-a');
    });

    test('still blocks a business waiting for admin approval', () {
      const account = AccountState(
        stage: AccountStage.businessPending,
        shopId: 'shop-a',
      );

      final result = ShopPeerGate.evaluate(account);

      expect(result.isAllowed, isFalse);
      expect(result.statusCode, ShopPeerGate.statusNotApproved);
    });

    test('blocks rejected members', () {
      for (final stage in [
        AccountStage.businessRejected,
        AccountStage.staffRejected,
      ]) {
        final result =
            ShopPeerGate.evaluate(AccountState(stage: stage, shopId: 'shop-a'));
        expect(result.isAllowed, isFalse, reason: stage.name);
        expect(result.statusCode, ShopPeerGate.statusNotApproved);
      }
    });

    test('approved without a linked shop reports no shop', () {
      const account = AccountState(stage: AccountStage.approved);

      final result = ShopPeerGate.evaluate(account);

      expect(result.isAllowed, isFalse);
      expect(result.statusCode, ShopPeerGate.statusNoShop);
    });

    test('cloud down with no shop reports no shop', () {
      final result = ShopPeerGate.evaluate(AccountState.firebaseDown);

      expect(result.isAllowed, isFalse);
      expect(result.statusCode, ShopPeerGate.statusNoShop);
    });

    test('a removed member (noAccount) cannot share', () {
      const account = AccountState(stage: AccountStage.noAccount);

      final result = ShopPeerGate.evaluate(account);

      expect(result.isAllowed, isFalse);
      expect(result.statusCode, ShopPeerGate.statusNoShop);
    });

    test('still loading reports loading, not a denial', () {
      final result = ShopPeerGate.evaluate(AccountState.unknown);

      expect(result.isAllowed, isFalse);
      expect(result.statusCode, ShopPeerGate.statusAccountLoading);
    });

    test('asks a signed-out user to log in', () {
      const account = AccountState(stage: AccountStage.signedOut);

      final result = ShopPeerGate.evaluate(account);

      expect(result.isAllowed, isFalse);
      expect(result.statusCode, ShopPeerGate.statusSignInRequired);
    });
  });

  group('AccountState.canShareWithShopPeers', () {
    test('is true for approved members with a shop', () {
      const account = AccountState(
        stage: AccountStage.approved,
        shopId: 'shop-a',
      );
      expect(account.canShareWithShopPeers, isTrue);
    });

    test('is true when firebase is down and a shop is already linked', () {
      const account = AccountState(
        stage: AccountStage.unknown,
        shopId: 'shop-a',
        firebaseUnavailable: true,
      );
      expect(account.canShareWithShopPeers, isTrue);
    });

    test('is false for approved members with no shop id', () {
      const account = AccountState(stage: AccountStage.approved);
      expect(account.canShareWithShopPeers, isFalse);
    });
  });

  group('AccountState pending staff access', () {
    const pendingStaff = AccountState(
      stage: AccountStage.staffPending,
      shopId: 'shop-a',
      role: AccountRole.staff,
    );

    test('lets staff awaiting owner approval into the POS', () {
      expect(pendingStaff.allowsAppAccess, isTrue);
      expect(pendingStaff.isAwaitingOwnerApproval, isTrue);
    });

    test('shares over LAN but keeps cloud sync closed until approved', () {
      expect(pendingStaff.canShareWithShopPeers, isTrue);
      expect(pendingStaff.hasShopApproval, isFalse);
    });

    test('still gates pending businesses and rejected members', () {
      for (final stage in [
        AccountStage.businessPending,
        AccountStage.businessRejected,
        AccountStage.staffRejected,
      ]) {
        final account = AccountState(stage: stage, shopId: 'shop-a');
        expect(account.allowsAppAccess, isFalse, reason: stage.name);
      }
    });
  });
}
