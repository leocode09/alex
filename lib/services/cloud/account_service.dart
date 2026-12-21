import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/account_state.dart';
import '../../models/owned_shop.dart';
import '../data_slot.dart';
import '../identity_label.dart';
import '../pin_service.dart';
import 'auth_support.dart';
import 'firebase_init.dart';
import 'firestore_paths.dart';
import 'shop_lan_key_service.dart';
import 'shop_service.dart';
import 'user_auth_service.dart';

typedef _Doc = DocumentReference<Map<String, dynamic>>;
typedef _Snap = DocumentSnapshot<Map<String, dynamic>>;

/// One watched doc as the reducer sees it. [fromCache]: not confirmed by
/// the server (offline, or a dead listener's last value) — absence is only
/// acted on when it is false. [denied]: the listener got permission-denied.
@immutable
class AccountDocView {
  final bool exists;
  final Map<String, dynamic>? data;
  final bool fromCache;
  final bool denied;

  const AccountDocView({
    this.exists = false,
    this.data,
    this.fromCache = false,
    this.denied = false,
  });

  static const AccountDocView deniedView = AccountDocView(denied: true);

  factory AccountDocView.of(DocumentSnapshot<Map<String, dynamic>> snap) =>
      AccountDocView(
          exists: snap.exists,
          data: snap.data(),
          fromCache: snap.metadata.isFromCache);

  AccountDocView stale() => AccountDocView(
      exists: exists, data: data, fromCache: true, denied: denied);

  bool get confirmedMissing => !exists && !fromCache && !denied;
}

/// [state] null: keep the last state. [gone]: server-confirmed that the
/// shop is gone or this user is no longer in it. [repairOwner]: owner of
/// an approved shop whose owner member doc is missing or wrong.
typedef AccountReduction = ({AccountState? state, bool gone, bool repairOwner});

/// Pure mapping (shop doc, own member doc, `/users` profile) → state.
class AccountReducer {
  const AccountReducer._();

  static AccountReduction reduce({
    required String uid,
    required String shopId,
    required AccountDocView shop,
    required AccountDocView member,
    Map<String, dynamic>? profile,
    String? phoneKey,
    String? authName,
  }) {
    const keep = (state: null, gone: false, repairOwner: false);
    final m = member.exists ? member.data ?? const <String, dynamic>{} : null;
    final s = shop.exists && shop.data?['deleted'] != true ? shop.data : null;
    final isOwner = s != null && str(s['ownerUid']) == uid;
    final name = str(profile?['displayName']) ??
        str(m?['displayName']) ??
        (isOwner ? str(s['ownerName']) : null) ??
        authName;
    final phone = str(profile?['phone']) ??
        str(m?['phone']) ??
        (phoneKey == null ? null : '+$phoneKey');
    final fromCache = shop.fromCache || member.fromCache;
    final gone = (
      state: AccountState(
          stage: AccountStage.noAccount,
          uid: uid,
          displayName: name,
          phone: phone),
      gone: true,
      repairOwner: false,
    );

    // Owners and members can always read their shop: no access plus no
    // member doc means this user was removed.
    if (shop.denied) return member.confirmedMissing ? gone : keep;
    if (s == null) return shop.fromCache ? keep : gone;

    final shopStatus =
        str(s[AccountApproval.fieldStatus]) ?? AccountApproval.statusApproved;
    final memberStatus =
        str(m?[AccountApproval.fieldStatus]) ?? AccountApproval.statusApproved;
    final role = isOwner || m?['role'] == AccountApproval.roleOwner
        ? AccountRole.owner
        : AccountRole.staff;
    var repair = false;
    AccountStage stage;
    String? reason;
    if (isOwner) {
      if (shopStatus == AccountApproval.statusRejected) {
        stage = AccountStage.businessRejected;
        reason = str(s[AccountApproval.fieldRejectionReason]);
      } else if (shopStatus == AccountApproval.statusPendingSystemAdmin) {
        stage = AccountStage.businessPending;
      } else {
        stage = AccountStage.approved;
        final ownerDocOk = m?['role'] == AccountApproval.roleOwner &&
            memberStatus == AccountApproval.statusApproved;
        repair = !ownerDocOk && (m != null || member.confirmedMissing);
      }
    } else if (m == null) {
      // Removed staff are NOT pending.
      return member.confirmedMissing ? gone : keep;
    } else if (shopStatus != AccountApproval.statusApproved) {
      final shopName = str(s['name']) ?? 'This business';
      return (
        state: AccountState(
          stage: AccountStage.noAccount,
          uid: uid,
          displayName: name,
          phone: phone,
          shopName: shopName,
          rejectionReason:
              '$shopName is not approved by the system administrator yet.',
          fromCache: fromCache,
        ),
        gone: false,
        repairOwner: false,
      );
    } else if (memberStatus == AccountApproval.statusPendingOwner) {
      stage = AccountStage.staffPending;
    } else if (memberStatus == AccountApproval.statusRejected) {
      stage = AccountStage.staffRejected;
      reason = str(m[AccountApproval.fieldRejectionReason]);
    } else {
      stage = AccountStage.approved;
    }
    return (
      state: AccountState(
        stage: stage,
        shopId: shopId,
        shopName: str(s['name']),
        shopCode: str(s['code']),
        role: role,
        displayName: name,
        phone: phone,
        rejectionReason: reason,
        uid: uid,
        fromCache: fromCache,
      ),
      gone: false,
      repairOwner: repair,
    );
  }

  static String? str(Object? v) {
    final t = v is String ? v.trim() : '';
    return t.isEmpty ? null : t;
  }
}

/// Result of [AccountService.lookupShopByCode].
class ShopCodeLookup {
  final String code;
  final String? shopId;
  final String? name;
  final String? error;

  const ShopCodeLookup(this.code, {this.shopId, this.name, this.error});

  bool get found => shopId != null;
}

/// Phone + password account and business-approval workflow.
///
/// Per signed-in user: emit the state last saved on this device (the app
/// opens offline / over quota), resolve the shop from the
/// `/users/{uid}.shopId` pointer (else a shop this uid owns, else ONE
/// claim of a shop whose `ownerPhoneKey` is this phone), then keep exactly
/// three listeners (users doc, shop doc, own member doc) reduced by
/// [AccountReducer]. Errors never sign out or demote: the last state is
/// kept and dead listeners re-attach with exponential backoff.
class AccountService {
  AccountService._internal();
  static final AccountService _instance = AccountService._internal();
  factory AccountService() => _instance;

  static const String _prefsPrefix = 'account_state_v2_';
  static const String _ownedPrefix = 'account_owned_shops_';
  static const Duration _readTimeout = Duration(seconds: 12);
  static const Duration _ackTimeout = Duration(seconds: 6);

  /// Longest a log-out waits for Firebase / local clean-up before it
  /// reports the user signed out anyway (offline or wedged plugin).
  static const Duration logoutTimeout = Duration(seconds: 10);
  static const GetOptions _server = GetOptions(source: Source.server);
  static const String codeAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  static const int codeLength = 6;
  static const String _offline =
      'Could not reach the server. Check your connection and try again.';

  final ShopService _shopCache = ShopService();
  final UserAuthService _auth = UserAuthService();
  final StreamController<AccountState> _changes =
      StreamController<AccountState>.broadcast();
  AccountState _current = AccountState.unknown;
  Future<void>? _boot;

  // Session state for one signed-in uid; reset on login / logout.
  int _gen = 0;
  String? _uid;
  String? _shopId; // shop the listeners are attached to
  String? _adoptedShopId; // attached before the users pointer caught up
  Map<String, dynamic>? _profile;
  AccountDocView? _shopView;
  AccountDocView? _memberView;
  StreamSubscription<_Snap>? _userSub;
  StreamSubscription<_Snap>? _shopSub;
  StreamSubscription<_Snap>? _memberSub;
  bool _fallbackDone = false;
  bool _fallbackRunning = false;
  bool _fallbackPending = false;
  Timer? _retryTimer;
  int _attempt = 0;
  final Set<String> _goneShops = {};
  final Set<String> _repaired = {};
  final Set<String> _codeChecked = {};

  AccountState get current => _current;

  FirebaseFirestore get _db => FirebaseFirestore.instance;

  /// Current state first, then every distinct change.
  Stream<AccountState> watch() {
    unawaited(_ensureStarted());
    return Stream<AccountState>.multi((out) {
      out.add(_current);
      final sub = _changes.stream.listen(out.add);
      out.onCancel = sub.cancel;
    });
  }

  /// Re-attaches dead listeners now (skipping backoff).
  Future<void> refresh() async {
    await _ensureStarted();
    if (_uid == null) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    _attempt = 0;
    _reattach();
  }

  /// Retry backoff: 5 s doubling, capped at 10 minutes.
  static Duration retryDelay(int attempt) =>
      Duration(seconds: min(600, 5 * (1 << min(attempt, 8))));

  static String normalizeShopCode(String raw) =>
      raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');

  static String generateShopCode([Random? random]) {
    final rng = random ?? Random.secure();
    return List.generate(
            codeLength, (_) => codeAlphabet[rng.nextInt(codeAlphabet.length)])
        .join();
  }

  // ------------------------------------------------------- session / boot

  Future<void> _ensureStarted() => _boot ??= _start();

  Future<void> _start() async {
    await FirebaseInit.ensureInitialized();
    await _shopCache.loadCache();
    if (FirebaseInit.available) {
      _auth.authStateChanges().listen(_onAuthUser);
      return;
    }
    _emit(AccountState(
      stage: AccountStage.unknown,
      firebaseUnavailable: true,
      shopId: _shopCache.cachedShopId,
      shopName: _shopCache.cachedShopName,
      shopCode: _shopCache.cachedShopCode,
    ));
  }

  void _onAuthUser(User? user) {
    final uid = user?.uid;
    if (uid != null && uid == _uid) return;
    _resetSession();
    _uid = uid;
    if (uid == null) {
      unawaited(_shopCache.clearCache());
      _emit(AccountState.signedOut);
      return;
    }
    final gen = _gen;
    unawaited(_loadSavedState(uid).then((saved) {
      if (gen != _gen) return;
      _emit(saved?.copyWithFromCache(true) ??
          AccountState(stage: AccountStage.unknown, uid: uid));
      _listenAll();
    }));
  }

  void _resetSession() {
    _gen++;
    _detachShop();
    unawaited(_userSub?.cancel());
    _userSub = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _attempt = 0;
    _uid = _profile = _adoptedShopId = null;
    _fallbackDone = _fallbackRunning = _fallbackPending = false;
    for (final set in [_goneShops, _repaired, _codeChecked]) {
      set.clear();
    }
  }

  // ------------------------------------------------------------ listeners

  StreamSubscription<_Snap> _listen(_Doc ref, void Function(_Snap) onSnap,
          void Function(Object) onDead) =>
      ref.snapshots(includeMetadataChanges: true).listen((snap) {
        if (!snap.metadata.isFromCache) _attempt = 0;
        onSnap(snap);
      }, onError: (Object e) {
        if (kDebugMode) debugPrint('AccountService ${ref.path}: $e');
        onDead(e);
        if (!_reduce()) _markStale();
        _scheduleRetry();
      });

  /// Attaches whichever of the three listeners is not running.
  void _listenAll() {
    final uid = _uid;
    final shopId = _shopId;
    if (uid == null) return;
    _userSub ??=
        _listen(_auth.userDoc(uid), _onUserSnap, (_) => _userSub = null);
    if (shopId == null) return;
    _shopSub ??= _listen(_shopRef(shopId), (snap) {
      _shopView = AccountDocView.of(snap);
      _reduce();
    }, (e) {
      _shopSub = null;
      _shopView = _isDenied(e) ? AccountDocView.deniedView : _shopView?.stale();
    });
    _memberSub ??= _listen(_memberRef(shopId, uid), (snap) {
      _memberView = AccountDocView.of(snap);
      _reduce();
    }, (e) {
      _memberSub = null;
      _memberView =
          _isDenied(e) ? AccountDocView.deniedView : _memberView?.stale();
    });
  }

  void _attachShop(String shopId) {
    _detachShop();
    _shopId = shopId;
    _listenAll();
  }

  void _detachShop() {
    unawaited(_shopSub?.cancel());
    unawaited(_memberSub?.cancel());
    _shopSub = _memberSub = null;
    _shopId = null;
    _shopView = _memberView = null;
  }

  void _onUserSnap(_Snap snap) {
    _profile = snap.data();
    // A shop the owner picked on this phone (shop switch) wins over the
    // account's pointer, which other phones of the same account follow.
    var pointer = DataSlot.selectedShopFor(_uid) ??
        AccountReducer.str(_profile?['shopId']);
    if (_goneShops.contains(pointer)) pointer = null;
    if (pointer != null) {
      if (pointer == _shopId) {
        _reduce();
      } else {
        _attachShop(pointer);
      }
    } else if (_shopId != null && _shopId == _adoptedShopId) {
      _reduce();
    } else {
      _detachShop();
      if (snap.metadata.isFromCache) return; // wait for the server
      if (_fallbackDone) {
        _emitNoAccount();
      } else {
        unawaited(_runFallback());
      }
    }
  }

  /// Applies the reducer. Returns whether a state was determined.
  bool _reduce() {
    final uid = _uid;
    final shopId = _shopId;
    final shop = _shopView;
    final member = _memberView;
    if (uid == null || shopId == null || shop == null || member == null) {
      return false;
    }
    final r = AccountReducer.reduce(
      uid: uid,
      shopId: shopId,
      shop: shop,
      member: member,
      profile: _profile,
      phoneKey: _auth.currentPhoneKey,
      authName: _auth.currentAuthDisplayName,
    );
    if (r.gone) {
      _forgetShop(shopId);
      return true;
    }
    if (r.repairOwner && _repaired.add(shopId)) {
      _repairOwnerMember(shopId, member);
    }
    var state = r.state;
    // Until the repaired owner member doc is confirmed, shop-scoped access
    // (cloud sync, PIN publish) can still be denied. Mark the state
    // unconfirmed so the confirmed snapshot emits again and the sync
    // coordinator retries.
    if (state != null && r.repairOwner) state = state.copyWithFromCache(true);
    if (state != null) _emit(state);
    return state != null;
  }

  void _markStale() {
    final c = _current;
    if (c.fromCache || c.uid == null || c.stage == AccountStage.unknown) return;
    _emit(c.copyWithFromCache(true));
  }

  void _scheduleRetry() {
    if (_retryTimer != null || _uid == null) return;
    _retryTimer = Timer(retryDelay(_attempt++), () {
      _retryTimer = null;
      _reattach();
    });
  }

  void _reattach() {
    _listenAll();
    if (_uid != null && _shopId == null && _fallbackPending) {
      unawaited(_runFallback());
    }
  }

  // ----------------------------------------------------------- resolution

  /// No pointer (server-confirmed): a shop this uid owns, else ONE claim
  /// of a shop registered to this phone, else noAccount.
  Future<void> _runFallback() async {
    final uid = _uid;
    if (uid == null || _fallbackRunning) return;
    _fallbackRunning = true;
    _fallbackPending = false;
    final gen = _gen;
    try {
      var pick = await _findLiveShop('ownerUid', uid);
      final key = _auth.currentPhoneKey;
      var claim = false;
      if (pick == null && key != null) {
        pick = await _findLiveShop('ownerPhoneKey', key);
        claim = pick != null;
      }
      if (gen != _gen) return;
      _fallbackDone = true;
      if (pick == null) {
        if (_shopId == null) _emitNoAccount();
        return;
      }
      if (claim) {
        _fireAndForget(
            pick.reference.update({
              'ownerUid': uid,
              if (AccountReducer.str(pick.data()['ownerName']) == null)
                'ownerName': _profileName ?? 'Owner',
            }),
            'claim');
      }
      _writePointer(uid, pick.id, AccountApproval.roleOwner);
      _adopt(pick.id);
    } catch (e) {
      if (gen != _gen) return;
      if (kDebugMode) debugPrint('AccountService resolve error: $e');
      _fallbackPending = true;
      _markStale();
      _scheduleRetry();
    } finally {
      if (gen == _gen) _fallbackRunning = false;
    }
  }

  /// Best non-deleted shop with [field] == [value] (approved first).
  Future<QueryDocumentSnapshot<Map<String, dynamic>>?> _findLiveShop(
      String field, String value) async {
    int rank(QueryDocumentSnapshot<Map<String, dynamic>> d) =>
        const {
          AccountApproval.statusApproved: 0,
          AccountApproval.statusPendingSystemAdmin: 1,
          AccountApproval.statusRejected: 3,
        }[d.data()[AccountApproval.fieldStatus] ??
            AccountApproval.statusApproved] ??
        2;
    try {
      final snap = await _db
          .collection(FirestorePaths.shopsCollection)
          .where(field, isEqualTo: value)
          .limit(10)
          .get(_server)
          .timeout(_readTimeout);
      final live = snap.docs
          .where(
              (d) => d.data()['deleted'] != true && !_goneShops.contains(d.id))
          .toList()
        ..sort((a, b) => rank(a).compareTo(rank(b)));
      return live.firstOrNull;
    } on FirebaseException catch (e) {
      if (e.code == 'permission-denied') return null;
      rethrow;
    }
  }

  /// Attaches to [shopId] ahead of the users pointer (create / join /
  /// fallback) so a lagging pointer snapshot does not detach it.
  void _adopt(String shopId) {
    _goneShops.remove(shopId);
    _fallbackDone = true;
    _fallbackPending = false;
    _adoptedShopId = shopId;
    if (_shopId != shopId) _attachShop(shopId);
  }

  /// Server-confirmed: the shop is gone or this user is no longer in it.
  void _forgetShop(String shopId) {
    _goneShops.add(shopId);
    if (_adoptedShopId == shopId) _adoptedShopId = null;
    _detachShop();
    final uid = _uid;
    if (uid != null) {
      // Clear the pointer only if it still names this shop, so a removal
      // seen late here never wipes a pointer set on another device.
      final ref = _auth.userDoc(uid);
      _fireAndForget(_db.runTransaction<void>((tx) async {
        final snap = await tx.get(ref);
        if (snap.data()?['shopId'] == shopId) {
          tx.update(ref, _pointer(null, null));
        }
      }), 'pointer clear');
    }
    unawaited(_forgetLocalShop());
    _emitNoAccount();
  }

  void _emitNoAccount() {
    unawaited(_shopCache.clearCache());
    _emit(AccountState(
      stage: AccountStage.noAccount,
      uid: _uid,
      displayName: _profileName,
      phone: _profilePhone,
    ));
  }

  String? get _profileName =>
      AccountReducer.str(_profile?['displayName']) ??
      _auth.currentAuthDisplayName;

  String? get _profilePhone {
    final key = _auth.currentPhoneKey;
    return AccountReducer.str(_profile?['phone']) ??
        (key == null ? null : '+$key');
  }

  // -------------------------------------------------------------- effects

  void _emit(AccountState state) {
    if (state == _current) return;
    _current = state;
    _changes.add(state);
    unawaited(IdentityLabel.updateFromAccount(state));
    final uid = state.uid;
    if (uid == null || state.firebaseUnavailable) return;
    final confirmed = !state.fromCache && state.stage != AccountStage.unknown;
    if (confirmed) {
      unawaited(SharedPreferences.getInstance()
          .then((p) =>
              p.setString('$_prefsPrefix$uid', jsonEncode(state.toJson())))
          .catchError((Object _) => false));
    }
    final shopId = state.linkedShopId;
    if (shopId == null) return;
    final code = state.shopCode ?? '';
    final name = state.shopName ?? '';
    if (shopId != _shopCache.cachedShopId ||
        name != (_shopCache.cachedShopName ?? '') ||
        code != (_shopCache.cachedShopCode ?? '')) {
      unawaited(_shopCache.persistShopCache(
          id: shopId, code: code, name: name, uid: uid));
    }
    if (confirmed &&
        state.isOwner &&
        state.stage == AccountStage.approved &&
        code.isNotEmpty &&
        _codeChecked.add(shopId)) {
      unawaited(_backfillShopCode(shopId, code, name));
    }
  }

  Future<AccountState?> _loadSavedState(String uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_prefsPrefix$uid');
      final state = raw == null
          ? null
          : AccountState.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      return state?.uid == uid ? state : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _forgetLocalShop() async {
    await _shopCache.clearCache();
    await ShopLanKeyService.instance.clear();
    await PinService().clearShopOwnerPinMode();
  }

  /// Recreates the owner's member doc (delete + create, so the rules only
  /// need "owner creates own approved owner doc"). Once per session.
  void _repairOwnerMember(String shopId, AccountDocView member) {
    final uid = _uid;
    if (uid == null) return;
    final ref = _memberRef(shopId, uid);
    if (member.exists) _fireAndForget(ref.delete(), 'owner member reset');
    _fireAndForget(
        ref.set(_memberDoc(uid, AccountApproval.roleOwner,
            joinedAt: member.data?['joinedAt'])),
        'owner member repair');
  }

  Future<void> _backfillShopCode(
      String shopId, String code, String name) async {
    try {
      final ref = _codeRef(code);
      if ((await ref.get(_server).timeout(_readTimeout)).exists) return;
      _fireAndForget(
          ref.set({'shopId': shopId, 'name': name}), 'shopCodes backfill');
    } catch (e) {
      if (kDebugMode) debugPrint('AccountService shopCodes backfill: $e');
    }
  }

  /// `/users/{uid}` pointer fields (null clears). Always carries the
  /// trusted phoneKey so a pointer write can never create a doc without it.
  Map<String, dynamic> _pointer(String? shopId, String? role) => {
        'shopId': shopId ?? FieldValue.delete(),
        'role': role ?? FieldValue.delete(),
        if (_auth.currentPhoneKey != null) 'phoneKey': _auth.currentPhoneKey,
        'updatedAt': FieldValue.serverTimestamp(),
      };

  void _writePointer(String uid, String? shopId, String? role) =>
      _fireAndForget(
          _auth
              .userDoc(uid)
              .set(_pointer(shopId, role), SetOptions(merge: true)),
          'pointer');

  /// Owner (approved) or staff (pendingOwner) member doc payload.
  Map<String, dynamic> _memberDoc(String uid, String role, {Object? joinedAt}) {
    final now = DateTime.now().toIso8601String();
    final owner = role == AccountApproval.roleOwner;
    return {
      'uid': uid,
      'role': role,
      'displayName': _profileName ?? (owner ? 'Owner' : 'Staff'),
      if (_profilePhone != null) 'phone': _profilePhone,
      'joinedAt': joinedAt ?? now,
      AccountApproval.fieldStatus: owner
          ? AccountApproval.statusApproved
          : AccountApproval.statusPendingOwner,
      (owner
          ? AccountApproval.fieldApprovedAt
          : AccountApproval.fieldRequestedAt): now,
    };
  }

  // ---------------------------------------------------------- auth actions

  Future<AuthAttemptResult> registerAccount({
    required String phone,
    required String password,
    required String displayName,
    String countryCode = UserAuthService.defaultCountryCode,
  }) async {
    await _ensureStarted();
    final result = await _auth.register(
        phone: phone,
        password: password,
        displayName: displayName,
        countryCode: countryCode);
    if (result.success) unawaited(IdentityLabel.update(displayName));
    return result;
  }

  /// Firebase Auth only; the auth listener resolves the account.
  Future<AuthAttemptResult> loginAccount({
    required String phone,
    required String password,
    String countryCode = UserAuthService.defaultCountryCode,
  }) async {
    await _ensureStarted();
    return _auth.login(
        phone: phone, password: password, countryCode: countryCode);
  }

  /// Signs out and forgets this device's shop link. The per-uid saved
  /// state is kept so the same user's next login opens instantly.
  ///
  /// This is the one log-out for every page: callers just await it and
  /// let the router react to [AccountStage.signedOut] (it clears the PIN
  /// session and opens the login page). Each step is bounded by
  /// [logoutTimeout], so a slow or offline sign-out still ends signed out,
  /// and a wedged start-up ends with a message instead of spinning.
  Future<AccountActionResult> logoutAccount() async {
    if (!await _bounded(_ensureStarted(), 'start')) {
      return AccountActionResult.fail(
          'The app is still starting. Check the connection and try again.');
    }
    if (!FirebaseInit.available) {
      return AccountActionResult.fail(
          'Cloud is not configured on this device.');
    }
    _resetSession();
    await _bounded(_auth.signOut(), 'sign-out');
    await _bounded(_forgetLocalShop(), 'forget local shop');
    _emit(AccountState.signedOut);
    return AccountActionResult.ok('Logged out.');
  }

  /// Awaits [work] for at most [logoutTimeout]; false when it timed out or
  /// failed.
  static Future<bool> _bounded(Future<void> work, String what) async {
    try {
      await work.timeout(logoutTimeout);
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('AccountService logout $what: $e');
      return false;
    }
  }

  Future<AccountActionResult> updateDisplayName(String displayName) async {
    final name = displayName.trim();
    if (name.isEmpty) return AccountActionResult.fail('Your name is required.');
    if (FirebaseInit.available) {
      final uid = _auth.currentUid;
      if (uid == null || !_auth.updateDisplayName(name)) {
        return AccountActionResult.fail('Please log in first.');
      }
      final shopId = _current.linkedShopId;
      if (shopId != null) {
        _fireAndForget(
            _memberRef(shopId, uid).update({'displayName': name}), 'name');
        if (_current.isOwner) {
          // Only the shop's own owner renames it: an owner member added to
          // the shop (a support account) is not its ownerUid.
          _fireAndForget(
              _shopRef(shopId).get().then((d) async {
                if (d.data()?['ownerUid'] == uid) {
                  await _shopRef(shopId).update({'ownerName': name});
                }
              }),
              'owner name');
        }
      }
    }
    await IdentityLabel.update(name);
    return AccountActionResult.ok('Your name is now $name.');
  }

  // ------------------------------------------------------------ shop switch

  /// `/users/{uid}` field listing the shops this account is an owner
  /// member of without being their `ownerUid`.
  static const String ownerShopIdsField = 'ownerShopIds';

  /// The shops this account owns (approved or not), for the shop switch.
  /// Reads the server and keeps a copy for offline use; [refresh] false
  /// (or a failed read) returns the kept copy. The linked shop is always
  /// listed for an owner.
  Future<List<OwnedShop>> ownedShops({bool refresh = true}) async {
    await _ensureStarted();
    final uid = _uid ?? _auth.currentUid;
    if (uid == null) return const [];
    var shops = await _loadOwnedShops(uid);
    if (refresh && FirebaseInit.available) {
      try {
        final snap = await _db
            .collection(FirestorePaths.shopsCollection)
            .where('ownerUid', isEqualTo: uid)
            .limit(20)
            .get(_server)
            .timeout(_readTimeout);
        OwnedShop? shopOf(String id, Map<String, dynamic>? data) =>
            data == null || data['deleted'] == true
                ? null
                : OwnedShop(
                    id: id,
                    name: AccountReducer.str(data['name']) ?? 'Shop',
                    code: AccountReducer.str(data['code']),
                    approved: (AccountReducer.str(
                                data[AccountApproval.fieldStatus]) ??
                            AccountApproval.statusApproved) ==
                        AccountApproval.statusApproved,
                  );
        shops = [
          for (final d in snap.docs) shopOf(d.id, d.data()),
        ].whereType<OwnedShop>().toList();
        // Shops this account was added to as an owner member (support
        // accounts, scripts/add_owner_to_all_shops.js), listed on its
        // users doc. A shop it cannot read is left out.
        final user = await _db
            .collection(FirestorePaths.usersCollection)
            .doc(uid)
            .get(_server)
            .timeout(_readTimeout);
        final extra = [
          for (final id
              in (user.data()?[ownerShopIdsField] as List?) ?? const [])
            if (id is String && id.isNotEmpty && !shops.any((s) => s.id == id))
              id,
        ];
        final found = await Future.wait([
          for (final id in extra.toSet())
            _shopRef(id)
                .get(_server)
                .timeout(_readTimeout)
                .then((d) => d.exists ? shopOf(d.id, d.data()) : null)
                .catchError((Object _) => null),
        ]);
        shops = [...shops, ...found.whereType<OwnedShop>()];
        unawaited(_saveOwnedShops(uid, shops));
      } catch (e) {
        if (kDebugMode) debugPrint('AccountService owned shops: $e');
      }
    }
    final cur = _current;
    final linked = cur.linkedShopId;
    if (cur.isOwner && linked != null && !shops.any((s) => s.id == linked)) {
      shops = [
        OwnedShop(
          id: linked,
          name: cur.shopName ?? 'Shop',
          code: cur.shopCode,
          approved: cur.stage == AccountStage.approved,
        ),
        ...shops,
      ];
    }
    shops.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return shops;
  }

  Future<List<OwnedShop>> _loadOwnedShops(String uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_ownedPrefix$uid');
      if (raw == null) return [];
      return (jsonDecode(raw) as List)
          .map(OwnedShop.fromJson)
          .whereType<OwnedShop>()
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveOwnedShops(String uid, List<OwnedShop> shops) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          '$_ownedPrefix$uid', jsonEncode([for (final s in shops) s.toJson()]));
    } catch (_) {}
  }

  /// This phone now works in [shop], one of the account's own shops
  /// (ShopSwitchService has already made it the DataSlot selection, which
  /// the users snapshot follows from now on). Attaches its listeners and
  /// emits it at once, unconfirmed, so nothing keeps acting for the
  /// previous shop meanwhile; it is also saved as the state the next start
  /// opens with, so a restart before the server answers never shows the
  /// previous shop over this shop's data.
  void selectShop(OwnedShop shop) {
    final uid = _uid;
    if (uid == null) return;
    _goneShops.remove(shop.id);
    _adoptedShopId = shop.id;
    _fallbackDone = true;
    _fallbackPending = false;
    if (_shopId != shop.id) _attachShop(shop.id);
    final cur = _current;
    final state = AccountState(
      stage:
          shop.approved ? AccountStage.approved : AccountStage.businessPending,
      shopId: shop.id,
      shopName: shop.name,
      shopCode: shop.code,
      role: AccountRole.owner,
      displayName: cur.displayName,
      phone: cur.phone,
      uid: uid,
      fromCache: true,
    );
    _emit(state);
    unawaited(SharedPreferences.getInstance()
        .then((p) => p.setString('$_prefsPrefix$uid',
            jsonEncode(state.copyWithFromCache(false).toJson())))
        .catchError((Object _) => false));
  }

  // ------------------------------------------------------ business / staff

  /// One batch: shop (pendingSystemAdmin), owner member doc,
  /// `/shopCodes/{CODE}` and the users pointer. Emits businessPending
  /// optimistically.
  Future<AccountActionResult> submitBusinessRegistration({
    required String businessName,
    required String ownerName,
  }) async {
    final name = businessName.trim();
    final owner = ownerName.trim();
    final key = _auth.currentPhoneKey;
    final problem = name.isEmpty
        ? 'Business name is required.'
        : owner.isEmpty
            ? 'Your name is required.'
            : _precheck() ??
                (key == null
                    ? 'This account has no phone number. Log in again.'
                    : _current.stage == AccountStage.unknown
                        ? 'Still loading your account. Try again shortly.'
                        : _current.linkedShopId != null
                            ? 'This account is already linked to '
                                '${_current.shopName ?? 'a business'}.'
                            : null);
    if (problem != null) return AccountActionResult.fail(problem);
    final uid = _auth.currentUid!;
    try {
      final existing = await _findLiveShop('ownerUid', uid);
      if (existing != null) {
        _writePointer(uid, existing.id, AccountApproval.roleOwner);
        _adopt(existing.id);
        return AccountActionResult.ok(
            'You already registered ${existing.data()['name'] ?? 'a business'}.');
      }
      String? code;
      for (var i = 0; i < 5 && code == null; i++) {
        final candidate = generateShopCode();
        final taken =
            (await _codeRef(candidate).get(_server).timeout(_readTimeout))
                .exists;
        if (!taken) code = candidate;
      }
      if (code == null) {
        return AccountActionResult.fail('Could not reserve a shop code.');
      }
      _profile = {...?_profile, 'displayName': owner};
      final phone = _profilePhone;
      final now = DateTime.now().toIso8601String();
      final shopRef = _db.collection(FirestorePaths.shopsCollection).doc();
      final batch = _db.batch()
        ..set(shopRef, {
          'name': name,
          'code': code,
          'ownerUid': uid,
          'ownerName': owner,
          'ownerPhone': phone,
          'ownerPhoneKey': key,
          'businessPhone': phone,
          'createdAt': now,
          AccountApproval.fieldStatus: AccountApproval.statusPendingSystemAdmin,
          AccountApproval.fieldRequestedAt: now,
        })
        ..set(_memberRef(shopRef.id, uid),
            _memberDoc(uid, AccountApproval.roleOwner))
        ..set(_codeRef(code), {'shopId': shopRef.id, 'name': name})
        ..set(
            _auth.userDoc(uid),
            {
              ..._pointer(shopRef.id, AccountApproval.roleOwner),
              'displayName': owner,
            },
            SetOptions(merge: true));
      final error = await _awaitWrite(batch.commit());
      if (error != null) return AccountActionResult.fail(_errorMessage(error));
      _adopt(shopRef.id);
      _emit(AccountState(
        stage: AccountStage.businessPending,
        shopId: shopRef.id,
        shopName: name,
        shopCode: code,
        role: AccountRole.owner,
        displayName: owner,
        phone: phone,
        uid: uid,
        fromCache: true,
      ));
      return AccountActionResult.ok(
          'Business request submitted. Waiting for system admin approval.');
    } on FirebaseException catch (e) {
      return AccountActionResult.fail(_errorMessage(e.code));
    } on TimeoutException {
      return AccountActionResult.fail(_offline);
    }
  }

  /// Finds a business by its exact code via `/shopCodes/{CODE}`.
  Future<ShopCodeLookup> lookupShopByCode(String code) async {
    final normalized = normalizeShopCode(code);
    final problem = normalized.length < 4
        ? 'Enter the $codeLength-character shop code.'
        : _precheck();
    if (problem != null) return ShopCodeLookup(normalized, error: problem);
    try {
      final snap =
          await _codeRef(normalized).get(_server).timeout(_readTimeout);
      final shopId = AccountReducer.str(snap.data()?['shopId']);
      if (shopId == null) {
        return ShopCodeLookup(normalized,
            error: 'No business found with code $normalized. Check the '
                'code with the owner.');
      }
      return ShopCodeLookup(normalized,
          shopId: shopId,
          name: AccountReducer.str(snap.data()?['name']) ?? 'Business');
    } on FirebaseException catch (e) {
      return ShopCodeLookup(normalized, error: _errorMessage(e.code));
    } on TimeoutException {
      return ShopCodeLookup(normalized, error: _offline);
    }
  }

  /// Staff asks to join the business with [code]: pendingOwner member doc
  /// + users pointer in one batch. An approved member only gets the
  /// pointer back.
  Future<AccountActionResult> submitStaffJoinRequest(
      {required String code}) async {
    final lookup = await lookupShopByCode(code);
    final uid = _auth.currentUid;
    final shopId = lookup.shopId;
    if (shopId == null || uid == null) {
      return AccountActionResult.fail(lookup.error ?? 'Please log in first.');
    }
    final shopName = lookup.name ?? 'Business';
    final cur = _current;
    if (cur.linkedShopId == shopId &&
        (cur.stage == AccountStage.approved || cur.isAwaitingOwnerApproval)) {
      return AccountActionResult.ok('You are already in $shopName.');
    }
    final memberRef = _memberRef(shopId, uid);
    try {
      final existing = await memberRef.get(_server).timeout(_readTimeout);
      final role = AccountReducer.str(existing.data()?['role']);
      final status = existing.exists
          ? AccountReducer.str(existing.data()?[AccountApproval.fieldStatus]) ??
              AccountApproval.statusApproved
          : null;
      final approved = status == AccountApproval.statusApproved;
      // One batch, no separate delete: a denied batch leaves any existing
      // request untouched.
      final batch = _db.batch();
      if (status == null) {
        batch.set(memberRef, _memberDoc(uid, AccountApproval.roleStaff));
      } else if (status == AccountApproval.statusRejected) {
        // Re-open the rejected request (the rules allow exactly this).
        batch.update(memberRef, {
          'role': AccountApproval.roleStaff,
          AccountApproval.fieldStatus: AccountApproval.statusPendingOwner,
          AccountApproval.fieldRequestedAt: DateTime.now().toIso8601String(),
        });
      }
      batch.set(
          _auth.userDoc(uid),
          _pointer(
              shopId,
              approved
                  ? role ?? AccountApproval.roleStaff
                  : AccountApproval.roleStaff),
          SetOptions(merge: true));
      final error = await _awaitWrite(batch.commit());
      if (error != null) {
        return AccountActionResult.fail(_errorMessage(error));
      }
      _adopt(shopId);
      if (approved) return AccountActionResult.ok('Welcome back to $shopName.');
      _emit(AccountState(
        stage: AccountStage.staffPending,
        shopId: shopId,
        shopName: shopName,
        shopCode: lookup.code,
        role: AccountRole.staff,
        displayName: _profileName,
        phone: _profilePhone,
        uid: uid,
        fromCache: true,
      ));
      return AccountActionResult.ok('Request sent to $shopName. You can use '
          'the app while the owner reviews it.');
    } on FirebaseException catch (e) {
      return AccountActionResult.fail(_errorMessage(e.code));
    } on TimeoutException {
      return AccountActionResult.fail(_offline);
    }
  }

  // --------------------------------------------------- owner staff actions

  Future<AccountActionResult> ownerApproveMember({
    required String shopId,
    required String memberUid,
  }) =>
      _ownerWrite(
          shopId,
          memberUid,
          'Staff member approved.',
          (ref, uid) => ref.update({
                AccountApproval.fieldStatus: AccountApproval.statusApproved,
                AccountApproval.fieldApprovedAt:
                    DateTime.now().toIso8601String(),
                AccountApproval.fieldApprovedBy: uid,
                AccountApproval.fieldRejectedAt: FieldValue.delete(),
                AccountApproval.fieldRejectedBy: FieldValue.delete(),
                AccountApproval.fieldRejectionReason: FieldValue.delete(),
              }));

  Future<AccountActionResult> ownerRejectMember({
    required String shopId,
    required String memberUid,
    String? reason,
  }) {
    final why = (reason ?? '').trim();
    return _ownerWrite(
        shopId,
        memberUid,
        'Staff request rejected.',
        (ref, uid) => ref.update({
              AccountApproval.fieldStatus: AccountApproval.statusRejected,
              AccountApproval.fieldRejectedAt: DateTime.now().toIso8601String(),
              AccountApproval.fieldRejectedBy: uid,
              AccountApproval.fieldRejectionReason:
                  why.isEmpty ? FieldValue.delete() : why,
              AccountApproval.fieldApprovedAt: FieldValue.delete(),
              AccountApproval.fieldApprovedBy: FieldValue.delete(),
            }));
  }

  Future<AccountActionResult> ownerRemoveMember({
    required String shopId,
    required String memberUid,
  }) async {
    if (memberUid == _auth.currentUid) {
      return AccountActionResult.fail('You cannot remove yourself.');
    }
    return _ownerWrite(
        shopId, memberUid, 'Member removed.', (ref, _) => ref.delete());
  }

  Future<AccountActionResult> _ownerWrite(
      String shopId,
      String memberUid,
      String okMessage,
      Future<void> Function(_Doc ref, String uid) write) async {
    final problem = _precheck();
    if (problem != null) return AccountActionResult.fail(problem);
    final error = await _awaitWrite(
        write(_memberRef(shopId, memberUid), _auth.currentUid!));
    return error == null
        ? AccountActionResult.ok(okMessage)
        : AccountActionResult.fail(_errorMessage(error));
  }

  /// Staff delete their member doc; the owner of a pending / rejected
  /// business deletes it and its shop code. Then the pointer, local shop
  /// cache, saved state and LAN key are cleared → noAccount.
  Future<AccountActionResult> startOver() async {
    final problem = _precheck();
    if (problem != null) return AccountActionResult.fail(problem);
    final uid = _auth.currentUid!;
    final cur = _current;
    if (cur.isOwner && cur.stage == AccountStage.approved) {
      return AccountActionResult.fail(
          'An approved business cannot be deleted here. Use Log out instead.');
    }
    final shopId = cur.linkedShopId ?? _shopId;
    _detachShop();
    _adoptedShopId = null;
    _fallbackDone = true;
    if (shopId != null) {
      _goneShops.add(shopId);
      final code = cur.shopCode ?? '';
      if (cur.isOwner && code.isNotEmpty) {
        _fireAndForget(_codeRef(code).delete(), 'shopCodes delete');
      }
      _fireAndForget(_memberRef(shopId, uid).delete(), 'member delete');
      if (cur.isOwner) _fireAndForget(_shopRef(shopId).delete(), 'shop delete');
    }
    _writePointer(uid, null, null);
    await _forgetLocalShop();
    await (await SharedPreferences.getInstance()).remove('$_prefsPrefix$uid');
    _emitNoAccount();
    return AccountActionResult.ok(cur.isOwner
        ? 'Your business request was deleted. You can start again.'
        : 'Your join request was removed. You can join another business.');
  }

  // -------------------------------------------------------------- helpers

  /// Null when Firebase is up and a user is signed in, else the reason.
  String? _precheck() {
    if (!FirebaseInit.available) {
      return 'Cloud is not configured on this device.';
    }
    return _auth.currentUid == null ? 'Please log in first.' : null;
  }

  /// Waits briefly for the server ack. Returns the error code when the
  /// server rejected the write; null when acked or still queued (offline /
  /// slow — it commits once online).
  static Future<String?> _awaitWrite(Future<void> write) async {
    try {
      await write.timeout(_ackTimeout);
      return null;
    } on TimeoutException {
      _fireAndForget(write, 'queued write');
      return null;
    } on FirebaseException catch (e) {
      return e.code;
    } catch (_) {
      return 'unknown';
    }
  }

  static void _fireAndForget(Future<void> write, String label) {
    write.catchError((Object e) {
      if (kDebugMode) debugPrint('AccountService $label failed: $e');
    });
  }

  static bool _isDenied(Object e) =>
      e is FirebaseException && e.code == 'permission-denied';

  static String _errorMessage(String code) => switch (code) {
        'permission-denied' =>
          'The server refused this request (permission denied).',
        'not-found' => 'That record no longer exists.',
        'resource-exhausted' =>
          'The cloud is over its daily limit. Try again later.',
        'unavailable' || 'deadline-exceeded' => _offline,
        _ => 'Something went wrong ($code). Try again.',
      };

  _Doc _shopRef(String shopId) =>
      _db.collection(FirestorePaths.shopsCollection).doc(shopId);

  _Doc _memberRef(String shopId, String uid) =>
      _shopRef(shopId).collection(FirestorePaths.membersSubcollection).doc(uid);

  _Doc _codeRef(String code) => _db
      .collection(FirestorePaths.shopCodesCollection)
      .doc(normalizeShopCode(code));
}
