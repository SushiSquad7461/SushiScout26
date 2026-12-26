import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/games/game.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/services/export_service.dart';

MatchReport _frcMatch({
  String comments = '',
  String scouter = 'Alice',
  int teamNumber = 7461,
  int matchNumber = 5,
  String alliance = 'Red',
}) {
  return MatchReport(
    id: 'id-$matchNumber',
    matchId: 'qm$matchNumber',
    matchNumber: matchNumber,
    teamNumber: teamNumber,
    alliance: alliance,
    scouterName: scouter,
    // Each number is different, so a value in the wrong column shows.
    gameData: const {
      'auto_fuel': 13,
      'auto_tower_l1': true,
      'teleop_fuel': 47,
      'teleop_tower_level': 2,
      'defense_rating': 4,
      'driver_skill': 5,
      'robot_died': true,
      'trench_traverse': true,
      'bump_traverse': false,
      'shooting_range_close': true,
      'shooting_range_mid': false,
      'shooting_range_far': true,
      'drivetrain_speed': 3,
      'intake_speed': 1,
      'shooter_speed': 6,
      'defense_cause': 'broke',
      'died_at_seconds': 95,
      'died_reason': 'battery died',
    },
    comments: comments,
    createdAt: DateTime(2026, 1, 1),
  );
}

MatchReport _ftcMatch({
  String comments = '',
  String scouter = 'Bob',
  int teamNumber = 12345,
}) {
  return MatchReport(
    id: 'ftc-id',
    matchId: 'qm1',
    matchNumber: 1,
    teamNumber: teamNumber,
    alliance: 'Blue',
    scouterName: scouter,
    programType: 'FTC',
    gameData: const {
      'leave': true,
      'hive_tips_auto': 7,
      'hive_tips_teleop': 10,
      'flower_score': true,
      'flower_descore': false,
      'pollen_shooter': true,
      'nectar_shooter': false,
      'park': true,
      'driver_quality': 4.5,
      'robot_died': false,
      'defense_rating': 3,
      'drivetrain_speed': 1,
      'intake_speed': 5,
      'shooter_speed': 2,
      'defense_cause': 'strategic',
      'died_at_seconds': 42,
      'died_reason': 'tipped over',
    },
    comments: comments,
    createdAt: DateTime(2026, 1, 1),
  );
}

/// Reads CSV text the way a spreadsheet does: a quoted field can hold commas
/// and line breaks, and `""` in it is one quote.
List<List<String>> _parseCsv(String csv) {
  final rows = [<String>[]];
  final field = StringBuffer();
  var quoted = false;
  for (var i = 0; i < csv.length; i++) {
    final char = csv[i];
    if (quoted) {
      if (char != '"') {
        field.write(char);
      } else if (i + 1 < csv.length && csv[i + 1] == '"') {
        field.write('"');
        i++;
      } else {
        quoted = false;
      }
    } else if (char == '"') {
      quoted = true;
    } else if (char == ',' || char == '\n' || char == '\r') {
      rows.last.add(field.toString());
      field.clear();
      if (char != ',') rows.add([]);
    } else {
      field.write(char);
    }
  }
  return rows..removeLast(); // the file ends with a line break
}

/// The one exported row of [match], as header -> value. Keeps the column order.
Map<String, String> _exported(MatchReport match) {
  final rows = _parseCsv(
    ExportService.buildCsvString([match], GameCatalog.bundled),
  );
  expect(rows, hasLength(2));
  expect(rows[1], hasLength(rows[0].length));
  return Map.fromIterables(rows[0], rows[1]);
}

String _pair(MapEntry<String, String> e) => '${e.key}: ${e.value}';

void main() {
  // A team picks its alliance from these numbers. The check covers the order
  // too, because teams paste the rows into their own sheets.
  group('every value is in its own column', () {
    test('for FRC', () {
      expect(_exported(_frcMatch(comments: 'fast cycles')).entries.map(_pair), [
        'Match: 5',
        'Team: 7461',
        'Alliance: Red',
        'Scouter: Alice',
        'Auto Fuel: 13',
        'Auto L1 Hang: true',
        'Teleop Fuel: 47',
        'Climb Level: Level 2',
        'Defense Rating: 4',
        'Driver Skill: 5',
        'Robot Died: true',
        'Trench Traverse: true',
        'Bump Traverse: false',
        'Shooting Close: true',
        'Shooting Mid: false',
        'Shooting Far: true',
        'Drivetrain Speed: 3',
        'Intake Speed: 1',
        'Shooter Speed: 6',
        'Defense Cause: Robot Broke',
        'Died At: 1:35',
        'Died Reason: battery died',
        'Comments: fast cycles',
      ]);
    });

    test('for FTC', () {
      expect(_exported(_ftcMatch(comments: 'fast cycles')).entries.map(_pair), [
        'Match: 1',
        'Team: 12345',
        'Alliance: Blue',
        'Scouter: Bob',
        'Leave: true',
        'Auto Hive Tips: 7',
        'Teleop Hive Tips: 10',
        'Flower Score: true',
        'Flower Descore: false',
        'Pollen Shooter: true',
        'Nectar Shooter: false',
        'Park: true',
        'Driver Quality: 4.5',
        'Robot Died: false',
        'Defense Rating: 3',
        'Drivetrain Speed: 1',
        'Intake Speed: 5',
        'Shooter Speed: 2',
        'Defense Cause: Strategic',
        'Died At: 0:42',
        'Died Reason: tipped over',
        'Comments: fast cycles',
      ]);
    });
  });

  group('ExportService.buildCsvString', () {
    test('throws ArgumentError for empty matches', () {
      expect(
        () =>
            ExportService.buildCsvString(<MatchReport>[], GameCatalog.bundled),
        throwsArgumentError,
      );
    });

    test('writes one row per match, in the given order', () {
      final rows = _parseCsv(
        ExportService.buildCsvString([
          for (final n in [2, 3, 1]) _frcMatch(matchNumber: n),
        ], GameCatalog.bundled),
      );
      expect(rows.map((row) => row.first), ['Match', '2', '3', '1']);
    });

    // A report can get the wrong program, for example when it is saved offline
    // before the event was ever read. The first report used to pick the columns
    // for all rows, and every value of the other program was 0 or false.
    test('each program has its own block and header row', () {
      final frc = [
        for (final n in [5, 6]) _frcMatch(matchNumber: n),
      ];
      final ftc = _ftcMatch();
      final frcRows = _parseCsv(
        ExportService.buildCsvString(frc, GameCatalog.bundled),
      );
      final ftcRows = _parseCsv(
        ExportService.buildCsvString([ftc], GameCatalog.bundled),
      );
      const emptyLine = [''];

      expect(
        _parseCsv(
          ExportService.buildCsvString([
            frc[0],
            ftc,
            frc[1],
          ], GameCatalog.bundled),
        ),
        [...frcRows, emptyLine, ...ftcRows],
      );
      expect(
        _parseCsv(
          ExportService.buildCsvString([ftc, ...frc], GameCatalog.bundled),
        ),
        [...ftcRows, emptyLine, ...frcRows],
      );
    });

    test('a legacy DECODE match exports BIOBUZZ defaults', () {
      final legacy = _frcMatch().copyWith(
        gameData: const {'leave': true, 'artifacts_auto': 7},
      );
      final csv = ExportService.buildCsvString([legacy], GameCatalog.bundled);
      final row = csv.split('\n')[1].split(',');
      expect(row.sublist(4, 12), [
        'true',
        '0',
        '0',
        'false',
        'false',
        'false',
        'false',
        'false',
      ]);
    });

    test('escapes comma in comments by wrapping in quotes', () {
      final csv = ExportService.buildCsvString([
        _frcMatch(comments: 'good auto, bad teleop'),
      ], GameCatalog.bundled);
      expect(csv, contains('"good auto, bad teleop"'));
    });

    test('escapes double-quote in comments by doubling it', () {
      final csv = ExportService.buildCsvString([
        _frcMatch(comments: 'said "fast"'),
      ], GameCatalog.bundled);
      expect(csv, contains('"said ""fast"""'));
    });

    test('a line break in a comment does not start a new row', () {
      for (final lineBreak in ['\n', '\r\n', '\r']) {
        final comments = 'line1${lineBreak}line2';
        expect(_exported(_frcMatch(comments: comments))['Comments'], comments);
      }
    });

    test('leaves plain comments unquoted', () {
      final csv = ExportService.buildCsvString([
        _frcMatch(comments: 'plain comment'),
      ], GameCatalog.bundled);
      expect(csv, contains('plain comment'));
      expect(csv, isNot(contains('"plain comment"')));
    });

    // --- Formula injection (security review 2026-07-28) ---
    //
    // Quoting alone does not stop evaluation: Excel/Sheets/LibreOffice run a
    // leading `=` even inside a quoted field. Scout-supplied text reaches this
    // sink and is opened by a teammate. The rules do not check the type of a
    // gameData value, so a modified app can also store text where the form
    // stores a number.
    test('neutralizes every formula trigger in every column', () {
      for (final trigger in ['=', '+', '-', '@', '\t', '\r']) {
        final payload = '${trigger}HYPERLINK("https://evil.tld","click")';
        for (final match in [_frcMatch(), _ftcMatch()]) {
          final row = _exported(
            match.copyWith(
              alliance: payload,
              scouterName: payload,
              comments: payload,
              gameData: {for (final key in match.gameData.keys) key: payload},
            ),
          );

          final reason = '${match.programType}, trigger ${trigger.codeUnits}';
          expect(
            row.values.where((v) => v.startsWith(trigger)),
            isEmpty,
            reason: reason,
          );
          expect(row['Alliance'], "'$payload", reason: reason);
          expect(row['Scouter'], "'$payload", reason: reason);
          expect(row['Died Reason'], "'$payload", reason: reason);
          expect(row['Comments'], "'$payload", reason: reason);
          // Text in the place of a number is no number.
          expect(row['Intake Speed'], '0', reason: reason);
        }
      }
    });

    // The breakout half of the same bug: a quote inside a quoted field must be
    // doubled, or the field terminates early and the rest becomes new columns.
    test('a quote-and-comma payload cannot break out into extra columns', () {
      const payload = 'ok","=1+1","x';
      expect(_exported(_frcMatch(comments: payload))['Comments'], payload);
    });

    test('does not disturb a comment that merely contains = later on', () {
      final csv = ExportService.buildCsvString([
        _frcMatch(comments: 'score = 12'),
      ], GameCatalog.bundled);
      expect(csv, contains('score = 12'));
      expect(csv, isNot(contains("'score")));
    });

    test('leaves an empty comment empty', () {
      final csv = ExportService.buildCsvString([
        _frcMatch(comments: ''),
      ], GameCatalog.bundled);
      expect(csv, isNot(contains("'")));
    });

    test('renders an empty defense cause and died-at time when unset', () {
      final match = _frcMatch();
      for (final unset in [
        <String, dynamic>{'auto_fuel': 13}, // a report from an older form
        {...match.gameData, 'defense_cause': null, 'died_at_seconds': null},
        {...match.gameData, 'defense_cause': 'x', 'died_at_seconds': 'x'},
      ]) {
        final row = _exported(match.copyWith(gameData: unset));
        expect(row['Defense Cause'], '');
        expect(row['Died At'], '');
        expect(row['Auto Fuel'], '13');
      }
    });

    test('pads the seconds of a died-at time', () {
      for (final (seconds, text) in [
        (0, '0:00'),
        (65, '1:05'),
        (65.0, '1:05'),
      ]) {
        final row = _exported(
          _frcMatch().copyWith(gameData: {'died_at_seconds': seconds}),
        );
        expect(row['Died At'], text);
      }
    });
  });
}
