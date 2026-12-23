import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/match_report.dart';

/// Every number, yes/no value and text that a form stores in gameData.
const _countKeys = [
  'auto_fuel',
  'teleop_fuel',
  'teleop_tower_level',
  'defense_rating',
  'driver_skill',
  'drivetrain_speed',
  'intake_speed',
  'shooter_speed',
  'hive_tips_auto',
  'hive_tips_teleop',
  'driver_quality',
];
List<num> _counts(MatchReport r) => [
  r.autoFuel,
  r.teleopFuel,
  r.teleopTowerLevel,
  r.defenseRating,
  r.driverSkill,
  r.drivetrainSpeed,
  r.intakeSpeed,
  r.shooterSpeed,
  r.hiveTipsAuto,
  r.hiveTipsTeleop,
  r.driverQuality,
];

const _flagKeys = [
  'robot_died',
  'auto_tower_l1',
  'trench_traverse',
  'bump_traverse',
  'shooting_range_close',
  'shooting_range_mid',
  'shooting_range_far',
  'leave',
  'flower_score',
  'flower_descore',
  'pollen_shooter',
  'nectar_shooter',
  'park',
];
List<bool> _flags(MatchReport r) => [
  r.robotDied,
  r.autoTowerL1,
  r.trenchTraverse,
  r.bumpTraverse,
  r.shootingRangeClose,
  r.shootingRangeMid,
  r.shootingRangeFar,
  r.leave,
  r.flowerScore,
  r.flowerDescore,
  r.pollenShooter,
  r.nectarShooter,
  r.park,
];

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
            ..._countKeys,
            ..._flagKeys,
            'died_at_seconds',
            'died_reason',
            'defense_cause',
          ])
            key: stored,
        });

        expect(_counts(report), everyElement(count), reason: '$stored');
        expect(_flags(report), everyElement(flag), reason: '$stored');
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

    test(
      'subsystem speed and defense-cause getters default when absent, read back when present',
      () {
        final defaults = MatchReport(
          id: 'm3',
          matchId: 'qm3',
          matchNumber: 3,
          teamNumber: 3,
          alliance: 'Red',
          scouterName: 'Scouter',
          gameData: const {},
          createdAt: DateTime.now(),
        );
        expect(defaults.drivetrainSpeed, 0);
        expect(defaults.intakeSpeed, 0);
        expect(defaults.shooterSpeed, 0);
        expect(defaults.defenseCause, isNull);

        final populated = MatchReport(
          id: 'm4',
          matchId: 'qm4',
          matchNumber: 4,
          teamNumber: 4,
          alliance: 'Blue',
          scouterName: 'Scouter',
          gameData: const {
            'drivetrain_speed': 4,
            'intake_speed': 3,
            'shooter_speed': 5,
            'defense_cause': 'strategic',
          },
          createdAt: DateTime.now(),
        );
        expect(populated.drivetrainSpeed, 4);
        expect(populated.intakeSpeed, 3);
        expect(populated.shooterSpeed, 5);
        expect(populated.defenseCause, 'strategic');
      },
    );

    group('JSON serialization', () {
      test('should serialize to JSON correctly', () {
        final report = MatchReport(
          id: 'json123',
          matchId: 'qm12',
          matchNumber: 12,
          teamNumber: 12,
          alliance: 'Red',
          scouterName: 'Scouter',
          gameData: {'fuel': 10},
          createdAt: DateTime(2026, 3, 15, 16, 0),
          isSynced: true,
          isDeleted: false,
        );

        final json = report.toJson();

        expect(json['id'], 'json123');
        expect(json['matchId'], 'qm12');
        expect(json['matchNumber'], 12);
        expect(json['gameData'], {'fuel': 10});
        expect(json['createdAt'], report.createdAt.toIso8601String());
        expect(json['isSynced'], true);
      });

      test('should deserialize from JSON correctly', () {
        final json = {
          'id': 'json456',
          'matchId': 'qm13',
          'matchNumber': 13,
          'teamNumber': 13,
          'alliance': 'Blue',
          'scouterName': 'Scouter',
          'gameData': {'fuel': 20},
          'createdAt': DateTime(2026, 3, 15, 17, 0).toIso8601String(),
          'isSynced': false,
          'isDeleted': true,
        };

        final report = MatchReport.fromJson(json);

        expect(report.id, 'json456');
        expect(report.matchId, 'qm13');
        expect(report.matchNumber, 13);
        expect(report.gameData, {'fuel': 20});
        expect(report.createdAt, DateTime(2026, 3, 15, 17, 0));
        expect(report.isSynced, false);
        expect(report.isDeleted, true);
      });
    });

    group('FTC BIOBUZZ', () {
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

      test('getters read every BIOBUZZ key', () {
        final r = build({
          'leave': true,
          'hive_tips_auto': 2,
          'hive_tips_teleop': 4,
          'flower_score': true,
          'flower_descore': true,
          'pollen_shooter': true,
          'nectar_shooter': true,
          'park': true,
          'driver_quality': 3,
        });
        expect(r.leave, isTrue);
        expect(r.hiveTipsAuto, 2);
        expect(r.hiveTipsTeleop, 4);
        expect(r.flowerScore, isTrue);
        expect(r.flowerDescore, isTrue);
        expect(r.pollenShooter, isTrue);
        expect(r.nectarShooter, isTrue);
        expect(r.park, isTrue);
        expect(r.driverQuality, 3.0);
      });

      test('getters default when keys are missing', () {
        final r = build({});
        expect(r.hiveTipsAuto, 0);
        expect(r.hiveTipsTeleop, 0);
        expect(r.flowerScore, isFalse);
        expect(r.flowerDescore, isFalse);
        expect(r.pollenShooter, isFalse);
        expect(r.nectarShooter, isFalse);
        expect(r.park, isFalse);
      });

      test('a num stored as a double still reads as an int count', () {
        expect(build({'hive_tips_auto': 2.0}).hiveTipsAuto, 2);
        expect(build({'hive_tips_teleop': 4.0}).hiveTipsTeleop, 4);
      });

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
