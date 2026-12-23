import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/event.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/presentation/factories/scouting_form_factory.dart';
import 'package:frontend/presentation/screens/frc_rebuilt_form.dart';
import 'package:frontend/presentation/screens/ftc_biobuzz_form.dart';

void main() {
  Event event(String program) => Event(
    id: 'teamA_2026test',
    name: '2026 Test Event',
    programType: program,
    tbaKey: '2026test',
    startDate: DateTime(2026, 7, 1),
    teamId: 'teamA',
  );

  MatchReport report(
    String program, [
    Map<String, dynamic> gameData = const {},
  ]) => MatchReport(
    id: 'm1',
    matchId: 'teamA_2026test_qm1',
    matchNumber: 1,
    teamNumber: 254,
    alliance: 'Red',
    scouterName: 'alice',
    gameData: gameData,
    createdAt: DateTime(2026, 7, 22),
    programType: program,
  );

  test('a new report uses the form of the event', () {
    expect(ScoutingFormFactory.create(event('FRC')), isA<FrcRebuiltForm>());
    expect(ScoutingFormFactory.create(event('FTC')), isA<FtcBioBuzzForm>());
    expect(ScoutingFormFactory.create(event('')), isA<FrcRebuiltForm>());
  });

  // The program of an event can change after the match. The wrong form would
  // show zeros for the stored values and then save its own keys.
  test('an edit uses the form of the report, not of the event', () {
    final ftcReport = report('FTC');
    final ftcForm = ScoutingFormFactory.create(
      event('FRC'),
      existingMatch: ftcReport,
    );
    expect(ftcForm, isA<FtcBioBuzzForm>());
    expect(ftcForm.existingMatch, same(ftcReport));

    final frcReport = report('FRC');
    final frcForm = ScoutingFormFactory.create(
      event('FTC'),
      existingMatch: frcReport,
    );
    expect(frcForm, isA<FrcRebuiltForm>());
    expect(frcForm.existingMatch, same(frcReport));
  });

  // Older builds, and events with the wrong program, stored FTC reports as
  // FRC. The details screen and the exports go by the keys, so an edit must too.
  test('an FTC report that was stored as FRC opens the FTC form', () {
    for (final key in ['hive_tips_auto', 'artifacts_auto']) {
      final form = ScoutingFormFactory.create(
        event('FRC'),
        existingMatch: report('FRC', {key: 3}),
      );
      expect(form, isA<FtcBioBuzzForm>(), reason: key);
    }
  });
}
