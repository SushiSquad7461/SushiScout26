import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/team.dart';

Team _team({
  String id = 't1',
  String name = 'Sushi Squad',
  String inviteCode = 'ABC123',
  bool isMasterTeam = false,
  int memberCount = 1,
}) {
  return Team(
    id: id,
    name: name,
    inviteCode: inviteCode,
    createdBy: 'user-1',
    createdAt: DateTime(2026, 1, 1),
    isMasterTeam: isMasterTeam,
    memberCount: memberCount,
  );
}

void main() {
  group('Team.copyWith', () {
    test('overrides name while preserving other fields', () {
      final t = _team(name: 'Original');
      final updated = t.copyWith(name: 'Updated');
      expect(updated.name, 'Updated');
      expect(updated.id, t.id);
      expect(updated.inviteCode, t.inviteCode);
      expect(updated.createdBy, t.createdBy);
      expect(updated.createdAt, t.createdAt);
    });

    test('overrides memberCount independently', () {
      final t = _team(memberCount: 1);
      expect(t.copyWith(memberCount: 5).memberCount, 5);
    });

    test('overrides isMasterTeam', () {
      final t = _team(isMasterTeam: false);
      expect(t.copyWith(isMasterTeam: true).isMasterTeam, isTrue);
    });

    test('returns equal-field copy when no overrides are passed', () {
      final t = _team();
      final copy = t.copyWith();
      expect(copy.id, t.id);
      expect(copy.name, t.name);
      expect(copy.inviteCode, t.inviteCode);
      expect(copy.createdBy, t.createdBy);
      expect(copy.createdAt, t.createdAt);
      expect(copy.isMasterTeam, t.isMasterTeam);
      expect(copy.memberCount, t.memberCount);
    });
  });

  group('Team.toFirestore', () {
    test('writes expected keys', () {
      final t = _team(name: 'Sushi', isMasterTeam: true, memberCount: 7);
      final firestore = t.toFirestore();
      expect(firestore['name'], 'Sushi');
      expect(firestore['inviteCode'], 'ABC123');
      expect(firestore['createdBy'], 'user-1');
      expect(firestore['isMasterTeam'], isTrue);
      expect(firestore['memberCount'], 7);
      expect(firestore.containsKey('createdAt'), isTrue);
      expect(firestore.containsKey('updatedAt'), isTrue);
    });

    test('does not include id field (id is the doc reference)', () {
      final firestore = _team().toFirestore();
      expect(firestore.containsKey('id'), isFalse);
    });
  });

  group('Team.fromFirestore', () {
    Future<Team> read(Map<String, dynamic> data) async {
      final doc = FakeFirebaseFirestore().collection('teams').doc('t1');
      await doc.set(data);
      return Team.fromFirestore(await doc.get());
    }

    test('reads every field', () async {
      final t = await read({
        'name': 'Sushi Squad',
        'inviteCode': 'ABC123',
        'createdBy': 'alice',
        'ownerId': 'sam',
        'createdAt': Timestamp.fromDate(DateTime(2026, 1, 1)),
        'isMasterTeam': true,
        'memberCount': 7,
        'updatedAt': Timestamp.fromDate(DateTime(2026, 2, 1)),
      });

      expect(t.id, 't1');
      expect(t.name, 'Sushi Squad');
      expect(t.inviteCode, 'ABC123');
      expect(t.createdBy, 'alice');
      expect(t.ownerId, 'sam');
      expect(t.createdAt, DateTime(2026, 1, 1));
      expect(t.isMasterTeam, isTrue);
      expect(t.memberCount, 7);
      expect(t.updatedAt, DateTime(2026, 2, 1));
    });

    test('reads a document with no fields', () async {
      final t = await read({});

      expect(t.name, '');
      expect(t.inviteCode, '');
      expect(t.ownerId, '');
      expect(t.isMasterTeam, isFalse);
      expect(t.memberCount, 0);
    });
  });

  group('TeamSettings.fromFirestore', () {
    Future<TeamSettings> read(Map<String, dynamic> data) async {
      final doc = FakeFirebaseFirestore().collection('teamSettings').doc('t1');
      await doc.set(data);
      return TeamSettings.fromFirestore(await doc.get());
    }

    test('reads the connected sheet', () async {
      final settings = await read({'googleSheetId': 'sheet-1'});

      expect(settings.teamId, 't1');
      expect(settings.googleSheetId, 'sheet-1');
    });

    // set_team_sheet creates the document with only a few fields.
    test('reads a document with no fields as no sheet', () async {
      expect((await read({})).googleSheetId, isNull);
    });
  });

  // An admin picks a person to promote or remove by this label.
  test('TeamMember.label always names the person as well as it can', () {
    String label(Map<String, dynamic> extra) =>
        TeamMember.fromMap({'userId': 'kim', 'role': 'member', ...extra}).label;

    expect(label({'displayName': 'Kim', 'email': 'kim@x.org'}), 'Kim');
    expect(label({'displayName': '', 'email': 'kim@x.org'}), 'kim@x.org');
    expect(label({'displayName': null, 'email': null}), 'deleted account');
  });
}
