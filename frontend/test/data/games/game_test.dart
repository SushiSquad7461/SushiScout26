import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/games/bundled_games.g.dart';
import 'package:frontend/data/games/game.dart';
import 'package:frontend/data/models/event.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/services/export_service.dart';

import '../../support/games.dart';

MatchReport _report(
  Map<String, dynamic> gameData, {
  String gameId = '',
  String program = 'FRC',
}) => MatchReport(
  id: 'm1',
  matchId: 'qm1',
  matchNumber: 1,
  teamNumber: 254,
  alliance: 'Red',
  scouterName: 'alice',
  gameData: gameData,
  createdAt: DateTime(2027),
  programType: program,
  gameId: gameId,
);

Event _event(String program, String gameId) => Event(
  id: 'teamA_x',
  name: 'x',
  programType: program,
  tbaKey: 'x',
  startDate: DateTime(2027),
  gameId: gameId,
);

void main() {
  final starter = catalogWithStarter.games[starterId]!;

  // The same table as TestResolve in functions/tests/test_games.py. If the two
  // sides disagree, the numbers stand under the wrong headers.
  test('which game an event gets', () {
    for (final (program, gameId, expected) in [
      ('FRC', '', 'frc-2026'),
      ('FTC', '', 'ftc-2026'),
      ('FRC', 'frc-2026', 'frc-2026'),
      ('FRC', starterId, starterId),
      ('FTC', starterId, 'ftc-2026'),
      ('FRC', 'ftc-2026', starterId),
      ('FRC', 'frc-1999', null),
    ]) {
      expect(
        catalogWithStarter.ofEvent(_event(program, gameId))?.id,
        expected,
        reason: '$program $gameId',
      );
    }
    expect(catalogWithStarter.current('FRC').id, starterId);
    expect(catalogWithStarter.current('').id, starterId);
    expect(catalogWithStarter.current('FTC').id, 'ftc-2026');
  });

  // The app writes the right types, but the Firebase console can store others.
  test('a field reads any stored value and never throws', () {
    Object read(String key, Object? value) =>
        starter.field(key)!.read({key: value});

    for (final (value, count, flag) in <(Object?, num, bool)>[
      (null, 0, false),
      (3.0, 3, false),
      ('12', 12, false),
      (true, 0, true),
      ('true', 0, true),
      ('x', 0, false),
      (double.nan, 0, false),
      ([1], 0, false),
    ]) {
      expect(read('auto_scored', value), count, reason: '$value');
      expect(read('auto_scored', value), isA<int>());
      expect(read('driver_skill', value), count, reason: '$value');
      expect(read('auto_leave', value), flag, reason: '$value');
      expect(read('endgame_result', value), count, reason: '$value');
    }
    expect(read('driver_skill', 4.5), 4.5);
  });

  test('a value for a person and for an export', () {
    for (final (key, value, text, cell) in <(String, Object?, String, Object)>[
      ('auto_leave', true, 'Yes', true),
      ('auto_scored', 7, '7', 7),
      ('driver_skill', 4, '4/5', 4),
      ('endgame_result', 2, 'Climb', 'Climb'),
      ('endgame_result', null, 'None', 'None'),
      ('endgame_result', 9, '9', '9'),
    ]) {
      final field = starter.field(key)!;
      expect(field.text({key: value}), text);
      expect(field.cell({key: value}), cell);
    }
  });

  test('the summary shows the numbers of the game', () {
    expect(
      starter.summaryOf({'auto_scored': 3, 'teleop_scored': 9}),
      'auto 3 · tele 9',
    );
    expect(starter.summaryOf({'auto_scored': 3}), 'auto 3 · tele 0');
    expect(starter.summaryOf({'robot_died': true}), 'no data recorded');
  });

  test('exports of a new game need no new code', () {
    final csv = ExportService.buildCsvString([
      _report({'auto_scored': 7, 'endgame_result': 2}, gameId: starterId),
      _report({'auto_fuel': 5}),
    ], catalogWithStarter).split('\n');
    expect(
      csv[0],
      'Match,Team,Alliance,Scouter,Leave,Auto Scored,Teleop Scored,'
      'Teleop Missed,Ground Intake,Station Intake,Endgame,Defense Rating,'
      'Driver Skill,Drivetrain Speed,Intake Speed,Robot Died,Defense Cause,'
      'Died At,Died Reason,Comments',
    );
    expect(
      csv[1],
      '1,254,Red,alice,false,7,0,0,false,false,Climb,0,0,0,0,false,,,,',
    );
    // The two games have different columns, so each one has its own table.
    expect(csv[3], contains('Auto Fuel'));
  });

  test('an export of an unknown game leaves no value out', () {
    final csv = ExportService.buildCsvString([
      _report({'b': 1, 'robot_died': true}, gameId: 'frc-2150'),
      _report({'a': '=1+1'}, gameId: 'frc-2150'),
    ], catalogWithStarter).split('\n');
    expect(csv[0], startsWith('Match,Team,Alliance,Scouter,a,b,Robot Died'));
    expect(csv[1], startsWith('1,254,Red,alice,null,1,true'));
    expect(csv[2], startsWith("1,254,Red,alice,'=1+1,null,false"));
  });

  test('a catalog that this app cannot read is a FormatException', () {
    String changed(void Function(Map<String, dynamic> data) change) {
      final data = jsonDecode(bundledGamesJson) as Map<String, dynamic>;
      change(data);
      return jsonEncode(data);
    }

    Map firstField(Map<String, dynamic> data) =>
        ((data['games'] as List)[0]['fields'] as List)[0] as Map;
    expect(
      GameCatalog.parse(changed((_) {})).games.keys,
      GameCatalog.bundled.games.keys,
    );
    for (final text in [
      '',
      '{',
      '[]',
      'null',
      changed((data) => data['format'] = 2),
      changed((data) => data['games'] = []),
      changed((data) => (data['current'] as Map)['FRC'] = 'ftc-2026'),
      changed((data) => (data['legacy'] as Map).remove('FTC')),
      changed((data) => firstField(data)['type'] = 'timer'),
      changed((data) => firstField(data)['page'] = 'pit'),
      changed((data) => firstField(data)['key'] = 'driver_skill'),
      changed((data) => firstField(data).remove('label')),
    ]) {
      expect(() => GameCatalog.parse(text), throwsFormatException);
    }
  });
}
