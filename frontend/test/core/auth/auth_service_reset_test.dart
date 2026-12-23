import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_service.dart';

import 'auth_service_reset_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<FirebaseAuth>(),
  MockSpec<FirebaseFirestore>(),
])
void main() {
  late AuthService authService;
  late MockFirebaseAuth mockAuth;
  late MockFirebaseFirestore mockFirestore;

  setUp(() {
    mockAuth = MockFirebaseAuth();
    mockFirestore = MockFirebaseFirestore();
    authService = AuthService(auth: mockAuth, firestore: mockFirestore);
  });

  group('AuthService.sendPasswordResetEmail', () {
    test('calls FirebaseAuth.sendPasswordResetEmail', () async {
      when(mockAuth.sendPasswordResetEmail(email: anyNamed('email')))
          .thenAnswer((_) async {});

      await authService.sendPasswordResetEmail('test@example.com');

      verify(mockAuth.sendPasswordResetEmail(email: 'test@example.com'))
          .called(1);
    });

    test('throws AuthExceptionInvalidEmail for malformed email', () async {
      expect(
        () => authService.sendPasswordResetEmail('not-an-email'),
        throwsA(isA<AuthExceptionInvalidEmail>()),
      );
      // Must not have hit Firebase.
      verifyNever(mockAuth.sendPasswordResetEmail(email: anyNamed('email')));
    });

    test('throws AuthExceptionInvalidEmail for empty string', () async {
      expect(
        () => authService.sendPasswordResetEmail(''),
        throwsA(isA<AuthExceptionInvalidEmail>()),
      );
    });

    test('accepts a plus address', () async {
      await authService.sendPasswordResetEmail('scout+frc@gmail.com');

      verify(mockAuth.sendPasswordResetEmail(email: 'scout+frc@gmail.com'))
          .called(1);
    });

    // An error here would tell a stranger which emails have an account.
    test('treats user-not-found like success', () async {
      when(mockAuth.sendPasswordResetEmail(email: anyNamed('email')))
          .thenThrow(FirebaseAuthException(code: 'user-not-found'));

      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        completes,
      );
    });

    test('maps other Firebase errors to a plain message', () async {
      when(mockAuth.sendPasswordResetEmail(email: anyNamed('email')))
          .thenThrow(FirebaseAuthException(code: 'network-request-failed'));

      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        throwsA(
          isA<AuthException>().having(
            (e) => e.message,
            'message',
            'Network error. Please check your connection',
          ),
        ),
      );
    });

    test('maps too-many-requests to AuthExceptionTooManyAttempts', () async {
      when(mockAuth.sendPasswordResetEmail(email: anyNamed('email')))
          .thenThrow(FirebaseAuthException(code: 'too-many-requests'));

      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        throwsA(isA<AuthExceptionTooManyAttempts>()),
      );
    });

    test('wraps unknown errors as AuthExceptionNetworkError', () async {
      when(mockAuth.sendPasswordResetEmail(email: anyNamed('email')))
          .thenThrow(Exception('socket closed'));

      await expectLater(
        authService.sendPasswordResetEmail('test@example.com'),
        throwsA(isA<AuthExceptionNetworkError>()),
      );
    });
  });
}
