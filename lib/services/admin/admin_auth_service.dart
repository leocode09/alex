import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../firebase_options.dart';
import '../cloud/auth_support.dart';
import '../cloud/firebase_init.dart';
import '../cloud/firestore_paths.dart';
import 'admin_data_service.dart';

/// Authenticates a super admin against Firebase on a separate named
/// Firebase app ("admin"), so signing in as admin never replaces the POS
/// user's session on the default app.
///
/// On sign-in it reads `/admins/{uid}` with the admin app's Firestore.
/// A missing doc OR a `permission-denied` (rules only let admins read
/// `/admins`) means "not an admin": the account is signed out again.
///
/// The session is in memory only: admins re-authenticate after every
/// restart so a lost device can't stay in admin mode. Firebase Auth keeps
/// its own signed-in user on disk, so a flag records that the admin app
/// was used and [clearStaleSession] signs it out at the next boot.
///
/// It is the one source of the admin session: pages listen to it.
class AdminAuthService extends ChangeNotifier {
  AdminAuthService._internal();
  static final AdminAuthService _instance = AdminAuthService._internal();
  factory AdminAuthService() => _instance;

  static const String _adminAppName = 'admin';

  FirebaseAuth? _auth;
  FirebaseFirestore? _db;
  Future<void>? _init;

  static const String _usedPrefKey = 'admin_app_used';

  String? _uid;

  String? get currentUid => _uid;
  bool get isSignedIn => _uid != null;

  /// True iff Firebase is available at all.
  bool get available => FirebaseInit.available;

  /// Firestore bound to the admin's auth context. Admin screens must use
  /// this instance so rules see the admin uid.
  FirebaseFirestore? get db => _uid == null ? null : _db;

  Future<void> _ensureApp() {
    return _init ??= () async {
      try {
        FirebaseApp app;
        try {
          app = Firebase.app(_adminAppName);
        } catch (_) {
          app = await Firebase.initializeApp(
            name: _adminAppName,
            options: DefaultFirebaseOptions.currentPlatform,
          );
        }
        _auth = FirebaseAuth.instanceFor(app: app);
        _db = FirebaseFirestore.instanceFor(app: app);
      } catch (e) {
        _init = null; // allow a later retry
        if (kDebugMode) {
          debugPrint('AdminAuthService init error: $e');
        }
      }
    }();
  }

  Future<AuthAttemptResult> signIn({
    required String email,
    required String password,
  }) async {
    if (!available) {
      return AuthAttemptResult.fail(
        'Cloud is not configured on this device. '
        'Run `flutterfire configure` to enable the admin panel.',
      );
    }
    final cleanedEmail = email.trim();
    if (cleanedEmail.isEmpty) {
      return AuthAttemptResult.fail('Email is required.');
    }
    if (password.isEmpty) {
      return AuthAttemptResult.fail('Password is required.');
    }
    await _ensureApp();
    final auth = _auth;
    final db = _db;
    if (auth == null || db == null) {
      return AuthAttemptResult.fail('Admin auth is unavailable.');
    }

    final User? user;
    try {
      final cred = await auth.signInWithEmailAndPassword(
        email: cleanedEmail,
        password: password,
      );
      user = cred.user;
    } on FirebaseAuthException catch (e) {
      return AuthAttemptResult.fail(
        readableFirebaseAuthError(e, credentialNoun: 'email'),
      );
    } catch (e) {
      return AuthAttemptResult.fail('Sign-in failed: $e');
    }
    if (user == null) {
      return AuthAttemptResult.fail('Sign-in failed.');
    }

    // Allowlist check. Anything but a confirmed /admins doc signs the
    // account out again so nobody is left "partly signed in".
    String? failure;
    try {
      final doc = await db
          .collection(FirestorePaths.adminsCollection)
          .doc(user.uid)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 15));
      if (!doc.exists) {
        failure = 'This account is not authorized for admin access.';
      }
    } on FirebaseException catch (e) {
      failure = e.code == 'permission-denied'
          ? 'This account is not authorized for admin access.'
          : 'Could not verify admin access (${e.code}). Check the '
              'connection and try again.';
    } on TimeoutException {
      failure = 'Could not verify admin access: no connection to the '
          'server. Try again.';
    } catch (e) {
      failure = 'Could not verify admin access: $e';
    }
    if (failure != null) {
      await _signOutQuietly(auth);
      return AuthAttemptResult.fail(failure);
    }

    _uid = user.uid;
    await _setUsedFlag(true);
    notifyListeners();
    return AuthAttemptResult.ok(user.uid);
  }

  Future<void> signOut() async {
    final auth = _auth;
    _uid = null;
    AdminDataService.instance.clear();
    notifyListeners();
    if (auth != null) {
      await _signOutQuietly(auth);
    }
    await _setUsedFlag(false);
  }

  /// Boot: signs out an admin Firebase user left on disk by a session
  /// that ended without "Sign out" (app killed, phone restarted).
  Future<void> clearStaleSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_usedPrefKey) != true || !available) return;
      if (_uid != null) return;
      await _ensureApp();
      final auth = _auth;
      if (auth == null) return;
      await _signOutQuietly(auth);
      await prefs.remove(_usedPrefKey);
    } catch (e) {
      if (kDebugMode) debugPrint('AdminAuthService stale sign-out: $e');
    }
  }

  static Future<void> _setUsedFlag(bool used) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (used) {
        await prefs.setBool(_usedPrefKey, true);
      } else {
        await prefs.remove(_usedPrefKey);
      }
    } catch (_) {
      // Best effort: the flag only speeds up clean-up.
    }
  }

  static Future<void> _signOutQuietly(FirebaseAuth auth) async {
    try {
      await auth.signOut();
    } catch (_) {
      // ignore
    }
  }
}
