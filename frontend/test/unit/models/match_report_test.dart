import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/match_report.dart';

MatchReport _withGameData(Map<String, dynamic> gameData) => MatchReport(
  id: 'm1',
  matchId: 'qm1',
  matchNumber: 1,
  teamNumber: 254,
  alliance: 'Red',
  scouterName: 'Scouter',
  gameData: gameData,
  createdAt: DateTime(2026),
);

void main() {
  group('MatchReport', () {
    group('Firestore document', () {
      late DocumentReference<Map<String, dynamic>> doc;

      setUp(() {
        doc = FakeFirebaseFirestore()
            .collection('matches')
            .doc('teamA_2026casj_qm12_7461');
      });

      test('holds every field, and reads back the same', () async {
        const gameData = {
          'auto_fuel': 3,
          'auto_tower_l1': true,
          'died_at_seconds': null,
        };
        final report = MatchReport(
          id: 'teamA_2026casj_qm12_7461',
          matchId: 'teamA_2026casj_qm12',
          matchNumber: 12,
          teamNumber: 7461,
          alliance: 'Blue',
          scouterName: 'Zoë',
          gameData: gameData,
          comments: 'fast',
          createdAt: DateTime(2026, 3, 15, 14, 30),
          isDeleted: true,
          eventId: 'teamA_2026casj',
          teamId: 'teamA',
          programType: 'FTC',
          gameId: 'ftc-2026',
        );
        await doc.set(report.toFirestore());
        final stored = await doc.get();

        // The Cloud Functions read these names.
        expect(stored.data(), {
          'matchId': 'teamA_2026casj_qm12',
          'matchNumber': 12,
          'teamNumber': 7461,
          'alliance': 'Blue',
          'scouterName': 'Zoë',
          'gameData': gameData,
          'comments': 'fast',
          'createdAt': Timestamp.fromDate(DateTime(2026, 3, 15, 14, 30)),
          'isDeleted': true,
          'eventId': 'teamA_2026casj',
          'teamId': 'teamA',
          'programType': 'FTC',
          'gameId': 'ftc-2026',
        });
        final read = MatchReport.fromFirestore(stored);
        expect(read.id, report.id);
        expect(read.toFirestore(), report.toFirestore());
      });

      // One report that cannot be read stops the whole match list.
      test('with no fields still reads', () async {
        await doc.set({});

        final read = MatchReport.fromFirestore(await doc.get());

        expect(read.matchNumber, 0);
        expect(read.teamNumber, 0);
        expect(read.scouterName, '');
        expect(read.comments, '');
        expect(read.gameData, isEmpty);
        expect(read.robotDied, isFalse);
        expect(read.isDeleted, isFalse);
        expect(read.programType, 'FRC');
        expect(read.gameId, '');
        // The rules and the export see no new field on an old report.
        expect(read.toFirestore(), isNot(contains('gameId')));
      });

      // The app never writes a wrong type, but an edit in the Firebase console
      // can.
      test('with a wrong type in any field still reads', () async {
        final valid = _withGameData(const {}).toFirestore();
        for (final field in valid.keys) {
          for (final odd in <Object>[
            'x',
            3.5,
            double.nan,
            true,
            [1],
            {'a': 1},
          ]) {
            await doc.set({...valid, field: odd});
            final read = MatchReport.fromFirestore(await doc.get());

            if (field != 'teamNumber') expect(read.teamNumber, 254);
            if (field != 'scouterName') expect(read.scouterName, 'Scouter');
          }
        }
      });

      test('keeps a value that is only stored as another type', () async {
        await doc.set({
          'matchNumber': '12',
          'teamNumber': 254.0,
          'scouterName': 971,
          'createdAt': '2026-03-15T14:30:00',
        });
        final read = MatchReport.fromFirestore(await doc.get());

        expect(read.matchNumber, 12);
        expect(read.teamNumber, 254);
        expect(read.scouterName, '971');
        expect(read.createdAt, DateTime(2026, 3, 15, 14, 30));
      });
    });

    test('a game value with a wrong type gives its value or the default', () {
      for (final (stored, count, flag) in <(Object, num, bool)>[
        (3.0, 3, false),
        ('12', 12, false),
        ('true', 0, true),
        ('x', 0, false),
        (double.infinity, 0, false),
        ([1], 0, false),
      ]) {
        final report = _withGameData({
          for (final key in [
            'robot_died',
            'died_at_seconds',
            'died_reason',
            'defense_cause',
          ])
            key: stored,
        });

        expect(report.robotDied, flag, reason: '$stored');
        expect(report.diedAtSeconds ?? 0, count, reason: '$stored');
        expect(report.diedReason, stored is List ? '' : '$stored');
        expect(report.defenseCause, stored is List ? isNull : '$stored');
      }
    });

    test(
      'diedAtSeconds and diedReason default when absent, read back when present',
      () {
        final withoutDeath = MatchReport(
          id: 'm1',
          matchId: 'qm1',
          matchNumber: 1,
          teamNumber: 1,
          alliance: 'Red',
          scouterName: 'Scouter',
          gameData: const {},
          createdAt: DateTime.now(),
        );
        expect(withoutDeath.diedAtSeconds, isNull);
        expect(withoutDeath.diedReason, '');

        final withDeath = MatchReport(
          id: 'm2',
          matchId: 'qm2',
          matchNumber: 2,
          teamNumber: 2,
          alliance: 'Blue',
          scouterName: 'Scouter',
          gameData: const {'died_at_seconds': 42, 'died_reason': 'tipped over'},
          createdAt: DateTime.now(),
        );
        expect(withDeath.diedAtSeconds, 42);
        expect(withDeath.diedReason, 'tipped over');
      },
    );

    test(
      'diedAtSeconds reads back correctly when Firestore returns a double',
      () {
        final fromDouble = MatchReport(
          id: 'm5',
          matchId: 'qm5',
          matchNumber: 5,
          teamNumber: 5,
          alliance: 'Red',
          scouterName: 'Scouter',
          gameData: const {'died_at_seconds': 65.0},
          createdAt: DateTime.now(),
        );
        expect(fromDouble.diedAtSeconds, 65);
      },
    );

    group('isFtc', () {
      MatchReport build(
        Map<String, dynamic> gameData, {
        String programType = 'FRC',
      }) => MatchReport(
        id: 'b1',
        matchId: 'qm1',
        matchNumber: 1,
        teamNumber: 12345,
        alliance: 'Red',
        scouterName: 'Scouter',
        gameData: gameData,
        createdAt: DateTime(2026, 11, 1),
        programType: programType,
      );

      test('isFtc is true for a hive_tips_auto map', () {
        expect(build({'hive_tips_auto': 1}).isFtc, isTrue);
      });

      test('isFtc is true for a legacy DECODE artifacts_auto map', () {
        expect(build({'artifacts_auto': 1}).isFtc, isTrue);
      });

      test('isFtc is true for programType FTC with no FTC keys', () {
        expect(build({}, programType: 'FTC').isFtc, isTrue);
      });

      test('isFtc is false for an FRC map', () {
        expect(build({'auto_fuel': 3}).isFtc, isFalse);
      });
    });
  });
}
