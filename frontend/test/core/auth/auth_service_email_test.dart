import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';

import 'auth_service_email_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<FirebaseAuth>(),
  MockSpec<UserCredential>(),
  MockSpec<User>(),
  MockSpec<FirebaseFirestore>(),
  MockSpec<DocumentSnapshot<Map<String, dynamic>>>(),
  MockSpec<DocumentReference<Map<String, dynamic>>>(),
  MockSpec<CollectionReference<Map<String, dynamic>>>(),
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

  group('AuthService.signInWithEmailAndPassword', () {
    // Sign-in only checks that a password is there. Firebase decides if it is
    // right, and its reset page accepts any 6 characters.
    test('rejects an empty password without calling Firebase', () async {
      await expectLater(
        authService.signInWithEmailAndPassword(
          email: 'test@example.com',
          password: '',
        ),
        throwsA(
          isA<AuthException>().having(
            (e) => e.message,
            'message',
            'Please enter your password',
          ),
        ),
      );
      verifyNever(mockAuth.signInWithEmailAndPassword(
        email: anyNamed('email'),
        password: anyNamed('password'),
      ));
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
        when(mockAuth.signInWithEmailAndPassword(
          email: anyNamed('email'),
          password: anyNamed('password'),
        )).thenThrow(FirebaseAuthException(code: 'wrong-password'));

        await expectLater(
          authService.signInWithEmailAndPassword(
            email: email,
            password: password,
          ),
          throwsA(isA<AuthExceptionWrongPassword>()),
        );
        verify(mockAuth.signInWithEmailAndPassword(
          email: email,
          password: password,
        )).called(1);
      });
    }

    test('calls FirebaseAuth.signInWithEmailAndPassword', () async {
      final mockCredential = MockUserCredential();
      final mockUser = MockUser();
      final mockDocSnapshot = MockDocumentSnapshot();
      final mockDocRef = MockDocumentReference();
      final mockCollectionRef = MockCollectionReference();

      when(mockCredential.user).thenReturn(mockUser);
      when(mockUser.uid).thenReturn('test-uid');
      when(mockUser.email).thenReturn('test@example.com');
      when(mockFirestore.collection(any)).thenReturn(mockCollectionRef);
      when(mockCollectionRef.doc(any)).thenReturn(mockDocRef);
      when(mockDocRef.get()).thenAnswer((_) async => mockDocSnapshot);
      when(mockDocSnapshot.exists).thenReturn(true);

      when(mockAuth.signInWithEmailAndPassword(
        email: anyNamed('email'),
        password: anyNamed('password'),
      )).thenAnswer((_) async => mockCredential);

      await authService.signInWithEmailAndPassword(
        email: 'test@example.com',
        password: 'ValidPass1',
      );

      verify(mockAuth.signInWithEmailAndPassword(
        email: 'test@example.com',
        password: 'ValidPass1',
      )).called(1);
    });
  });
}
