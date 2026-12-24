import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/sync_version.dart';
import 'package:frontend/data/repositories/team_repository.dart';

/// Records each call as (callable name, parameters), then answers with
/// [answer] or throws [error].
class _FakeFunctions extends Fake implements FirebaseFunctions {
  final calls = <(String, dynamic)>[];
  HttpsCallableOptions? options;
  Map<String, dynamic> answer = {'success': true};
  Exception? error;

  @override
  HttpsCallable httpsCallable(String name, {HttpsCallableOptions? options}) {
    this.options = options;
    return _FakeCallable(this, name);
  }
}

class _FakeCallable extends Fake implements HttpsCallable {
  _FakeCallable(this.functions, this.name);

  final _FakeFunctions functions;
  final String name;

  @override
  Future<HttpsCallableResult<T>> call<T>([dynamic parameters]) async {
    functions.calls.add((name, parameters));
    if (functions.error != null) throw functions.error!;
    return _FakeResult<T>(functions.answer as T);
  }
}

class _FakeResult<T> extends Fake implements HttpsCallableResult<T> {
  _FakeResult(this.data);

  @override
  final T data;
}

// ignore: subtype_of_sealed_class
class _Teams extends Fake implements CollectionReference<Map<String, dynamic>> {
  _Teams(this.real, this.unreadable);

  final CollectionReference<Map<String, dynamic>> real;
  final Set<String> unreadable;

  @override
  DocumentReference<Map<String, dynamic>> doc([String? path]) =>
      unreadable.contains(path) ? _Unreadable() : real.doc(path);
}

// ignore: subtype_of_sealed_class
class _Unreadable extends Fake
    implements DocumentReference<Map<String, dynamic>> {
  @override
  Future<DocumentSnapshot<Map<String, dynamic>>> get([GetOptions? options]) =>
      Future.error(
        FirebaseException(plugin: 'cloud_firestore', code: 'unavailable'),
      );
}

/// FakeFirebaseFirestore has no waitForPendingWrites.
class _FakeFirestore extends FakeFirebaseFirestore {
  Future<void> uploads = Future.value();

  /// Ids of teams that a read cannot get.
  final unreadable = <String>{};

  @override
  CollectionReference<Map<String, dynamic>> collection(String path) =>
      path == 'teams' && unreadable.isNotEmpty
      ? _Teams(super.collection(path), unreadable)
      : super.collection(path);

  @override
  Future<void> waitForPendingWrites() => uploads;
}

void main() {
  late _FakeFunctions functions;
  late _FakeFirestore firestore;
  late TeamRepository repo;

  setUp(() {
    functions = _FakeFunctions();
    firestore = _FakeFirestore();
    repo = TeamRepository(firestore: firestore, functions: functions);
  });

  /// What `create_team` and `join_team` return.
  Map<String, dynamic> teamAnswer({
    String createdBy = 'alice',
    String ownerId = 'alice',
  }) => {
    'teamId': 'teamA',
    'name': '254',
    'inviteCode': 'ABCD2345',
    'createdBy': createdBy,
    'ownerId': ownerId,
    'isMasterTeam': false,
    'memberCount': 5,
  };

  void refuse(String code, String message) => functions.error =
      FirebaseFunctionsException(code: code, message: message);

  Matcher throwsMessage(String message) => throwsA(
    isA<AuthException>().having((e) => e.message, 'message', message),
  );

  // The names and the keys here must match the callables in functions/main.py.
  group('server functions', () {
    test('createTeam', () async {
      functions.answer = teamAnswer();
      final team = await repo.createTeam(name: '254', createdBy: 'alice');

      expect(functions.calls.single.$1, 'create_team');
      expect(functions.calls.single.$2, {
        'name': '254',
        'isMasterTeam': false,
        'syncVersion': syncVersion,
      });
      expect(team.id, 'teamA');
      expect(team.name, '254');
      expect(team.inviteCode, 'ABCD2345');
    });

    test('joinTeamByCode', () async {
      functions.answer = teamAnswer(createdBy: 'alice', ownerId: 'sam');
      final team = await repo.joinTeamByCode(
        inviteCode: 'ABCD2345',
        userId: 'kim',
      );

      expect(functions.calls.single.$1, 'join_team');
      expect(functions.calls.single.$2, {
        'inviteCode': 'ABCD2345',
        'syncVersion': syncVersion,
      });
      expect(team!.id, 'teamA');
      expect(team.ownerId, 'sam');
      expect(team.memberCount, 5);
    });

    test('leaveTeam', () async {
      await repo.leaveTeam(teamId: 'teamA', userId: 'kim');

      expect(functions.calls.single.$1, 'leave_team');
      expect(functions.calls.single.$2, {'teamId': 'teamA'});
    });

    test('waitForUploads ends when every saved report has arrived', () async {
      final uploads = Completer<void>();
      firestore.uploads = uploads.future;
      var done = false;
      unawaited(repo.waitForUploads().then((_) => done = true));
      await pumpEventQueue();
      expect(done, isFalse);

      uploads.complete();
      await pumpEventQueue();
      expect(done, isTrue);
    });

    // testWidgets has a fake clock.
    testWidgets('waitForUploads fails if the reports cannot arrive', (
      tester,
    ) async {
      firestore.uploads = Completer<void>().future;
      final refused = expectLater(
        repo.waitForUploads(),
        throwsMessage(
          'Some reports are still waiting to upload. Connect to the internet, '
          'wait for the upload, then leave the team.',
        ),
      );
      await tester.pump(const Duration(seconds: 10));
      await refused;
    });

    // A big team takes longer than the 60 second default.
    test('deleteTeam waits 9 minutes', () async {
      await repo.deleteTeam(teamId: 'teamA', typedNumber: '254');

      expect(functions.calls.single.$1, 'delete_team');
      expect(functions.calls.single.$2, {'teamId': 'teamA', 'name': '254'});
      expect(functions.options?.timeout, const Duration(minutes: 9));
    });

    test('regenerateInviteCode', () async {
      functions.answer = {'inviteCode': 'NEWCODE2'};
      final code = await repo.regenerateInviteCode(
        teamId: 'teamA',
        requestingUserId: 'alice',
      );

      expect(functions.calls.single.$1, 'regenerate_invite_code');
      expect(functions.calls.single.$2, {'teamId': 'teamA'});
      expect(code, 'NEWCODE2');
    });

    // The server takes the id out of a link, so the stored id is not the text
    // that the admin typed.
    test('setTeamSheet', () async {
      functions.answer = {'success': true, 'googleSheetId': 'abc123'};
      const link = 'https://docs.google.com/spreadsheets/d/abc123/edit';
      final stored = await repo.setTeamSheet(teamId: 'teamA', sheetId: link);

      expect(functions.calls.single.$1, 'set_team_sheet');
      expect(functions.calls.single.$2, {'teamId': 'teamA', 'sheetId': link});
      expect(stored, 'abc123');
    });

    // A full event takes longer than the 60 second default. The client then
    // reported a failure while the server was still exporting.
    test('backfillEventToSheets waits 9 minutes', () async {
      functions.answer = {
        'success': true,
        'eventId': 'teamA_2026casj',
        'syncedCount': 3,
        'failedCount': 1,
        'removedCount': 0,
      };
      final result = await repo.backfillEventToSheets(
        eventId: 'teamA_2026casj',
      );

      expect(functions.calls.single.$1, 'backfill_event_to_sheets');
      expect(functions.calls.single.$2, {'eventId': 'teamA_2026casj'});
      expect(functions.options?.timeout, const Duration(minutes: 9));
      expect(result['syncedCount'], 3);
      expect(result['failedCount'], 1);
    });

    test('listMembers', () async {
      functions.answer = {
        'members': [
          {
            'userId': 'alice',
            'role': 'admin',
            'displayName': 'Alice',
            'email': 'a@x.org',
          },
          // A deleted account.
          {'userId': 'kim', 'role': 'member', 'displayName': '', 'email': ''},
        ],
      };
      final members = await repo.listMembers('teamA');

      expect(functions.calls.single.$1, 'list_team_members');
      expect(functions.calls.single.$2, {'teamId': 'teamA'});
      expect(members.map((m) => (m.userId, m.isAdmin, m.label)), [
        ('alice', true, 'Alice'),
        ('kim', false, 'deleted account'),
      ]);
      expect(members.first.email, 'a@x.org');
    });

    test('each member action calls its own server function', () async {
      await repo.setMemberRole(teamId: 'teamA', userId: 'sam', role: 'admin');
      await repo.transferOwnership(teamId: 'teamA', userId: 'sam');
      await repo.removeMember(teamId: 'teamA', userId: 'kim');

      expect(functions.calls.map((c) => c.$1), [
        'set_team_member_role',
        'transfer_team_ownership',
        'remove_team_member',
      ]);
      expect(functions.calls.map((c) => c.$2), [
        {'teamId': 'teamA', 'userId': 'sam', 'role': 'admin'},
        {'teamId': 'teamA', 'userId': 'sam'},
        {'teamId': 'teamA', 'userId': 'kim'},
      ]);
    });

    // The server owns these documents. A client write is either refused by the
    // rules, or it is a way into somebody else's team.
    test('no team change writes to Firestore from the app', () async {
      await firestore.doc('teams/teamA').set({
        'inviteCode': 'OLDCODE1',
        'createdBy': 'alice',
      });
      await firestore.doc('teamSettings/teamA').set({'googleSheetId': 'old'});
      await firestore.doc('users/alice').set({
        'teamMemberships': {'teamA': 'admin'},
      });
      final before = firestore.dump();

      functions.answer = {...teamAnswer(), 'googleSheetId': 'abc123'};
      await repo.createTeam(name: '254', createdBy: 'alice');
      await repo.joinTeamByCode(inviteCode: 'ABCD2345', userId: 'alice');
      await repo.regenerateInviteCode(
        teamId: 'teamA',
        requestingUserId: 'alice',
      );
      await repo.setTeamSheet(teamId: 'teamA', sheetId: 'abc123');
      await repo.setMemberRole(teamId: 'teamA', userId: 'sam', role: 'admin');
      await repo.transferOwnership(teamId: 'teamA', userId: 'sam');
      await repo.removeMember(teamId: 'teamA', userId: 'kim');
      await repo.leaveTeam(teamId: 'teamA', userId: 'alice');
      await repo.deleteTeam(teamId: 'teamA', typedNumber: '254');

      expect(functions.calls, hasLength(9));
      expect(firestore.dump(), before);
    });
  });

  // The codes and the messages are the ones that functions/main.py sends.
  group('a refusal', () {
    test('from join names the problem with the code', () async {
      Future<void> join() =>
          repo.joinTeamByCode(inviteCode: 'ABCD2345', userId: 'kim');

      refuse('not-found', 'Invalid invite code');
      await expectLater(join(), throwsA(isA<AuthExceptionInvalidInviteCode>()));
      refuse('already-exists', 'Already a member of this team');
      await expectLater(join(), throwsA(isA<AuthExceptionAlreadyInTeam>()));
    });

    const tooOld =
        'This version of SushiScout is too old. Install the latest version, '
        'then try again.';
    const tooMany =
        'You are in too many teams. Ask an admin of one to remove you, then '
        'try again.';
    for (final (code, message) in [
      ('unimplemented', tooOld),
      ('resource-exhausted', tooMany),
    ]) {
      test('$code from create or join keeps the server message', () async {
        refuse(code, message);

        await expectLater(
          repo.createTeam(name: '254', createdBy: 'alice'),
          throwsMessage(message),
        );
        await expectLater(
          repo.joinTeamByCode(inviteCode: 'ABCD2345', userId: 'alice'),
          throwsMessage(message),
        );
      });
    }

    test('from regenerate says that only an admin can do it', () async {
      refuse('permission-denied', 'Only a team admin can do that');
      await expectLater(
        repo.regenerateInviteCode(teamId: 'teamA', requestingUserId: 'kim'),
        throwsMessage('Only a team admin can regenerate the invite code'),
      );
    });

    test('from leave tells the owner to transfer the team first', () async {
      refuse('failed-precondition', 'Transfer the team first');
      await expectLater(
        repo.leaveTeam(teamId: 'teamA', userId: 'alice'),
        throwsA(isA<AuthExceptionCannotLeaveTeam>()),
      );
    });

    // Two of these codes have another meaning for create, join, and leave.
    test('from a member action keeps the server message', () async {
      final actions = <Future<void> Function()>[
        () => repo.listMembers('teamA'),
        () => repo.removeMember(teamId: 'teamA', userId: 'sam'),
        () => repo.setMemberRole(teamId: 'teamA', userId: 'sam', role: 'admin'),
        () => repo.transferOwnership(teamId: 'teamA', userId: 'sam'),
        () => repo.deleteTeam(teamId: 'teamA', typedNumber: '254'),
      ];
      for (final (code, message) in [
        ('not-found', 'That person is not in this team'),
        (
          'failed-precondition',
          "That account was deleted, so it can't own the team",
        ),
      ]) {
        refuse(code, message);
        for (final action in actions) {
          await expectLater(action(), throwsMessage(message));
        }
      }
    });

    // The message holds the address that the admin must share the sheet with.
    test('from set_team_sheet reaches the caller unchanged', () async {
      for (final (code, message) in [
        ('failed-precondition', "Can't open that sheet. Share it as Editor"),
        ('already-exists', 'Another team already uses that sheet.'),
      ]) {
        refuse(code, message);
        await expectLater(
          repo.setTeamSheet(teamId: 'teamA', sheetId: 'abc123'),
          throwsA(same(functions.error)),
        );
      }
    });
  });

  group('reads', () {
    test('a team from before the owner role belongs to its creator', () async {
      final teams = firestore.collection('teams');
      await teams.doc('old').set({'name': '254', 'createdBy': 'alice'});
      await teams.doc('new').set({
        'name': '254',
        'createdBy': 'alice',
        'ownerId': 'sam',
      });

      expect((await repo.getTeam('old'))!.ownerId, 'alice');
      expect((await repo.getTeam('new'))!.ownerId, 'sam');
      expect(await repo.getTeam('missing'), isNull);
    });

    test('getUserTeams lists only the teams of that person', () async {
      for (final id in ['teamA', 'teamB', 'teamC']) {
        await firestore.doc('teams/$id').set({'name': id});
      }
      await firestore.doc('users/alice').set({
        'teamMemberships': {
          'teamA': 'admin',
          'teamC': 'member',
          'gone': 'admin',
        },
      });
      await firestore.doc('users/new').set({'email': 'new@x.org'});

      final teams = await repo.getUserTeams('alice');
      expect(teams.map((t) => t.id), ['teamA', 'teamC']);
      expect(await repo.getUserTeams('new'), isEmpty);
      expect(await repo.getUserTeams('nobody'), isEmpty);
    });

    // Offline, a team that was never open on this device is not in the cache.
    // One such team once hid the whole list, and nobody could switch.
    test('getUserTeams skips a team that it cannot read', () async {
      await firestore.doc('teams/teamA').set({'name': '254'});
      await firestore.doc('users/alice').set({
        'teamMemberships': {'teamA': 'admin', 'teamB': 'member'},
      });
      firestore.unreadable.add('teamB');
      final teams = await repo.getUserTeams('alice');
      expect(teams.map((t) => t.id), ['teamA']);

      // With no team at all, an empty list would look like "no teams".
      firestore.unreadable.add('teamA');
      await expectLater(
        repo.getUserTeams('alice'),
        throwsA(isA<FirebaseException>()),
      );
    });

    test('getTeamSettings reads the sheet of that team only', () async {
      await firestore.doc('teamSettings/teamA').set({'googleSheetId': 'aaa'});
      await firestore.doc('teamSettings/teamB').set({'googleSheetId': 'bbb'});

      expect((await repo.getTeamSettings('teamB'))!.googleSheetId, 'bbb');
      expect(await repo.getTeamSettings('teamC'), isNull);
    });
  });
}
