import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, mapEquals;
import 'package:google_sign_in/google_sign_in.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'auth_exceptions.dart';
import '../../data/models/user_profile.dart';

class AuthService {
  /// Without a network, the Windows plugin never answers. If the answer comes
  /// after this limit, the app still signs the person in.
  static const _answerLimit = Duration(seconds: 20);

  final FirebaseAuth _auth;
  final GoogleSignIn? _googleSignIn;
  final FirebaseFirestore _firestore;

  AuthService({
    FirebaseAuth? auth,
    GoogleSignIn? googleSignIn,
    FirebaseFirestore? firestore,
  })  : _auth = auth ?? FirebaseAuth.instance,
        _googleSignIn = googleSignIn,
        _firestore = firestore ?? FirebaseFirestore.instance;

  Stream<User?> get authStateChanges => _auth.authStateChanges();

  User? get currentUser => _auth.currentUser;

  bool get isGoogleSignInSupported => _googleSignIn != null;

  Future<UserCredential> signInWithGoogle() async {
    if (_googleSignIn == null) {
      throw const AuthException('Google Sign-In is not supported on this platform');
    }
    
    try {
      final GoogleSignInAccount? googleUser = await _googleSignIn.signIn();

      if (googleUser == null) {
        throw const AuthException('Sign in cancelled');
      }

      final GoogleSignInAuthentication googleAuth =
          await googleUser.authentication;

      final credential = GoogleAuthProvider.credential(
        accessToken: googleAuth.accessToken,
        idToken: googleAuth.idToken,
      );

      final userCredential = await _auth.signInWithCredential(credential);
      
      await _ensureUserDocument(userCredential.user!);
      
      return userCredential;
    } on FirebaseAuthException catch (e) {
      throw AuthException(_getAuthErrorMessage(e.code), code: e.code);
    } catch (e) {
      if (e is AuthException) rethrow;
      throw AuthExceptionNetworkError(e.toString());
    }
  }

  Future<void> signOut() async {
    await _auth.signOut();
    await _googleSignIn?.signOut();
  }

  Future<void> _ensureUserDocument(User user) async {
    final userRef = _firestore.collection('users').doc(user.uid);
    final doc = await userRef.get();

    if (!doc.exists) {
      await userRef.set({
        'email': user.email ?? '',
        'displayName': user.displayName,
        'photoURL': user.photoURL,
        'teamMemberships': {},
        'createdAt': Timestamp.fromDate(DateTime.now()),
        'lastLoginAt': Timestamp.fromDate(DateTime.now()),
      });
    } else {
      await userRef.update({
        'lastLoginAt': Timestamp.fromDate(DateTime.now()),
      });
    }
  }

  /// Force-refreshes the ID token and returns its custom claims. Used after
  /// a team create/join so the new `teams` claim takes effect immediately.
  ///
  /// A new connection makes other reads fail at that moment. Without
  /// [reconnect], Firestore on Windows keeps the old one. That is enough if the
  /// person only lost a team.
  Future<Map<String, dynamic>> forceRefreshClaims({
    bool reconnect = true,
  }) async {
    final user = _auth.currentUser;
    if (user == null) return const {};
    return _claimsOf(await _newToken(user, reconnect: reconnect));
  }

  /// The Windows plugin gives the token only, so this reads the claims from it.
  /// The server checks the token, so the app does not have to.
  static Map<String, dynamic> _claimsOf(IdTokenResult result) {
    final claims = result.claims;
    if (claims != null) return claims;
    final parts = result.token?.split('.') ?? const [];
    if (parts.length != 3) return const {};
    final payload = base64Url.decode(base64Url.normalize(parts[1]));
    return jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
  }

  /// Refreshes the ID token if its `teams` claim does not match
  /// [memberships], which come from the server.
  ///
  /// An admin can promote or remove this person from another device. The token
  /// on this device keeps the old role for up to an hour, so without this a new
  /// admin sees the admin tools and the server refuses each one.
  Future<void> refreshStaleClaims(Map<String, String> memberships) async {
    final user = _auth.currentUser;
    if (user == null) return;
    final claims = _claimsOf(await user.getIdTokenResult());
    final teams = Map<String, dynamic>.from((claims['teams'] as Map?) ?? {});
    if (!mapEquals<String, dynamic>(teams, memberships)) {
      await _newToken(user);
    }
  }

  /// On Windows, Firestore keeps its open connection with the old token, and
  /// the server then refuses a new team. The other platforms connect again by
  /// themselves.
  Future<IdTokenResult> _newToken(User user, {bool reconnect = true}) async {
    final result = await user.getIdTokenResult(true);
    if (reconnect &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.windows) {
      try {
        await _firestore.disableNetwork();
      } finally {
        await _firestore.enableNetwork();
      }
    }
    return result;
  }

  Future<UserProfile?> getUserProfile(
    String uid, {
    bool fromServer = false,
  }) async {
    final doc = await _firestore
        .collection('users')
        .doc(uid)
        .get(
          GetOptions(
            source: fromServer ? Source.server : Source.serverAndCache,
          ),
        );
    if (doc.exists) {
      return UserProfile.fromFirestore(doc);
    }
    return null;
  }

  String _getAuthErrorMessage(String code) {
    switch (code) {
      case 'user-disabled':
        return 'This account has been disabled';
      case 'operation-not-allowed':
        return 'Operation not allowed';
      case 'network-request-failed':
        return 'Network error. Please check your connection';
      default:
        return 'Authentication failed';
    }
  }

  Future<UserCredential> signInWithEmailAndPassword({
    required String email,
    required String password,
  }) async {
    if (!_isValidEmail(email)) {
      throw const AuthExceptionInvalidEmail();
    }

    // No strength rule here: the account exists already, and Firebase's own
    // reset page accepts simpler passwords than a rule in the app would.
    if (password.isEmpty) {
      throw const AuthException('Please enter your password');
    }

    try {
      final credential = await _auth
          .signInWithEmailAndPassword(email: email, password: password)
          .timeout(_answerLimit);

      await _ensureUserDocument(credential.user!);

      return credential;
    } on FirebaseAuthException catch (e) {
      // The Windows plugin does not know Firebase's answer to a wrong email or
      // password, and sends this code instead. A missing network has its own.
      if (e.code == 'unknown-error') throw const AuthExceptionWrongPassword();
      throw _mapFirebaseAuthException(e);
    } catch (e) {
      if (e is AuthException) rethrow;
      throw AuthExceptionNetworkError(e.toString());
    }
  }

  /// Catches typing mistakes only. Firebase decides if an address is real, so
  /// this must not reject a valid one, such as `scout+frc@gmail.com`.
  static bool _isValidEmail(String email) {
    return RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email);
  }

  AuthException _mapFirebaseAuthException(FirebaseAuthException e) {
    switch (e.code) {
      // One message for all three, so it does not say which emails have an
      // account.
      case 'user-not-found':
      case 'wrong-password':
      case 'invalid-credential':
        return const AuthExceptionWrongPassword();
      case 'too-many-requests':
        return const AuthExceptionTooManyAttempts();
      case 'invalid-email':
        return const AuthExceptionInvalidEmail();
      default:
        return AuthException(_getAuthErrorMessage(e.code), code: e.code);
    }
  }

  /// Sends a reset link. Returns normally when no account has this email: an
  /// error would tell a stranger which emails have one.
  Future<void> sendPasswordResetEmail(String email) async {
    if (!_isValidEmail(email)) {
      throw const AuthExceptionInvalidEmail();
    }

    try {
      await _auth.sendPasswordResetEmail(email: email).timeout(_answerLimit);
    } on FirebaseAuthException catch (e) {
      if (e.code == 'user-not-found') return;
      throw _mapFirebaseAuthException(e);
    } catch (_) {
      throw const AuthExceptionNetworkError(
        'Please check your connection and try again',
      );
    }
  }
}
