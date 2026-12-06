import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import 'auth_support.dart';
import 'firebase_init.dart';
import 'firestore_paths.dart';

/// Stable phone + password identity for device users.
///
/// Firebase has no "phone + password" provider without SMS, so the
/// normalized phone number maps to a synthetic email
/// (`<phoneKey>@phone.alex-pos.app`) on the native email/password
/// provider. Each phone gets a permanent uid that survives reinstalls and
/// new devices. The Auth email prefix is therefore the TRUSTED phone key
/// ([currentPhoneKey]) — security rules compare against it.
///
/// Login and register only talk to Firebase Auth. Firestore writes here
/// are fire-and-forget: write futures only complete on a server ack and
/// would hang the login screen offline / over quota.
///
/// Password reset is out of band: a super admin resets it from the
/// Firebase console (the synthetic email cannot receive mail).
class UserAuthService {
  UserAuthService._internal();
  static final UserAuthService _instance = UserAuthService._internal();
  factory UserAuthService() => _instance;

  /// Synthetic email domain. Never receives mail.
  static const String emailDomain = 'phone.alex-pos.app';

  /// Country code for local numbers (deployment region: Rwanda, +250).
  static const String defaultCountryCode = '250';

  /// Firebase enforces a 6-character minimum on email/password accounts.
  static const int minPasswordLength = kMinAuthPasswordLength;

  User? get _user =>
      FirebaseInit.available ? FirebaseAuth.instance.currentUser : null;

  String? get currentUid => _user?.uid;

  bool get isSignedIn => _user != null;

  /// The trusted phone key of the signed-in user (Auth email prefix).
  /// Zero reads.
  String? get currentPhoneKey => phoneKeyFromEmail(_user?.email);

  /// Display name stored on the Auth profile (set at registration).
  String? get currentAuthDisplayName {
    final name = _user?.displayName?.trim();
    return name == null || name.isEmpty ? null : name;
  }

  /// Emits on login / logout.
  Stream<User?> authStateChanges() => FirebaseAuth.instance.authStateChanges();

  /// Normalizes a raw phone into the digits-only account key:
  /// digits only; a leading `00` is stripped; a leading `0` becomes `250…`;
  /// a bare 9-digit number starting with 7 gets `250`; `2500…` drops the
  /// trunk 0 typed after the country code.
  static String normalizePhone(String raw) {
    var digits = raw.replaceAll(RegExp(r'\D'), '');
    if (digits.isEmpty) return '';
    if (digits.startsWith('00')) {
      digits = digits.substring(2);
    }
    if (digits.startsWith('0')) {
      digits = '$defaultCountryCode${digits.substring(1)}';
    }
    if (digits.length == 9 && digits.startsWith('7')) {
      digits = '$defaultCountryCode$digits';
    }
    if (digits.startsWith('${defaultCountryCode}0')) {
      digits = '$defaultCountryCode${digits.substring(4)}';
    }
    return digits;
  }

  /// The normalization used before the current rules (no bare-9-digit or
  /// `2500…` handling). Login falls back to it so accounts created with
  /// the old key keep working.
  static String legacyNormalizePhone(String raw) {
    var digits = raw.replaceAll(RegExp(r'\D'), '');
    if (digits.startsWith('00')) {
      digits = digits.substring(2);
    } else if (digits.startsWith('0')) {
      digits = '$defaultCountryCode${digits.substring(1)}';
    }
    return digits;
  }

  static String syntheticEmail(String phoneKey) => '$phoneKey@$emailDomain';

  /// Extracts the phone key from a synthetic account email.
  static String? phoneKeyFromEmail(String? email) {
    if (email == null) return null;
    final at = email.indexOf('@');
    if (at <= 0) return null;
    if (email.substring(at + 1).toLowerCase() != emailDomain) return null;
    return email.substring(0, at);
  }

  /// Creates a phone + password account. The `/users/{uid}` profile is
  /// written once here, fire-and-forget.
  Future<AuthAttemptResult> register({
    required String phone,
    required String password,
    required String displayName,
  }) async {
    if (!FirebaseInit.available) {
      return AuthAttemptResult.fail(
        'Cloud is not configured on this device. Accounts require '
        'Firebase to be set up.',
      );
    }
    final rawPhone = phone.trim();
    final phoneKey = normalizePhone(rawPhone);
    final name = displayName.trim();
    if (phoneKey.length < 9) {
      return AuthAttemptResult.fail('Enter a valid phone number.');
    }
    if (name.isEmpty) {
      return AuthAttemptResult.fail('Your name is required.');
    }
    if (password.length < minPasswordLength) {
      return AuthAttemptResult.fail(
        'Password must be at least $minPasswordLength characters.',
      );
    }
    try {
      final cred = await FirebaseAuth.instance.createUserWithEmailAndPassword(
        email: syntheticEmail(phoneKey),
        password: password,
      );
      final user = cred.user;
      if (user == null) {
        return AuthAttemptResult.fail('Sign-up failed. Please try again.');
      }
      _fireAndForget(
        userDoc(user.uid).set({
          'phone': rawPhone,
          'phoneKey': phoneKey,
          'displayName': name,
          'createdAt': FieldValue.serverTimestamp(),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true)),
        'register profile',
      );
      _fireAndForget(user.updateDisplayName(name), 'register auth name');
      return AuthAttemptResult.ok(user.uid, 'Account created.');
    } on FirebaseAuthException catch (e) {
      return AuthAttemptResult.fail(_readableError(e));
    } catch (e) {
      if (kDebugMode) debugPrint('UserAuthService.register error: $e');
      return AuthAttemptResult.fail('Sign-up failed. Please try again.');
    }
  }

  /// Logs in with phone + password (Firebase Auth only, no Firestore).
  Future<AuthAttemptResult> login({
    required String phone,
    required String password,
  }) async {
    if (!FirebaseInit.available) {
      return AuthAttemptResult.fail('Cloud is not configured on this device.');
    }
    final phoneKey = normalizePhone(phone.trim());
    if (phoneKey.length < 9) {
      return AuthAttemptResult.fail('Enter a valid phone number.');
    }
    if (password.isEmpty) {
      return AuthAttemptResult.fail('Password is required.');
    }
    final legacyKey = legacyNormalizePhone(phone.trim());
    try {
      return await _signIn(phoneKey, password);
    } on FirebaseAuthException catch (e) {
      final retryLegacy = legacyKey != phoneKey &&
          legacyKey.length >= 9 &&
          const {'user-not-found', 'invalid-credential', 'wrong-password'}
              .contains(e.code);
      if (retryLegacy) {
        try {
          return await _signIn(legacyKey, password);
        } on FirebaseAuthException catch (_) {
          // Report the error for the canonical key below.
        } catch (_) {}
      }
      return AuthAttemptResult.fail(_readableError(e));
    } catch (e) {
      if (kDebugMode) debugPrint('UserAuthService.login error: $e');
      return AuthAttemptResult.fail('Login failed. Please try again.');
    }
  }

  Future<AuthAttemptResult> _signIn(String phoneKey, String password) async {
    final cred = await FirebaseAuth.instance.signInWithEmailAndPassword(
      email: syntheticEmail(phoneKey),
      password: password,
    );
    final uid = cred.user?.uid;
    if (uid == null) {
      return AuthAttemptResult.fail('Login failed. Please try again.');
    }
    return AuthAttemptResult.ok(uid);
  }

  Future<void> signOut() async {
    if (!FirebaseInit.available) return;
    try {
      await FirebaseAuth.instance.signOut();
    } catch (e) {
      if (kDebugMode) debugPrint('UserAuthService.signOut error: $e');
    }
  }

  /// Changes the signed-in user's own password. Firebase requires a
  /// recent sign-in, so the current password is checked first.
  Future<AuthAttemptResult> changePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    final user = _user;
    final email = user?.email;
    if (user == null || email == null) {
      return AuthAttemptResult.fail('Sign in to change your password.');
    }
    if (newPassword.length < minPasswordLength) {
      return AuthAttemptResult.fail(
        'New password must be at least $minPasswordLength characters.',
      );
    }
    if (newPassword == currentPassword) {
      return AuthAttemptResult.fail(
        'The new password is the same as the current one.',
      );
    }
    try {
      await user.reauthenticateWithCredential(
        EmailAuthProvider.credential(email: email, password: currentPassword),
      );
      await user.updatePassword(newPassword);
      return AuthAttemptResult.ok(user.uid, 'Password changed.');
    } on FirebaseAuthException catch (e) {
      if (const {'wrong-password', 'invalid-credential'}.contains(e.code)) {
        return AuthAttemptResult.fail('Current password is incorrect.');
      }
      return AuthAttemptResult.fail(_readableError(e));
    } catch (e) {
      if (kDebugMode) debugPrint('UserAuthService.changePassword error: $e');
      return AuthAttemptResult.fail(
        'Could not change the password. Check your connection and try again.',
      );
    }
  }

  /// Updates the person label on `/users/{uid}` and the Auth profile.
  /// Fire-and-forget; returns false only when nobody is signed in.
  bool updateDisplayName(String displayName) {
    final user = _user;
    final name = displayName.trim();
    if (user == null || name.isEmpty) return false;
    _fireAndForget(
      userDoc(user.uid).set({
        'displayName': name,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true)),
      'display name',
    );
    _fireAndForget(user.updateDisplayName(name), 'auth display name');
    return true;
  }

  DocumentReference<Map<String, dynamic>> userDoc(String uid) =>
      FirebaseFirestore.instance
          .collection(FirestorePaths.usersCollection)
          .doc(uid);

  static void _fireAndForget(Future<void> write, String label) {
    write.catchError((Object e) {
      if (kDebugMode) debugPrint('UserAuthService $label write failed: $e');
    });
  }

  String _readableError(FirebaseAuthException e) => readableFirebaseAuthError(
        e,
        credentialNoun: 'phone number',
        minPasswordLength: minPasswordLength,
      );
}
