// ignore_for_file: subtype_of_sealed_class
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/rejected_writes.dart';

typedef _Json = Map<String, dynamic>;

/// fake_cloud_firestore never reports a cached read or a pending write. This
/// replays one match through the given (isFromCache, hasPendingWrites) steps.
class _ScriptedFirestore extends Fake implements FirebaseFirestore {
  _ScriptedFirestore(this.steps);
  final List<(bool, bool)> steps;

  @override
  CollectionReference<_Json> collection(String path) => _ScriptedQuery(steps);
}

class _ScriptedQuery implements CollectionReference<_Json> {
  _ScriptedQuery(this.steps);
  final List<(bool, bool)> steps;

  // where() and orderBy() return this same query.
  @override
  dynamic noSuchMethod(Invocation invocation) => this;

  @override
  Stream<QuerySnapshot<_Json>> snapshots({
    bool includeMetadataChanges = false,
    ListenSource source = ListenSource.defaultSource,
  }) => Stream.fromIterable([
    // No document changes after the first step, so Firestore sends the rest
    // only to a listener that asks for metadata changes.
    for (final step in includeMetadataChanges ? steps : steps.take(1))
      _ScriptedSnapshot(step),
  ]);
}

class _ScriptedSnapshot extends Fake
    implements QuerySnapshot<_Json>, QueryDocumentSnapshot<_Json> {
  _ScriptedSnapshot(this.step);
  final (bool, bool) step;

  @override
  List<QueryDocumentSnapshot<_Json>> get docs => [this];

  @override
  SnapshotMetadata get metadata => _ScriptedMetadata(step);

  @override
  String get id => 'm1';

  @override
  _Json data() => {};
}

class _ScriptedMetadata extends Fake implements SnapshotMetadata {
  _ScriptedMetadata(this.step);
  final (bool, bool) step;

  @override
  bool get isFromCache => step.$1;

  @override
  bool get hasPendingWrites => step.$2;
}

MatchReport buildMatch({
  required String id,
  int teamNumber = 4198,
  Map<String, dynamic>? gameData,
  String programType = 'FRC',
  String teamId = '',
  DateTime? createdAt,
}) {
  return MatchReport(
    id: id,
    matchId: 'qm1_$teamNumber',
    matchNumber: 1,
    teamNumber: teamNumber,
    alliance: 'Red',
    scouterName: 'scout',
    gameData: gameData ?? {'auto_fuel': 3},
    createdAt: createdAt ?? DateTime(2026, 7, 22),
    programType: programType,
    teamId: teamId,
  );
}

void main() {
  late FakeFirebaseFirestore fake;
  late FirestoreRepository repo;

  setUp(() {
    fake = FakeFirebaseFirestore();
    repo = FirestoreRepository(fake, teamId: 'teamA');
  });

  group('create and read', () {
    test('createMatch writes a readable match', () async {
      await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));

      final matches = await repo.getMatches('teamA_evt');

      expect(matches, hasLength(1));
      expect(matches.single.id, 'm1');
      expect(matches.single.teamNumber, 4198);
    });

    test("createMatch uses the repository's team, not the report's", () async {
      for (final reportTeam in ['', 'teamB']) {
        await repo.createMatch(
          'teamA_evt',
          buildMatch(id: 'm1', teamId: reportTeam),
        );

        final raw = await fake.collection('matches').doc('m1').get();
        expect(raw.data()!['teamId'], 'teamA', reason: '"$reportTeam"');
        expect(raw.data()!['eventId'], 'teamA_evt');
      }
    });

    test('createMatch stores the scouted values unchanged', () async {
      const reports = {
        'FRC': {
          'auto_fuel': 3,
          'auto_tower_l1': true,
          'teleop_fuel': 12,
          'died_at_seconds': 95,
          'defense_cause': null,
          'robot_died': true,
        },
        'FTC': {
          'leave': true,
          'hive_tips_auto': 2,
          'driver_quality': 4.5,
          'robot_died': false,
        },
      };
      for (final MapEntry(key: program, value: gameData) in reports.entries) {
        await repo.createMatch(
          'teamA_$program',
          buildMatch(id: program, programType: program, gameData: gameData),
        );

        final raw = await fake.collection('matches').doc(program).get();
        expect(raw.data()!['gameData'], gameData);
        expect(raw.data()!['programType'], program);
      }
    });

    test('updateMatch overwrites fields on the existing document', () async {
      await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));

      await repo.updateMatch(
        'teamA_evt',
        buildMatch(id: 'm1', gameData: {'auto_fuel': 9}),
      );

      final matches = await repo.getMatches('teamA_evt');
      expect(matches, hasLength(1));
      expect(matches.single.autoFuel, 9);
    });

    // An edit does not say if the report is in the trash. A new document from
    // an edit would be in no list, and the scout would think it was saved.
    test('an edit of a report that is deleted for good is refused', () async {
      final rejected = <RejectedWrite>[];
      repo = FirestoreRepository(
        fake,
        teamId: 'teamA',
        onWriteRejected: rejected.add,
      );
      await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));
      await repo.deleteMatch('teamA_evt', 'm1');

      await repo.updateMatch('teamA_evt', buildMatch(id: 'm1'));
      await pumpEventQueue();

      expect((await fake.collection('matches').get()).docs, isEmpty);
      expect(rejected.map((w) => w.message), [
        'Changes to Match 1 · Team 4198 were not saved',
      ]);
    });

    // The token of a new member can be out of date. The server then refuses
    // the report, and also an edit of it, because there is nothing to edit.
    test('a refused report and its edit are both saved by a retry', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(rejectedWritesProvider.notifier);
      repo = FirestoreRepository(
        fake,
        teamId: 'teamA',
        onWriteRejected: notifier.add,
        onMatchWrite: notifier.removeSuperseded,
      );
      final allowAll = fake.securityRules;
      fake.securityRules = FakeFirebaseFirestore(
        securityRules: '''
          service cloud.firestore {
            match /databases/{database}/documents {
              match /events/{id} { allow read, write; }
            }
          }''',
      ).securityRules;

      final match = buildMatch(id: 'm1');
      await repo.createMatch('teamA_evt', match);
      await repo.updateMatch('teamA_evt', match.copyWith(comments: 'edited'));
      await pumpEventQueue();
      expect(
        [for (final w in container.read(rejectedWritesProvider)) w.kind],
        [MatchWriteKind.create, MatchWriteKind.update],
      );

      fake.securityRules = allowAll;
      notifier.retryAll();
      await pumpEventQueue();

      expect(container.read(rejectedWritesProvider), isEmpty);
      final saved = await repo.getMatches('teamA_evt');
      expect(saved.single.comments, 'edited');
    });
  });

  group('trash lifecycle', () {
    test('trashMatch removes the match from the active list', () async {
      await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));

      await repo.trashMatch('teamA_evt', 'm1');

      expect(await repo.getMatches('teamA_evt'), isEmpty);
    });

    test('trashMatch moves the match into the trash list', () async {
      await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));

      await repo.trashMatch('teamA_evt', 'm1');

      final trashed = await repo.getDeletedMatches('teamA_evt');
      expect(trashed, hasLength(1));
      expect(trashed.single.id, 'm1');
    });

    test('restoreMatch returns the match to the active list', () async {
      await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));
      await repo.trashMatch('teamA_evt', 'm1');

      await repo.restoreMatch('teamA_evt', 'm1');

      expect(await repo.getMatches('teamA_evt'), hasLength(1));
      expect(await repo.getDeletedMatches('teamA_evt'), isEmpty);
    });

    test('deleteMatch removes the document entirely', () async {
      await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));
      await repo.trashMatch('teamA_evt', 'm1');

      await repo.deleteMatch('teamA_evt', 'm1');

      expect(await repo.getDeletedMatches('teamA_evt'), isEmpty);
      final raw = await fake.collection('matches').doc('m1').get();
      expect(raw.exists, isFalse);
    });
  });

  // Scope note: these cover READ-side isolation only, which is the part
  // FirestoreRepository enforces itself (via _matchesQuery's teamId filter).
  //
  // Write-side isolation is NOT tested here and cannot be: trashMatch,
  // restoreMatch, and deleteMatch address matches/{id} directly with no
  // ownership check, delegating enforcement entirely to Firestore rules.
  // FakeFirebaseFirestore does not evaluate rules, so a test asserting that
  // team B cannot trash team A's match would fail against correct code.
  // That guarantee is covered by test/firestore-rules/rules.test.js instead.
  group('team isolation (read side)', () {
    test(
      "every match query gives only the team's own matches of the event",
      () async {
        // An event id that both teams use, so only the team filter separates them.
        for (final team in ['teamA', 'teamB']) {
          final teamRepo = FirestoreRepository(fake, teamId: team);
          for (final event in ['shared_evt', 'other_evt']) {
            final id = '$team $event';
            await teamRepo.createMatch(event, buildMatch(id: id));
            await teamRepo.createMatch(event, buildMatch(id: '$id trash'));
            await teamRepo.trashMatch(event, '$id trash');
          }
        }
        const event = 'shared_evt';

        final results = {
          'getMatches': await repo.getMatches(event),
          'watchMatches': await repo.watchMatches(event).first,
          'getDeletedMatches': await repo.getDeletedMatches(event),
          'watchTrash': await repo.watchTrash(event).first,
        };

        expect(results.map((k, v) => MapEntry(k, [for (final m in v) m.id])), {
          'getMatches': ['teamA shared_evt'],
          'watchMatches': ['teamA shared_evt'],
          'getDeletedMatches': ['teamA shared_evt trash'],
          'watchTrash': ['teamA shared_evt trash'],
        });
      },
    );

    test(
      'getEvents only returns events belonging to the active team',
      () async {
        await repo.createMatch('teamA_evt', buildMatch(id: 'm1'));
        final repoB = FirestoreRepository(fake, teamId: 'teamB');
        await repoB.createMatch('teamB_evt', buildMatch(id: 'm2'));

        final eventsA = await repo.getEvents();

        expect(eventsA.map((e) => e.id), ['teamA_evt']);
      },
    );
  });

  test('the newest report comes first', () async {
    for (final day in [2, 3, 1]) {
      await repo.createMatch(
        'teamA_evt',
        buildMatch(id: 'day$day', createdAt: DateTime(2026, 7, day)),
      );
    }

    final matches = await repo.watchMatches('teamA_evt').first;

    expect(matches.map((m) => m.id), ['day3', 'day2', 'day1']);
  });

  test('a report with a wrong type does not hide the others', () async {
    for (final id in ['m1', 'm2']) {
      await repo.createMatch('teamA_evt', buildMatch(id: id));
    }
    await fake.collection('matches').doc('m1').update({
      'matchNumber': '12',
      'gameData': 'x',
    });

    final matches = await repo.watchMatches('teamA_evt').first;

    expect(
      {for (final match in matches) match.id: match.matchNumber},
      {'m1': 12, 'm2': 1},
    );
  });

  // The connection bar has no other source. If this stream says "synced" too
  // early, a scout closes the app before the report uploads.
  test('watchMatchesView follows the connection and each upload', () async {
    final offline = FirestoreRepository(
      _ScriptedFirestore([
        (true, true), // saved offline
        (false, true), // online again, still uploading
        (false, false), // uploaded
      ]),
      teamId: 'teamA',
    );

    final views = await offline.watchMatchesView('teamA_evt').toList();

    expect(
      [for (final v in views) (v.isFromCache, v.matches.single.isSynced)],
      [(true, false), (false, false), (false, true)],
    );
  });
}
