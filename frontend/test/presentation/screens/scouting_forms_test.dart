import 'dart:async';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/event.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/screens/game_form.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/widgets/match_timer.dart';
import 'package:frontend/presentation/widgets/scouting_form_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/games.dart';

const _eventId = 'teamA_2026test';

/// The controls of one game's form, and the `gameData` they must write.
class _Form {
  final String gameId;
  final String program;

  /// The `gameData` of a report whose controls the scout never touched. The
  /// tests compare whole maps, so a key that is lost or renamed fails.
  final Map<String, Object?> untouched;

  /// (page, label, key) of each yes/no control.
  final List<(String, String, String)> toggles;

  /// (page, label, key) of each counter.
  final List<(String, String, String)> counters;

  /// (label, key) of each 0-5 slider on the endgame page.
  final List<(String, String)> sliders;

  /// What the timer shows about 26 s into the match. FRC auto is 20 s and
  /// FTC auto is 30 s, so this tells the two field clocks apart.
  final String phaseAfter26s;

  const _Form({
    required this.gameId,
    required this.program,
    required this.untouched,
    required this.toggles,
    required this.counters,
    required this.sliders,
    required this.phaseAfter26s,
  });
}

const _frc = _Form(
  gameId: 'frc-2026',
  program: 'FRC',
  untouched: {
    'auto_fuel': 0,
    'auto_tower_l1': false,
    'teleop_fuel': 0,
    'teleop_tower_level': 0,
    'defense_rating': 0,
    'defense_cause': null,
    'driver_skill': 0,
    'drivetrain_speed': 0,
    'intake_speed': 0,
    'shooter_speed': 0,
    'robot_died': false,
    'died_at_seconds': null,
    'died_reason': '',
    'trench_traverse': false,
    'bump_traverse': false,
    'shooting_range_close': false,
    'shooting_range_mid': false,
    'shooting_range_far': false,
  },
  toggles: [
    ('autonomous', 'L1 Hang', 'auto_tower_l1'),
    ('teleop', 'Robot Died / Disabled', 'robot_died'),
    ('teleop', 'Trench Traverse', 'trench_traverse'),
    ('teleop', 'Bump Traverse', 'bump_traverse'),
    ('teleop', 'Close Range', 'shooting_range_close'),
    ('teleop', 'Mid Range', 'shooting_range_mid'),
    ('teleop', 'Far Range', 'shooting_range_far'),
  ],
  counters: [
    ('autonomous', 'Auto Fuel', 'auto_fuel'),
    ('teleop', 'Teleop Fuel', 'teleop_fuel'),
  ],
  sliders: [
    ('Defense Rating', 'defense_rating'),
    ('Driver Skill', 'driver_skill'),
    ('Drivetrain Speed', 'drivetrain_speed'),
    ('Intake Speed', 'intake_speed'),
    ('Shooter Speed', 'shooter_speed'),
  ],
  phaseAfter26s: 'teleop',
);

const _ftc = _Form(
  gameId: 'ftc-2026',
  program: 'FTC',
  untouched: {
    'leave': false,
    'hive_tips_auto': 0,
    'hive_tips_teleop': 0,
    'flower_score': false,
    'flower_descore': false,
    'pollen_shooter': false,
    'nectar_shooter': false,
    'park': false,
    'driver_quality': 0,
    'defense_rating': 0,
    'defense_cause': null,
    'drivetrain_speed': 0,
    'intake_speed': 0,
    'shooter_speed': 0,
    'robot_died': false,
    'died_at_seconds': null,
    'died_reason': '',
  },
  toggles: [
    ('autonomous', 'Leave Start Area', 'leave'),
    ('teleop', 'Robot Died / Disabled', 'robot_died'),
    ('teleop', 'Can Score Flowers', 'flower_score'),
    ('teleop', 'Can Descore Flowers', 'flower_descore'),
    ('teleop', 'Pollen Shooter', 'pollen_shooter'),
    ('teleop', 'Nectar Shooter', 'nectar_shooter'),
    ('endgame', 'Park', 'park'),
  ],
  counters: [
    ('autonomous', 'Auto Hive Tips', 'hive_tips_auto'),
    ('teleop', 'Teleop Hive Tips', 'hive_tips_teleop'),
  ],
  sliders: [
    ('Driver Quality', 'driver_quality'),
    ('Defense Rating', 'defense_rating'),
    ('Drivetrain Speed', 'drivetrain_speed'),
    ('Intake Speed', 'intake_speed'),
    ('Shooter Speed', 'shooter_speed'),
  ],
  phaseAfter26s: 'auto',
);

/// The game of `scripts/starter_game.json`. The app has no code for it, so these
/// tests show that a new game needs none.
const _starter = _Form(
  gameId: starterId,
  program: 'FRC',
  untouched: {
    'auto_leave': false,
    'auto_scored': 0,
    'teleop_scored': 0,
    'teleop_missed': 0,
    'ground_intake': false,
    'station_intake': false,
    'endgame_result': 0,
    'defense_rating': 0,
    'defense_cause': null,
    'driver_skill': 0,
    'drivetrain_speed': 0,
    'intake_speed': 0,
    'robot_died': false,
    'died_at_seconds': null,
    'died_reason': '',
  },
  toggles: [
    ('autonomous', 'Leave', 'auto_leave'),
    ('teleop', 'Robot Died / Disabled', 'robot_died'),
    ('teleop', 'Ground Intake', 'ground_intake'),
    ('teleop', 'Station Intake', 'station_intake'),
  ],
  counters: [
    ('autonomous', 'Auto Scored', 'auto_scored'),
    ('teleop', 'Teleop Scored', 'teleop_scored'),
    ('teleop', 'Teleop Missed', 'teleop_missed'),
  ],
  sliders: [
    ('Defense Rating', 'defense_rating'),
    ('Driver Skill', 'driver_skill'),
    ('Drivetrain Speed', 'drivetrain_speed'),
    ('Intake Speed', 'intake_speed'),
  ],
  phaseAfter26s: 'teleop',
);

/// A repository whose saves can fail or hang, and that counts them.
class _TestRepository extends FirestoreRepository {
  _TestRepository(super.firestore) : super(teamId: 'teamA');

  int saves = 0;
  MatchReport? lastReport;
  Object? failure;
  Completer<void>? hold;

  Future<void> _save(MatchReport report, Future<void> Function() write) async {
    saves++;
    lastReport = report;
    await hold?.future;
    if (failure case final error?) throw error;
    await write();
  }

  @override
  Future<void> createMatch(
    String eventId,
    MatchReport match, {
    String? newEventGameId,
  }) => _save(
    match,
    () => super.createMatch(eventId, match, newEventGameId: newEventGameId),
  );

  @override
  Future<void> updateMatch(String eventId, MatchReport match) =>
      _save(match, () => super.updateMatch(eventId, match));
}

/// Every test runs on each game.
/// `new_report_test.dart` covers duplicate reports and document ids.
void main() {
  for (final form in [_frc, _ftc, _starter]) {
    group('${form.gameId} form', () => _formTests(form));
  }

  // The counter of the FRC form can count several pieces for each tap.
  testWidgets('FRC form: a step of 3 counts 3 pieces in auto and in teleop', (
    tester,
  ) async {
    final driver = _FormDriver(tester, _frc);
    await driver.openNew();
    await driver.tap(find.bySemanticsLabel('Increase step size').first);
    await driver.tap(find.bySemanticsLabel('Increase step size').first);
    await driver.tap(find.bySemanticsLabel('Increase Auto Fuel by 3'));
    await driver.goTo('teleop');
    await driver.tap(find.bySemanticsLabel('Increase Teleop Fuel by 3'));
    await driver.tap(find.bySemanticsLabel('Increase Teleop Fuel by 3'));
    await driver.finish('submit');

    expect((await driver.savedReport()).gameData, {
      ..._frc.untouched,
      'auto_fuel': 3,
      'teleop_fuel': 6,
    });
  });

  testWidgets('FRC form: the climb level is saved, and an edit can change it', (
    tester,
  ) async {
    final driver = _FormDriver(tester, _frc);
    await driver.openNew();
    await driver.goTo('endgame');
    await driver.tap(find.text('No Climb'));
    await driver.tap(find.text('Level 2').last);
    await driver.finish('submit');
    final report = await driver.savedReport();
    expect(report.gameData, {..._frc.untouched, 'teleop_tower_level': 2});

    await driver.openEdit(report);
    await driver.goTo('endgame');
    await driver.tap(find.text('Level 2'));
    await driver.tap(find.text('Level 3').last);
    await driver.finish('save');
    expect((await driver.savedReport()).gameData['teleop_tower_level'], 3);
  });

  testWidgets('FTC form: an edit repairs a report that was stored as FRC', (
    tester,
  ) async {
    final driver = _FormDriver(tester, _ftc);
    final report = MatchReport(
      id: 'm1',
      matchId: '${_eventId}_qm1',
      matchNumber: 1,
      teamNumber: 254,
      alliance: 'Blue',
      scouterName: 'original scout',
      gameData: {
        ..._ftc.untouched,
        for (final (_, _, key) in _ftc.toggles) key: true,
        for (final (i, (_, _, key)) in _ftc.counters.indexed) key: 40 + i,
        for (final (i, (_, key)) in _ftc.sliders.indexed) key: i + 1,
        'died_at_seconds': 65,
        'died_reason': 'tipped over',
        'defense_cause': 'broke',
      },
      createdAt: DateTime(2026, 7, 22),
      programType: 'FRC',
    );

    // Not through seed(), which also creates the event. With no event, the
    // save creates one with the program of the report.
    await driver.fake
        .collection('matches')
        .doc(report.id)
        .set(report.toFirestore());

    await driver.openEdit(report);
    expect(find.text('40'), findsOneWidget);
    await driver.finish('save');

    final saved = await driver.savedReport();
    expect(saved.gameData, report.gameData);
    expect(saved.programType, 'FTC');
    final event = await driver.fake.collection('events').doc(_eventId).get();
    expect(event.data()!['programType'], 'FTC');
  });
}

void _formTests(_Form form) {
  MatchReport stored(Map<String, dynamic> gameData) => MatchReport(
    id: 'm1',
    matchId: '${_eventId}_qm1',
    matchNumber: 1,
    teamNumber: 254,
    alliance: 'Blue',
    scouterName: 'original scout',
    gameData: gameData,
    comments: 'played great defense',
    createdAt: DateTime(2026, 7, 22),
    eventId: _eventId,
    teamId: 'teamA',
    programType: form.program,
  );

  final diedReport = stored({
    ...form.untouched,
    'robot_died': true,
    'died_at_seconds': 65,
    'died_reason': 'tipped over on the ramp',
  });

  group('data', () {
    // Every control gets its own mix of on and off over the three reports, so
    // no two keys can trade places unnoticed.
    for (var bit = 0; bit < 3; bit++) {
      testWidgets('checked controls are saved under their own keys, and edits '
          'keep them (${bit + 1}/3)', (tester) async {
        final driver = _FormDriver(tester, form);
        final expected = {...form.untouched};
        await driver.openNew();
        for (final (i, (page, label, key)) in form.toggles.indexed) {
          if ((i + 1) & (1 << bit) == 0) continue;
          await driver.goTo(page);
          await driver.tap(find.text(label));
          expected[key] = true;
        }
        await driver.finish('submit');
        expect((await driver.savedReport()).gameData, expected);

        await driver.openEdit(await driver.savedReport());
        await driver.finish('save');
        expect((await driver.savedReport()).gameData, expected);
      });
    }

    testWidgets('each number and text is saved under its own key', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      final expected = {...form.untouched, 'robot_died': true};

      await driver.openNew(blueAlliance: true);
      // Every value differs, so two swapped keys cannot cancel out.
      for (final (i, (page, label, key)) in form.counters.indexed) {
        await driver.goTo(page);
        final presses = 6 + i;
        for (var n = 0; n < presses; n++) {
          await driver.tap(find.bySemanticsLabel('Increase $label by 1'));
        }
        expected[key] = presses;
      }

      await driver.goTo('teleop');
      await driver.tap(find.text('Robot Died / Disabled'));
      await driver.enter('Reason (optional)', 'wheel fell off');
      expected['died_reason'] = 'wheel fell off';

      await driver.goTo('endgame');
      for (final (i, (label, key)) in form.sliders.indexed) {
        await driver.setSlider(label, i + 1);
        expected[key] = i + 1;
      }
      await driver.tap(find.text('robot broke'));
      expected['defense_cause'] = 'broke';
      await driver.enter('Comments', 'fast cycles');

      await driver.finish('submit');

      final report = await driver.savedReport();
      expect(report.gameData, expected);
      expect(report.id, '${_eventId}_qm12_4198');
      expect(report.matchId, '${_eventId}_qm12');
      expect(report.matchNumber, 12);
      expect(report.teamNumber, 4198);
      expect(report.alliance, 'Blue');
      expect(report.scouterName, 'Test Scouter');
      expect(report.comments, 'fast cycles');
      expect(report.eventId, _eventId);
      expect(report.teamId, 'teamA');
      expect(report.programType, form.program);
      expect(report.gameId, form.gameId);

      // This save also creates the event, and the event takes its program
      // from the report. A report with no program once made an FTC event FRC.
      final event = await driver.fake.collection('events').doc(_eventId).get();
      expect(event.data()!['programType'], form.program);
      // The current game, also if this device opened the form of an older one.
      // The next scouts get this form, and the sheet its columns.
      expect(
        event.data()!['gameId'],
        catalogWithStarter.current(form.program).id,
      );
    });

    testWidgets('"mark now" saves what the match clock of the program shows', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.openNew();
      await driver.goTo('teleop');
      await driver.tap(find.text('Robot Died / Disabled'));
      await driver.scrollTo(find.text('mark now'));
      await tester.pump(const Duration(seconds: 25));
      expect(driver.onTimer(form.phaseAfter26s), findsOneWidget);

      await tester.tap(find.text('mark now'));
      await tester.pump();
      final clock = tester.widget<Text>(driver.onTimer(':')).data!;
      expect(find.text('died at $clock'), findsOneWidget);

      await driver.goTo('review & submit');
      expect(find.text(clock), findsOneWidget);
      await driver.finish('submit');
      final [minutes, seconds] = clock.split(':').map(int.parse).toList();
      final report = await driver.savedReport();
      expect(report.gameData['died_at_seconds'], minutes * 60 + seconds);
    });
  });

  group('edit', () {
    testWidgets('a save with no change leaves the report as it was', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      final report = stored({
        ...diedReport.gameData,
        for (final (i, (_, _, key)) in form.counters.indexed) key: 40 + i,
        for (final (i, (_, key)) in form.sliders.indexed) key: i + 1,
        'defense_cause': 'strategic',
      });
      await driver.seed(report);
      final before = await driver.savedDocument();

      await driver.openEdit(report);
      await driver.finish('save');

      expect(await driver.savedDocument(), before);
    });

    testWidgets('a save keeps keys that the form does not know', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      final report = stored({'key_of_an_older_season': 4});
      await driver.seed(report);

      await driver.openEdit(report);
      await driver.finish('save');

      // An edit replaces the whole stored map, so a key that the form drops is
      // lost.
      expect(driver.repo.lastReport!.gameData, {
        ...form.untouched,
        'key_of_an_older_season': 4,
      });
    });

    // The document id holds the match and the team, so an edit must not
    // change them.
    testWidgets('shows the match and team, but no fields to change them', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.openEdit(stored({...form.untouched}));

      expect(find.text('Team 254 • Q1 • Blue Alliance'), findsOneWidget);
      expect(find.text('autonomous'), findsOneWidget);
      expect(find.text('setup'), findsNothing);
      expect(find.byType(TextFormField), findsNothing);
    });

    testWidgets('shows the stored died time and reason, and saves a new '
        'reason', (tester) async {
      final driver = _FormDriver(tester, form);
      await driver.seed(diedReport);
      await driver.openEdit(diedReport);
      await driver.goTo('teleop');

      expect(find.text('died at 1:05'), findsOneWidget);
      expect(find.text('tipped over on the ramp'), findsOneWidget);

      await driver.enter('Reason (optional)', 'battery fell out');
      await driver.finish('save');
      final gameData = (await driver.savedReport()).gameData;
      expect(gameData['died_reason'], 'battery fell out');
      expect(gameData['died_at_seconds'], 65);
    });

    // No match clock runs in an edit, so "mark now" stored 2:30 each time.
    testWidgets('asks for the died time, and saves what the scout sets', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      final report = stored({...form.untouched});
      await driver.seed(report);
      await driver.openEdit(report);
      await driver.goTo('teleop');
      await driver.tap(find.text('Robot Died / Disabled'));
      expect(find.text('mark now'), findsNothing);

      await driver.tap(find.text('set time'));
      await tester.tap(find.text('cancel'));
      await tester.pumpAndSettle();
      expect(find.textContaining('died at'), findsNothing);

      await driver.tap(find.text('set time'));
      await tester.enterText(find.widgetWithText(TextField, 'min'), '1');
      await tester.enterText(find.widgetWithText(TextField, 'sec'), '05');
      await tester.tap(find.text('set'));
      await tester.pumpAndSettle();
      expect(find.text('died at 1:05'), findsOneWidget);

      await driver.finish('save');
      expect((await driver.savedReport()).gameData['died_at_seconds'], 65);
    });

    testWidgets('unchecking robot died clears the time and the reason', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.seed(diedReport);
      await driver.openEdit(diedReport);
      await driver.goTo('teleop');
      await driver.tap(find.text('Robot Died / Disabled'));

      expect(find.text('died at 1:05'), findsNothing);
      expect(find.text('tipped over on the ramp'), findsNothing);

      await driver.finish('save');
      expect((await driver.savedReport()).gameData, form.untouched);
    });

    testWidgets('a defense rating of zero clears the defense cause', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      final report = stored({
        ...form.untouched,
        'defense_rating': 3,
        'defense_cause': 'strategic',
      });
      await driver.seed(report);
      await driver.openEdit(report);
      await driver.goTo('endgame');
      expect(find.text('strategic'), findsOneWidget);

      await driver.setSlider('Defense Rating', 0);
      expect(find.text('cause of defense'), findsNothing);

      await driver.finish('save');
      expect((await driver.savedReport()).gameData, form.untouched);
    });

    testWidgets('the robot died banner is legible on the review page', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.openEdit(diedReport);
      await driver.goTo('review & submit');

      final label = find.text('Robot Died');
      final banner = tester.widget<Container>(
        find.ancestor(of: label, matching: find.byType(Container)).first,
      );
      final background = (banner.decoration! as BoxDecoration).color!;
      final foreground = tester.widget<Text>(label).style!.color!;
      final lights = [
        background.computeLuminance() + 0.05,
        foreground.computeLuminance() + 0.05,
      ];
      expect(
        lights.reduce(max) / lights.reduce(min),
        greaterThanOrEqualTo(3.0),
      );
    });
  });

  // The keyboard would cover "next" at the bottom of the screen.
  testWidgets('the keyboard stays closed after "keep editing"', (tester) async {
    final driver = _FormDriver(tester, form);
    await driver.open();
    await driver.enter('match #', '12');
    expect(tester.testTextInput.isVisible, isTrue);
    await driver.pressBack();
    await driver.tap(find.text('keep editing'));
    expect(tester.testTextInput.isVisible, isFalse);
  });

  group('saving', () {
    // A slow switch or join can end while the form is open. With the new team
    // and the old event, the server refuses the report, and it is lost.
    testWidgets('a team switch while the form is open keeps the old team', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.openNew();
      final otherTeam = _TestRepository(driver.fake);
      driver.replaceRepository(otherTeam);
      await tester.pumpAndSettle();
      await driver.finish('submit');

      expect(otherTeam.saves, 0);
      expect(driver.repo.saves, 1);
      expect((await driver.savedReport()).teamId, 'teamA');
    });

    for (final (mode, button) in [('new report', 'submit'), ('edit', 'save')]) {
      testWidgets('a failed save keeps the form open to try again ($mode)', (
        tester,
      ) async {
        final driver = _FormDriver(tester, form);
        final (_, label, key) = form.counters.first;
        if (mode == 'new report') {
          await driver.openNew();
        } else {
          await driver.seed(diedReport);
          await driver.openEdit(diedReport);
        }
        await driver.tap(find.bySemanticsLabel('Increase $label by 1'));

        // What Firestore throws on a device that never cached the event.
        driver.repo.failure = FirebaseException(
          plugin: 'cloud_firestore',
          code: 'unavailable',
          message: 'Failed to get document because the client is offline.',
        );
        await driver.finish(button);
        expect(find.textContaining('check your internet'), findsOneWidget);
        expect(find.textContaining('cloud_firestore'), findsNothing);
        expect(find.textContaining('client is offline'), findsNothing);
        expect(find.text('review & submit'), findsOneWidget);

        driver.repo.failure = null;
        await driver.finish(button);
        expect(find.text('review & submit'), findsNothing);
        expect((await driver.savedReport()).gameData[key], 1);
      });
    }

    testWidgets('more taps during a save do not save again', (tester) async {
      final driver = _FormDriver(tester, form);
      await driver.openNew();
      await driver.goTo('review & submit');
      final hold = driver.repo.hold = Completer<void>();

      // The second tap comes before the button can redraw as disabled.
      await tester.tap(find.text('submit'));
      await tester.tap(find.text('submit'));
      await tester.pump();
      expect(find.text('saving…'), findsOneWidget);
      await tester.tap(find.text('saving…'));
      await tester.pump();

      hold.complete();
      await tester.pumpAndSettle();
      expect(driver.repo.saves, 1);
      // A second save would also close the screen under the form.
      expect(find.text('open'), findsOneWidget);
    });
  });

  // The page number changes halfway through the 300 ms page animation, and
  // "submit" then takes the place of "next".
  group('a second tap during a page change', () {
    for (final gap in [0, 100, 200, 290]) {
      testWidgets('does nothing after $gap ms', (tester) async {
        final driver = _FormDriver(tester, form);
        await driver.openNew();
        await driver.goTo('teleop');

        await tester.tap(find.text('next'));
        await tester.pump();
        await tester.pump(Duration(milliseconds: gap));
        await tester.tap(find.text('next'));
        await tester.pumpAndSettle();
        expect(find.text('endgame'), findsOneWidget);

        await tester.tap(find.text('next'));
        await tester.pump();
        await tester.pump(Duration(milliseconds: gap));
        await tester.tap(find.byType(ScoutingWizardNextButton));
        await tester.pumpAndSettle();
        expect(find.text('review & submit'), findsOneWidget);
        expect(driver.repo.saves, 0);

        await tester.tap(find.text('back'));
        await tester.pump();
        await tester.pump(Duration(milliseconds: gap));
        await tester.tap(find.text('back'));
        await tester.pumpAndSettle();
        expect(find.text('endgame'), findsOneWidget);

        await driver.pressBack(settle: false);
        await tester.pump(Duration(milliseconds: gap));
        await driver.pressBack();
        expect(find.text('teleop'), findsOneWidget);

        await driver.finish('submit');
        expect(driver.repo.saves, 1);
      });
    }

    // The first page closes an untouched edit with no question.
    testWidgets('on the back button does not close the form', (tester) async {
      final driver = _FormDriver(tester, form);
      await driver.openEdit(diedReport);
      await driver.goTo('teleop');
      await driver.pressBack(settle: false);
      await tester.pump(const Duration(milliseconds: 200));
      await driver.pressBack();
      expect(find.text('autonomous'), findsOneWidget);
    });

    testWidgets('does not lock the form when the animation stops early', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.openNew();
      await tester.tap(find.text('next'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(3);
      await tester.pumpAndSettle();
      expect(find.text('endgame'), findsOneWidget);

      await driver.finish('submit');
      expect(driver.repo.saves, 1);
    });
  });

  group('setup page', () {
    testWidgets('next needs a name, a match number and a team number', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.open();

      Future<void> expectStaysOnSetup() async {
        await driver.tap(find.text('next'));
        expect(find.text('setup'), findsOneWidget);
        expect(driver.onTimer('pre-match'), findsOneWidget);
      }

      await expectStaysOnSetup();
      await driver.enter('match #', '12');
      await expectStaysOnSetup();
      await driver.enter('team #', '4198');
      await expectStaysOnSetup();
      await driver.enter('scouter name', '  ');
      await expectStaysOnSetup();
      await driver.enter('scouter name', 'Test Scouter');
      await driver.enter('match #', '201');
      await expectStaysOnSetup();

      await driver.enter('match #', '12');
      await driver.tap(find.text('next'));
      expect(find.text('autonomous'), findsOneWidget);
      expect(driver.onTimer('auto'), findsOneWidget);
    });

    testWidgets('the number errors render without truncation', (tester) async {
      final driver = _FormDriver(tester, form);
      await driver.open();

      for (final (field, value, message) in [
        ('match #', '300', 'Match number can be at most 200'),
        ('team #', '0', 'Team number must be at least 1'),
      ]) {
        await driver.enter(field, value);
        final error = tester.renderObject<RenderParagraph>(find.text(message));
        expect(error.didExceedMaxLines, isFalse, reason: message);
      }
    });
  });

  group('hardware back button', () {
    testWidgets('goes back one page and keeps what the scout entered', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      final (_, label, key) = form.counters.first;
      await driver.openNew();
      await driver.tap(find.bySemanticsLabel('Increase $label by 1'));
      await driver.goTo('teleop');

      await driver.pressBack();
      expect(find.text('autonomous'), findsOneWidget);
      await driver.pressBack();
      expect(find.text('setup'), findsOneWidget);
      expect(find.text('4198'), findsOneWidget);

      await driver.finish('submit');
      expect((await driver.savedReport()).gameData[key], 1);
    });
  });

  group('leaving the form', () {
    final arrow = find.byType(BackButton);
    final dialog = find.byType(AlertDialog);

    void expectClosed() {
      expect(dialog, findsNothing);
      expect(find.byType(PageView), findsNothing);
      expect(find.text('open'), findsOneWidget);
    }

    void expectOpen() {
      expect(dialog, findsNothing);
      expect(find.byType(PageView), findsOneWidget);
    }

    testWidgets('closes at once when nothing changed', (tester) async {
      final driver = _FormDriver(tester, form);
      for (final existing in [null, diedReport]) {
        await driver.open(existing);
        await driver.pressBack();
        expectClosed();

        await driver.open(existing);
        await driver.tap(arrow);
        expectClosed();
      }
    });

    // The settings give the name, so the scout entered nothing.
    testWidgets('a name from the settings is no input, but a new name is', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.open(null, 'alice');
      expect(find.text('alice'), findsOneWidget);
      await driver.pressBack();
      expectClosed();

      await driver.open(null, 'alice');
      await driver.enter('scouter name', 'bob');
      await driver.pressBack();
      expect(dialog, findsOneWidget);
    });

    testWidgets('asks before it discards a new report', (tester) async {
      final driver = _FormDriver(tester, form);
      final (_, label, key) = form.counters.first;
      await driver.openNew();
      await driver.tap(find.bySemanticsLabel('Increase $label by 1'));
      await driver.pressBack();
      expect(find.text('setup'), findsOneWidget);

      for (final (leave, stay) in <(Future<void> Function(), Finder?)>[
        (driver.pressBack, find.text('keep editing')),
        (() => driver.tap(arrow), find.text('keep editing')),
        // A tap outside the dialog, and one more press on the back button.
        (driver.pressBack, null),
      ]) {
        await leave();
        expect(find.text('discard this report?'), findsOneWidget);
        if (stay != null) {
          await tester.tap(stay);
        } else {
          await tester.tapAt(const Offset(5, 5));
        }
        await tester.pumpAndSettle();
        expectOpen();
      }
      await driver.pressBack();
      await driver.pressBack();
      expectOpen();

      // Nothing is lost, and the form still works.
      await driver.finish('submit');
      expect((await driver.savedReport()).gameData[key], 1);
      expectClosed();
    });

    testWidgets('discard closes a new report and saves nothing', (
      tester,
    ) async {
      final driver = _FormDriver(tester, form);
      await driver.open();
      await driver.enter('match #', '12');
      await driver.tap(arrow);
      await tester.tap(find.text('discard'));
      await tester.pumpAndSettle();

      expectClosed();
      expect(driver.repo.saves, 0);
    });

    // Each kind of input: a setup field, a control, a note and the comments.
    testWidgets('asks for every kind of change in an edit, and not after the '
        'scout takes it back', (tester) async {
      final driver = _FormDriver(tester, form);
      final (page, toggle, _) = form.toggles.first;
      final (_, counter, _) = form.counters.first;

      Future<void> backToFirstPage() async {
        while (find.text('autonomous').evaluate().isEmpty) {
          await driver.pressBack();
        }
      }

      for (final (change, takeBack) in [
        (
          () async {
            await driver.goTo(page);
            await driver.tap(find.text(toggle));
          },
          () async {
            await driver.goTo(page);
            await driver.tap(find.text(toggle));
          },
        ),
        (
          () => driver.tap(find.bySemanticsLabel('Increase $counter by 1')),
          () => driver.tap(find.bySemanticsLabel('Decrease $counter by 1')),
        ),
        (
          () async {
            await driver.goTo('teleop');
            await driver.enter('Reason (optional)', 'battery fell out');
          },
          () async {
            await driver.goTo('teleop');
            await driver.enter('Reason (optional)', 'tipped over on the ramp');
          },
        ),
        (
          () async {
            await driver.goTo('endgame');
            await driver.enter('Comments', 'fast cycles');
          },
          () async {
            await driver.goTo('endgame');
            await driver.enter('Comments', 'played great defense');
          },
        ),
      ]) {
        await driver.openEdit(diedReport);
        await change();
        await backToFirstPage();
        await driver.pressBack();
        expect(find.text('discard your changes?'), findsOneWidget);
        await tester.tap(find.text('keep editing'));
        await tester.pumpAndSettle();
        expectOpen();

        await takeBack();
        await backToFirstPage();
        await driver.pressBack();
        expectClosed();
      }
      expect(driver.repo.saves, 0);
    });

    testWidgets('asks after each change on the setup page', (tester) async {
      final driver = _FormDriver(tester, form);
      for (final change in [
        () => driver.enter('match #', '12'),
        () => driver.enter('team #', '4198'),
        () => driver.tap(find.text('blue alliance')),
      ]) {
        await driver.open();
        await change();
        await driver.pressBack();
        expect(find.text('discard this report?'), findsOneWidget);
        await tester.tap(find.text('discard'));
        await tester.pumpAndSettle();
        expectClosed();
      }
    });

    testWidgets('waits for a save that runs', (tester) async {
      final driver = _FormDriver(tester, form);
      await driver.openNew();
      await driver.goTo('review & submit');
      final hold = driver.repo.hold = Completer<void>();
      await tester.tap(find.text('submit'));
      await tester.pump();

      for (final leave in [
        () => tester.binding.handlePopRoute(),
        () => tester.tap(arrow),
        () => tester.tap(find.text('back')),
      ]) {
        await leave();
        // Not pumpAndSettle: the save shows a spinner.
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('review & submit'), findsOneWidget);
        expect(find.text('saving…'), findsOneWidget);
        expect(dialog, findsNothing);
      }

      hold.complete();
      await tester.pumpAndSettle();
      expectClosed();
      expect(driver.repo.saves, 1);
    });
  });
}

/// Opens a form over a real route, and works its controls as a scout does.
class _FormDriver {
  _FormDriver(this.tester, this.form);

  final WidgetTester tester;
  final _Form form;
  final fake = FakeFirebaseFirestore();
  late final repo = _TestRepository(fake);
  late SharedPreferences _prefs;

  Future<void> open([MatchReport? existing, String? savedName]) async {
    SharedPreferences.setMockInitialValues({PrefKeys.scouterName: ?savedName});
    final prefs = _prefs = await SharedPreferences.getInstance();
    final event = Event(
      id: _eventId,
      name: '2026 Test Event',
      programType: form.program,
      tbaKey: '2026test',
      startDate: DateTime(2026, 7, 1),
      teamId: 'teamA',
    );
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          firestoreRepositoryProvider.overrideWithValue(repo),
          gameCatalogProvider.overrideWithValue(catalogWithStarter),
        ],
        child: MaterialApp(
          // The real theme: a banner was once illegible only in this one.
          theme: AppTheme.dark(AppTheme.brandFor(null)),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => GameForm(
                      event: event,
                      game: catalogWithStarter.games[form.gameId]!,
                      existingMatch: existing,
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tap(find.text('open'));
  }

  /// Opens a new report and completes the setup page.
  Future<void> openNew({bool blueAlliance = false}) async {
    await open();
    await enter('scouter name', 'Test Scouter');
    await enter('match #', '12');
    await enter('team #', '4198');
    if (blueAlliance) await tap(find.text('blue alliance'));
    await tap(find.text('next'));
  }

  Future<void> openEdit(MatchReport report) => open(report);

  void replaceRepository(FirestoreRepository repository) =>
      ProviderScope.containerOf(
        tester.element(find.byType(PageView)),
      ).updateOverrides([
        sharedPreferencesProvider.overrideWithValue(_prefs),
        firestoreRepositoryProvider.overrideWithValue(repository),
        gameCatalogProvider.overrideWithValue(catalogWithStarter),
      ]);

  Future<void> goTo(String page) async {
    // The form has 5 pages. The limit makes a stuck form fail, not hang.
    for (var i = 0; i < 4 && find.text(page).evaluate().isEmpty; i++) {
      await tap(find.text('next'));
    }
    expect(find.text(page), findsOneWidget);
  }

  /// Goes to the review page, then taps [button].
  Future<void> finish(String button) async {
    await goTo('review & submit');
    await tap(find.text(button));
  }

  /// Scrolls the page only. `tester.ensureVisible` also moves the PageView,
  /// which then shows a part of the next page.
  Future<void> scrollTo(Finder finder) async {
    final element = tester.element(finder);
    final page = Scrollable.maybeOf(element)?.position;
    await page?.ensureVisible(element.renderObject!);
    await tester.pump();
  }

  Future<void> tap(Finder finder) async {
    await scrollTo(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> enter(String label, String text) async {
    final field = find.widgetWithText(TextField, label);
    await scrollTo(field);
    await tester.enterText(field, text);
    await tester.pump();
  }

  Future<void> setSlider(String label, int value) async {
    final slider = find.descendant(
      of: find.ancestor(of: find.text(label), matching: find.byType(Card)),
      matching: find.byType(Slider),
    );
    await scrollTo(slider);
    // The track starts one thumb overlay (24 px) in from each edge.
    final track = tester.getRect(slider).deflate(24);
    await tester.tapAt(
      Offset(track.left + track.width * value / 5, track.center.dy),
    );
    await tester.pumpAndSettle();
  }

  /// The platform callback of a phone's back button, not a tap in the app.
  Future<void> pressBack({bool settle = true}) async {
    await tester.binding.handlePopRoute();
    await tester.pump();
    if (settle) await tester.pumpAndSettle();
  }

  Finder onTimer(Pattern text) => find.descendant(
    of: find.byType(MatchTimer),
    matching: find.textContaining(text),
  );

  Future<void> seed(MatchReport report) =>
      FirestoreRepository(fake, teamId: 'teamA').createMatch(_eventId, report);

  Future<MatchReport> savedReport() async =>
      (await repo.getMatches(_eventId)).single;

  /// The whole stored document, without the time of the last write.
  Future<Map<String, dynamic>> savedDocument() async {
    final document = (await fake.collection('matches').get()).docs.single;
    return {'id': document.id, ...document.data()}..remove('syncedAt');
  }
}
