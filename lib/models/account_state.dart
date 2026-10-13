/// The stage of a device's account workflow.
///
/// The app uses these stages to gate access to the POS:
///   - `unknown`: still loading state from Firestore.
///   - `signedOut`: Firebase is available but no user is logged in. The
///     app shows the phone + password login / register screen.
///   - `noAccount`: the user is logged in but has not yet created or
///     joined a business.
///   - `businessPending`: the business owner registered a new shop and is
///     waiting for the system administrator to approve it.
///   - `businessRejected`: the system administrator rejected the
///     business; the owner can resubmit.
///   - `staffPending`: the staff member has submitted a join request to
///     an existing business and is waiting for the owner to approve it.
///   - `staffRejected`: the owner rejected the staff join request.
///   - `approved`: both the shop and this device's member doc are
///     approved; the POS is fully usable.
enum AccountStage {
  unknown,
  signedOut,
  noAccount,
  businessPending,
  businessRejected,
  staffPending,
  staffRejected,
  approved,
}

enum AccountRole { owner, staff }

/// Snapshot of the device's current account/approval state.
///
/// Value type: equal states compare equal, so the account stream can
/// skip duplicate emissions instead of re-running every listener.
class AccountState {
  final AccountStage stage;
  final String? shopId;
  final String? shopName;
  final String? shopCode;
  final AccountRole? role;
  final String? displayName;
  final String? phone;
  final String? rejectionReason;

  /// The stable Firebase Auth uid of the logged-in user, when signed in.
  final String? uid;

  /// True when Firebase is not initialized on this build. Used to let
  /// the app fall back to the existing offline-friendly behaviour
  /// instead of locking the user out.
  final bool firebaseUnavailable;

  /// True when this state was restored from the last-known copy saved
  /// on this device and has not been confirmed by the server yet this
  /// session (offline / over quota / still loading). Gates treat it like
  /// the live state; it only lets UI say "offline".
  final bool fromCache;

  const AccountState({
    required this.stage,
    this.shopId,
    this.shopName,
    this.shopCode,
    this.role,
    this.displayName,
    this.phone,
    this.rejectionReason,
    this.uid,
    this.firebaseUnavailable = false,
    this.fromCache = false,
  });

  static const AccountState unknown =
      AccountState(stage: AccountStage.unknown);

  static const AccountState signedOut =
      AccountState(stage: AccountStage.signedOut);

  static const AccountState noAccount =
      AccountState(stage: AccountStage.noAccount);

  static const AccountState firebaseDown = AccountState(
    stage: AccountStage.unknown,
    firebaseUnavailable: true,
  );

  /// Returns a copy of this state with the [uid] set. Used by the
  /// account service to tag lightweight states (e.g. `noAccount`) with
  /// the logged-in user's id.
  AccountState copyWithUid(String? uid) => _copy(uid: uid);

  /// Returns a copy marked as restored-from-cache (or confirmed).
  AccountState copyWithFromCache(bool fromCache) => _copy(fromCache: fromCache);

  AccountState _copy({Object? uid = _keep, bool? fromCache}) => AccountState(
        stage: stage,
        shopId: shopId,
        shopName: shopName,
        shopCode: shopCode,
        role: role,
        displayName: displayName,
        phone: phone,
        rejectionReason: rejectionReason,
        uid: identical(uid, _keep) ? this.uid : uid as String?,
        firebaseUnavailable: firebaseUnavailable,
        fromCache: fromCache ?? this.fromCache,
      );

  static const Object _keep = Object();

  /// Trimmed shop id when this device is linked to a business.
  String? get linkedShopId {
    final id = shopId?.trim();
    if (id == null || id.isEmpty) return null;
    return id;
  }

  /// Whether the POS is reachable. When Firebase is missing on this
  /// build the app degrades to local-only and the gate stays open
  /// (mirrors the existing license behaviour). Staff waiting for owner
  /// approval also get in and can share over LAN; cloud sync and the
  /// shop PIN still require [hasShopApproval].
  bool get allowsAppAccess =>
      hasShopApproval || stage == AccountStage.staffPending;

  /// Whether this member is approved for shop-scoped cloud data (sync,
  /// team bootstrap, shop PIN). Firebase-down installs keep the
  /// local-only fallback.
  bool get hasShopApproval =>
      firebaseUnavailable || stage == AccountStage.approved;

  /// Staff using the POS while the owner has not approved their join
  /// request yet.
  bool get isAwaitingOwnerApproval => stage == AccountStage.staffPending;

  /// Whether this device may join shop-scoped LAN peers. Approved members
  /// and staff awaiting owner approval can; peers additionally prove
  /// they hold the shop's LAN key (see `ShopLanKeyService`).
  bool get canShareWithShopPeers =>
      linkedShopId != null && (hasShopApproval || isAwaitingOwnerApproval);

  bool get isPending =>
      stage == AccountStage.businessPending ||
      stage == AccountStage.staffPending;

  bool get isRejected =>
      stage == AccountStage.businessRejected ||
      stage == AccountStage.staffRejected;

  bool get isOwner => role == AccountRole.owner;
  bool get isStaff => role == AccountRole.staff;

  Map<String, dynamic> toJson() => {
        'stage': stage.name,
        if (shopId != null) 'shopId': shopId,
        if (shopName != null) 'shopName': shopName,
        if (shopCode != null) 'shopCode': shopCode,
        if (role != null) 'role': role!.name,
        if (displayName != null) 'displayName': displayName,
        if (phone != null) 'phone': phone,
        if (rejectionReason != null) 'rejectionReason': rejectionReason,
        if (uid != null) 'uid': uid,
      };

  /// Restores a saved state; returns null for unreadable payloads.
  static AccountState? fromJson(Map<String, dynamic> json) {
    final stage = AccountStage.values
        .where((s) => s.name == json['stage'])
        .firstOrNull;
    if (stage == null) return null;
    final role =
        AccountRole.values.where((r) => r.name == json['role']).firstOrNull;
    String? str(String key) {
      final v = json[key];
      return v is String && v.isNotEmpty ? v : null;
    }

    return AccountState(
      stage: stage,
      shopId: str('shopId'),
      shopName: str('shopName'),
      shopCode: str('shopCode'),
      role: role,
      displayName: str('displayName'),
      phone: str('phone'),
      rejectionReason: str('rejectionReason'),
      uid: str('uid'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AccountState &&
      other.stage == stage &&
      other.shopId == shopId &&
      other.shopName == shopName &&
      other.shopCode == shopCode &&
      other.role == role &&
      other.displayName == displayName &&
      other.phone == phone &&
      other.rejectionReason == rejectionReason &&
      other.uid == uid &&
      other.firebaseUnavailable == firebaseUnavailable &&
      other.fromCache == fromCache;

  @override
  int get hashCode => Object.hash(stage, shopId, shopName, shopCode, role,
      displayName, phone, rejectionReason, uid, firebaseUnavailable, fromCache);

  @override
  String toString() =>
      'AccountState(${stage.name}, shop: $shopId, role: ${role?.name}, '
      'uid: $uid${fromCache ? ', cached' : ''}'
      '${firebaseUnavailable ? ', firebaseDown' : ''})';
}

/// Outcome of an account-related action (register business, submit
/// join request, owner approval, etc.).
class AccountActionResult {
  final bool success;
  final String message;

  const AccountActionResult._({required this.success, required this.message});

  factory AccountActionResult.ok(String message) =>
      AccountActionResult._(success: true, message: message);

  factory AccountActionResult.fail(String message) =>
      AccountActionResult._(success: false, message: message);
}

/// Constants shared between the service and the security rules /
/// admin UI for the new approval workflow.
class AccountApproval {
  const AccountApproval._();

  static const String fieldStatus = 'approvalStatus';
  static const String fieldRequestedAt = 'approvalRequestedAt';
  static const String fieldApprovedAt = 'approvedAt';
  static const String fieldApprovedBy = 'approvedBy';
  static const String fieldRejectedAt = 'rejectedAt';
  static const String fieldRejectedBy = 'rejectedBy';
  static const String fieldRejectionReason = 'rejectionReason';

  static const String statusApproved = 'approved';
  static const String statusPendingSystemAdmin = 'pendingSystemAdmin';
  static const String statusPendingOwner = 'pendingOwner';
  static const String statusRejected = 'rejected';

  static const String roleOwner = 'owner';
  static const String roleStaff = 'staff';
}
