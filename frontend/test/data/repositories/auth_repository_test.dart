import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:frontend/data/repositories/auth_repository.dart';

class _User extends Fake implements User {
  @override
  String get uid => 'alice';
}

class _Credential extends Fake implements UserCredential {
  @override
  User? get user => _User();
}

/// The real service, with a session that needs no Firebase.
class _Service extends AuthService {
  _Service(FakeFirebaseFirestore firestore, {this.signedIn = true})
    : super(auth: _NoAuth(), firestore: firestore);

  final bool signedIn;

  @override
  User? get currentUser => signedIn ? _User() : null;

  @override
  Future<UserCredential> signInWithGoogle() async => _Credential();
}

class _NoAuth extends Fake implements FirebaseAuth {}

void main() {
  late FakeFirebaseFirestore firestore;

  setUp(() => firestore = FakeFirebaseFirestore());

  AuthRepository repository({bool signedIn = true}) => AuthRepository(
    authService: _Service(firestore, signedIn: signedIn),
    firestore: firestore,
  );

  Future<Map<String, dynamic>?> userDocument() async =>
      (await firestore.doc('users/alice').get()).data();

  group('updateCurrentTeamId', () {
    // The rules refuse a write that changes teamMemberships.
    test('changes the active team and nothing else', () async {
      await firestore.doc('users/alice').set({
        'email': 'alice@x.org',
        'currentTeamId': 'teamA',
        'teamMemberships': {'teamA': 'admin', 'teamB': 'member'},
      });

      await repository().updateCurrentTeamId('teamB');

      expect(await userDocument(), {
        'email': 'alice@x.org',
        'currentTeamId': 'teamB',
        'teamMemberships': {'teamA': 'admin', 'teamB': 'member'},
      });
    });

    test('works for an old account with no user document', () async {
      await repository().updateCurrentTeamId('teamB');
      expect(await userDocument(), {'currentTeamId': 'teamB'});
    });

    test('writes nothing when nobody is signed in', () async {
      await repository(signedIn: false).updateCurrentTeamId('teamB');
      expect((await firestore.collection('users').get()).docs, isEmpty);
    });
  });

  group('getCurrentUserProfile', () {
    test('reads the signed-in person', () async {
      await firestore.doc('users/alice').set({
        'email': 'alice@x.org',
        'teamMemberships': {'teamA': 'admin'},
      });
      await firestore.doc('users/bob').set({'email': 'bob@x.org'});

      final profile = (await repository().getCurrentUserProfile())!;
      expect(profile.id, 'alice');
      expect(profile.teamMemberships, {'teamA': 'admin'});
    });

    test('is null with no document or no session', () async {
      expect(await repository().getCurrentUserProfile(), isNull);
      await firestore.doc('users/alice').set({'email': 'alice@x.org'});
      expect(await repository(signedIn: false).getCurrentUserProfile(), isNull);
    });
  });

  group('signInWithGoogle', () {
    test('returns the profile of the person', () async {
      await firestore.doc('users/alice').set({'email': 'alice@x.org'});
      expect((await repository().signInWithGoogle()).id, 'alice');
    });

    test('throws if the person has no document', () async {
      await expectLater(
        repository().signInWithGoogle(),
        throwsA(isA<AuthExceptionUserNotFound>()),
      );
    });
  });
}
