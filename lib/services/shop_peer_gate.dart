import '../models/account_state.dart';

/// Outcome of the LAN shop membership gate.
class ShopPeerGateResult {
  final String? shopId;
  final String? statusCode;
  final String? message;

  const ShopPeerGateResult._({
    this.shopId,
    this.statusCode,
    this.message,
  });

  factory ShopPeerGateResult.allow(String shopId) =>
      ShopPeerGateResult._(shopId: shopId);

  factory ShopPeerGateResult.deny({
    required String statusCode,
    required String message,
  }) =>
      ShopPeerGateResult._(statusCode: statusCode, message: message);

  bool get isAllowed => shopId != null && statusCode == null;
}

/// Decides whether this device may share with LAN peers of its shop.
///
/// There is exactly one rule: [AccountState.canShareWithShopPeers] (a
/// linked shop and either shop approval or a pending staff join request),
/// and the shop is always [AccountState.linkedShopId]. Everything else only
/// picks the status text shown when sharing is not allowed.
class ShopPeerGate {
  const ShopPeerGate._();

  static const String statusSignInRequired = 'sign_in_required';
  static const String statusAccountLoading = 'account_loading';
  static const String statusNotApproved = 'account_not_approved';
  static const String statusNoShop = 'no_shop';

  static ShopPeerGateResult evaluate(AccountState account) {
    final shopId = account.linkedShopId;
    if (shopId != null && account.canShareWithShopPeers) {
      return ShopPeerGateResult.allow(shopId);
    }

    switch (account.stage) {
      case AccountStage.signedOut:
        return ShopPeerGateResult.deny(
          statusCode: statusSignInRequired,
          message: 'Log in to share with your shop.',
        );
      case AccountStage.unknown when !account.firebaseUnavailable:
        return ShopPeerGateResult.deny(
          statusCode: statusAccountLoading,
          message: 'Loading your shop account…',
        );
      case AccountStage.businessPending:
        return ShopPeerGateResult.deny(
          statusCode: statusNotApproved,
          message: 'LAN sharing starts once the administrator approves '
              'your business.',
        );
      case AccountStage.businessRejected:
      case AccountStage.staffRejected:
        return ShopPeerGateResult.deny(
          statusCode: statusNotApproved,
          message: 'This account was not approved for this shop.',
        );
      default:
        return ShopPeerGateResult.deny(
          statusCode: statusNoShop,
          message: 'Create or join a shop on this phone to share over LAN.',
        );
    }
  }
}
