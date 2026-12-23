import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/user_profile.dart';

void main() {
  group('UserProfile.fromFirestore', () {
    Future<UserProfile> read(Map<String, dynamic> data) async {
      final doc = FakeFirebaseFirestore().collection('users').doc('user-1');
      await doc.set(data);
      return UserProfile.fromFirestore(await doc.get());
    }

    test('reads every field', () async {
      final p = await read({
        'email': 'a@b.com',
        'displayName': 'Alice',
        'photoURL': 'https://example.org/a.png',
        'currentTeamId': 't1',
        'teamMemberships': {'t1': 'admin', 't2': 'member'},
        'createdAt': Timestamp.fromDate(DateTime(2026, 1, 1)),
        'lastLoginAt': Timestamp.fromDate(DateTime(2026, 2, 1)),
      });

      expect(p.id, 'user-1');
      expect(p.email, 'a@b.com');
      expect(p.displayName, 'Alice');
      expect(p.photoUrl, 'https://example.org/a.png');
      expect(p.currentTeamId, 't1');
      expect(p.teamMemberships, {'t1': 'admin', 't2': 'member'});
      expect(p.createdAt, DateTime(2026, 1, 1));
      expect(p.lastLoginAt, DateTime(2026, 2, 1));
    });

    // A person who signs in for the first time has no team yet. An error here
    // keeps them out of the app.
    test('reads a document with no fields as a person with no team', () async {
      final p = await read({});

      expect(p.currentTeamId, isNull);
      expect(p.teamMemberships, isEmpty);
      expect(p.email, '');
    });
  });

}
