import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'auth_service_test.mocks.dart';

class _GoogleTokens extends Fake implements GoogleSignInAuthentication {
  @override
  String? get accessToken => 'google-access';
  @override
  String? get idToken => 'google-id';
}

class _GoogleAccount extends Fake implements GoogleSignInAccount {
  @override
  Future<GoogleSignInAuthentication> get authentication async =>
      _GoogleTokens();
}

class _FakeGoogleSignIn extends Fake implements GoogleSignIn {
  _FakeGoogleSignIn({this.account});

  /// Null when the person closes the Google window.
  final GoogleSignInAccount? account;
  bool signedOut = false;

  @override
  Future<GoogleSignInAccount?> signIn() async => account;

  @override
  Future<GoogleSignInAccount?> signOut() async {
    signedOut = true;
    return null;
  }
}

Matcher _authError(String message) =>
    isA<AuthException>().having((e) => e.message, 'message', message);

@GenerateNiceMocks([
  MockSpec<FirebaseAuth>(),
  MockSpec<UserCredential>(),
  MockSpec<User>(),
  MockSpec<IdTokenResult>(),
])
class _NetworkCalls extends Fake implements FirebaseFirestore {
  final calls = <String>[];

  @override
  Future<void> disableNetwork() async => calls.add('disable');

  @override
  Future<void> enableNetwork() async => calls.add('enable');
}

void main() {
  late AuthService authService;
  late MockFirebaseAuth mockAuth;
  late MockUser user;
  late MockUserCredential credential;
  late FakeFirebaseFirestore firestore;

  setUp(() {
    mockAuth = MockFirebaseAuth();
    firestore = FakeFirebaseFirestore();
    authService = AuthService(auth: mockAuth, firestore: firestore);

    user = MockUser();
    when(user.uid).thenReturn('alice');
    when(user.email).thenReturn('alice@example.com');
    when(user.displayName).thenReturn('Alice');
    credential = MockUserCredential();
    when(credential.user).thenReturn(user);
  });

  Future<Map<String, dynamic>?> userDocument() async =>
      (await firestore.doc('users/alice').get()).data();

  group('signInWithEmailAndPassword', () {
    void firebaseAnswers(Future<UserCredential> Function() answer) => when(
      mockAuth.signInWithEmailAndPassword(
        email: anyNamed('email'),
        password: anyNamed('password'),
      ),
    ).thenAnswer((_) => answer());

    Future<void> signIn() => authService.signInWithEmailAndPassword(
      email: 'alice@example.com',
      password: 'ValidPass1',
    );

    // Sign-in only checks that a password is there. Firebase decides if it is
    // right, and its reset page accepts any 6 characters.
    test('rejects an empty password without calling Firebase', () async {
      await expectLater(
        authService.signInWithEmailAndPassword(
          email: 'test@example.com',
          password: '',
        ),
        throwsA(_authError('Please enter your password')),
      );
      verifyNever(
        mockAuth.signInWithEmailAndPassword(
          email: anyNamed('email'),
          password: anyNamed('password'),
        ),
      );
    });

    for (final email in [
      '',
      'not-an-email',
      '@example.com',
      'scout@',
      'scout@example',
      'two words@example.com',
      'a@b@example.com',
    ]) {
      test('throws AuthExceptionInvalidEmail for "$email"', () async {
        await expectLater(
          authService.signInWithEmailAndPassword(
            email: email,
            password: 'ValidPass1',
          ),
          throwsA(isA<AuthExceptionInvalidEmail>()),
        );
        verifyNever(
          mockAuth.signInWithEmailAndPassword(
            email: anyNamed('email'),
            password: anyNamed('password'),
          ),
        );
      });
    }

    for (final (email, password) in [
      ('scout+frc@gmail.com', 'ValidPass1'),
      ("o'brien@team-7461.org", 'ValidPass1'),
      ('zoë@example.co.uk', 'ValidPass1'),
      ('test@example.com', 'sushi1'),
      ('test@example.com', 'alllowercase'),
    ]) {
      test('passes $email with password "$password" to Firebase', () async {
        firebaseAnswers(() async => credential);

        await authService.signInWithEmailAndPassword(
          email: email,
          password: password,
        );
        verify(
          mockAuth.signInWithEmailAndPassword(email: email, password: password),
        ).called(1);
      });
    }

    for (final (code, message) in [
      ('wrong-password', 'Incorrect email or password'),
      ('user-not-found', 'Incorrect email or password'),
      // What Firebase sends for a wrong email or password when email
      // enumeration protection is on.
      ('invalid-credential', 'Incorrect email or password'),
      // What the Windows plugin sends for the same answer.
      ('unknown-error', 'Incorrect email or password'),
      ('invalid-email', 'Please enter a valid email address'),
      ('user-disabled', 'This account has been disabled'),
      ('too-many-requests', 'Too many failed attempts. Please try again later'),
      ('network-request-failed', 'Network error. Please check your connection'),
      ('some-new-code', 'Authentication failed'),
    ]) {
      test('Firebase code $code reads "$message"', () async {
        firebaseAnswers(
          () async => throw FirebaseAuthException(
            code: code,
            message: 'technical text',
          ),
        );
        await expectLater(signIn(), throwsA(_authError(message)));
      });
    }

    // The Windows plugin does this without a network.
    testWidgets('no answer is a network error', (tester) async {
      firebaseAnswers(() => Completer<UserCredential>().future);
      Object? error;
      unawaited(signIn().then((_) {}, onError: (Object e) => error = e));
      await tester.pump(const Duration(seconds: 19));
      expect(error, isNull);
      await tester.pump(const Duration(seconds: 1));
      expect(error, isA<AuthExceptionNetworkError>());
    });

    test('any other failure is a network error', () async {
      firebaseAnswers(() async => throw Exception('socket closed'));
      await expectLater(signIn(), throwsA(isA<AuthExceptionNetworkError>()));
    });

    // The rules refuse a new user document with any membership in it.
    test('the first sign-in creates a user document with no teams', () async {
      firebaseAnswers(() async => credential);
      await signIn();

      final data = (await userDocument())!;
      expect(data['email'], 'alice@example.com');
      expect(data['displayName'], 'Alice');
      expect(data['teamMemberships'], isEmpty);
      expect(data, isNot(contains('currentTeamId')));
    });

    test('a later sign-in keeps the teams', () async {
      await firestore.doc('users/alice').set({
        'email': 'alice@example.com',
        'displayName': 'Alice',
        'currentTeamId': 'teamA',
        'teamMemberships': {'teamA': 'admin', 'teamB': 'member'},
      });
      firebaseAnswers(() async => credential);
      await signIn();

      final data = (await userDocument())!;
      expect(data['currentTeamId'], 'teamA');
      expect(data['teamMemberships'], {'teamA': 'admin', 'teamB': 'member'});
      expect(data['lastLoginAt'], isNotNull);
    });
  });

  group('signInWithGoogle', () {
    AuthService withGoogle(GoogleSignInAccount? account) => AuthService(
      auth: mockAuth,
      firestore: firestore,
      googleSignIn: _FakeGoogleSignIn(account: account),
    );

    test('signs in to Firebase with the Google tokens', () async {
      when(
        mockAuth.signInWithCredential(any),
      ).thenAnswer((_) async => credential);

      await withGoogle(_GoogleAccount()).signInWithGoogle();

      final sent =
          verify(mockAuth.signInWithCredential(captureAny)).captured.single
              as OAuthCredential;
      expect(sent.accessToken, 'google-access');
      expect(sent.idToken, 'google-id');
      expect((await userDocument())!['teamMemberships'], isEmpty);
    });

    test('closing the Google window is not a network error', () async {
      await expectLater(
        withGoogle(null).signInWithGoogle(),
        throwsA(_authError('Sign in cancelled')),
      );
      verifyNever(mockAuth.signInWithCredential(any));
    });

    test('a Firebase refusal reads as a plain message', () async {
      when(
        mockAuth.signInWithCredential(any),
      ).thenThrow(FirebaseAuthException(code: 'user-disabled'));

      await expectLater(
        withGoogle(_GoogleAccount()).signInWithGoogle(),
        throwsA(_authError('This account has been disabled')),
      );
    });

    test('Windows and Linux have no Google sign-in', () async {
      await expectLater(
        authService.signInWithGoogle(),
        throwsA(_authError('Google Sign-In is not supported on this platform')),
      );
    });
  });

  // Scouts share tablets. If the Google session stays, the next person signs in
  // as the last one with no account choice.
  test('signOut ends the Firebase session and the Google session', () async {
    final google = _FakeGoogleSignIn();
    await AuthService(
      auth: mockAuth,
      firestore: firestore,
      googleSignIn: google,
    ).signOut();

    verify(mockAuth.signOut()).called(1);
    expect(google.signedOut, isTrue);
  });

  group('forceRefreshClaims', () {
    // Without `true`, Firebase returns the cached token. A new member then has
    // no claim, and the rules refuse every read for up to an hour.
    test('asks the server for a new token and returns its claims', () async {
      final token = MockIdTokenResult();
      when(token.claims).thenReturn({
        'teams': {'teamA': 'member'},
      });
      when(mockAuth.currentUser).thenReturn(user);
      when(user.getIdTokenResult(any)).thenAnswer((_) async => token);

      expect(await authService.forceRefreshClaims(), {
        'teams': {'teamA': 'member'},
      });
      expect(verify(user.getIdTokenResult(captureAny)).captured, [true]);
    });

    // The Windows plugin gives the token only.
    test('reads the claims from the token if the plugin gives none', () async {
      const payload = {
        'name': 'Zoë?>',
        'teams': {'teamA': 'member'},
      };
      final part = base64Url.encode(utf8.encode(jsonEncode(payload)));
      final token = MockIdTokenResult();
      when(token.claims).thenReturn(null);
      // A real token has no padding.
      when(token.token).thenReturn('head.${part.replaceAll('=', '')}.sign');
      when(mockAuth.currentUser).thenReturn(user);
      when(user.getIdTokenResult(any)).thenAnswer((_) async => token);

      expect(await authService.forceRefreshClaims(), payload);
      await authService.refreshStaleClaims({'teamA': 'member'});
      expect(verify(user.getIdTokenResult(captureAny)).captured, [true, false]);
    });

    group('connects Firestore again with the new token', () {
      tearDown(() => debugDefaultTargetPlatformOverride = null);

      Future<List<String>> callsOn(
        TargetPlatform platform, {
        bool reconnect = true,
      }) async {
        debugDefaultTargetPlatformOverride = platform;
        final network = _NetworkCalls();
        final token = MockIdTokenResult();
        when(token.claims).thenReturn({'teams': <String, String>{}});
        when(mockAuth.currentUser).thenReturn(user);
        when(user.getIdTokenResult(any)).thenAnswer((_) async {
          network.calls.add('token');
          return token;
        });
        await AuthService(
          auth: mockAuth,
          firestore: network,
        ).forceRefreshClaims(reconnect: reconnect);
        return network.calls;
      }

      test('on Windows', () async {
        expect(await callsOn(TargetPlatform.windows), [
          'token',
          'disable',
          'enable',
        ]);
      });

      test('not after a leave', () async {
        expect(await callsOn(TargetPlatform.windows, reconnect: false), [
          'token',
        ]);
      });

      test('not on a phone, which does it by itself', () async {
        expect(await callsOn(TargetPlatform.android), ['token']);
      });
    });

    test('has no claims when nobody is signed in', () async {
      when(mockAuth.currentUser).thenReturn(null);
      expect(await authService.forceRefreshClaims(), isEmpty);
    });
  });

  group('refreshStaleClaims', () {
    /// Whether a token with [claims] is refreshed, for a teamA admin.
    Future<bool> refreshes(Map<String, dynamic>? claims) async {
      final token = MockIdTokenResult();
      when(mockAuth.currentUser).thenReturn(user);
      when(token.claims).thenReturn(claims);
      when(user.getIdTokenResult(any)).thenAnswer((_) async => token);

      await authService.refreshStaleClaims({'teamA': 'admin'});
      return verify(user.getIdTokenResult(captureAny)).captured.contains(true);
    }

    test('refreshes after a promotion', () async {
      expect(
        await refreshes({
          'teams': {'teamA': 'member'},
        }),
        isTrue,
      );
    });

    test('refreshes after a removal from another team', () async {
      expect(
        await refreshes({
          'teams': {'teamA': 'admin', 'teamB': 'member'},
        }),
        isTrue,
      );
    });

    test('refreshes a token with no teams', () async {
      expect(await refreshes({}), isTrue);
      expect(await refreshes(null), isTrue);
    });

    test('keeps a token that is up to date', () async {
      // The web plugin returns nested maps with untyped keys.
      expect(
        await refreshes({
          'teams': <Object?, Object?>{'teamA': 'admin'},
        }),
        isFalse,
      );
    });
  });

  group('sendPasswordResetEmail', () {
    void firebaseThrows(Object error) => when(
      mockAuth.sendPasswordResetEmail(email: anyNamed('email')),
    ).thenThrow(error);

    for (final email in ['test@example.com', 'scout+frc@gmail.com']) {
      test('asks Firebase to write to $email', () async {
        await authService.sendPasswordResetEmail(email);
        verify(mockAuth.sendPasswordResetEmail(email: email)).called(1);
      });
    }

    for (final email in ['', 'not-an-email']) {
      test('refuses "$email" without calling Firebase', () async {
        await expectLater(
          authService.sendPasswordResetEmail(email),
          throwsA(isA<AuthExceptionInvalidEmail>()),
        );
        verifyNever(mockAuth.sendPasswordResetEmail(email: anyNamed('email')));
      });
    }

    testWidgets('no answer is a network error', (tester) async {
      when(
        mockAuth.sendPasswordResetEmail(email: anyNamed('email')),
      ).thenAnswer((_) => Completer<void>().future);
      Object? error;
      unawaited(
        authService
            .sendPasswordResetEmail('test@example.com')
            .catchError((Object e) => error = e),
      );
      await tester.pump(const Duration(seconds: 20));
      expect(error, isA<AuthExceptionNetworkError>());
    });

    // An error here would tell a stranger which emails have an account.
    test('treats user-not-found like success', () async {
      firebaseThrows(FirebaseAuthException(code: 'user-not-found'));
      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        completes,
      );
    });

    test('maps other Firebase errors to a plain message', () async {
      firebaseThrows(FirebaseAuthException(code: 'network-request-failed'));
      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        throwsA(_authError('Network error. Please check your connection')),
      );
    });

    test('maps too-many-requests to AuthExceptionTooManyAttempts', () async {
      firebaseThrows(FirebaseAuthException(code: 'too-many-requests'));
      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        throwsA(isA<AuthExceptionTooManyAttempts>()),
      );
    });

    test('hides the text of an unknown error', () async {
      firebaseThrows(Exception('socket closed'));
      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        throwsA(_authError('Please check your connection and try again')),
      );
    });
  });
}
