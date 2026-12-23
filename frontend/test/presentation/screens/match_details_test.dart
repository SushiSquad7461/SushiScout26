import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/presentation/screens/match_details.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';

const _brand = TeamBrands.fallback;

Future<void> _show(
  WidgetTester tester,
  String program,
  Map<String, dynamic> gameData, {
  bool isSynced = false,
  String comments = '',
}) async {
  // Tall enough to build every section.
  tester.view.physicalSize = const Size(800, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: AppTheme.light(_brand),
        home: BrandScope(
          brand: _brand,
          child: MatchDetailsScreen(
            match: MatchReport(
              id: 'm1',
              matchId: 'e_qm1',
              matchNumber: 1,
              teamNumber: 4198,
              alliance: 'Red',
              scouterName: 'scout',
              gameData: gameData,
              comments: comments,
              isSynced: isSynced,
              createdAt: DateTime(2026, 7, 22),
              eventId: 'teamA_e',
              teamId: 'teamA',
              programType: program,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

/// The number of filled squares in the rating row with this [label].
int _rating(WidgetTester tester, String label) {
  final row = find.ancestor(of: find.text(label), matching: find.byType(Row));
  return tester
      .widgetList<DecoratedBox>(
        find.descendant(of: row.first, matching: find.byType(DecoratedBox)),
      )
      .where((box) => (box.decoration as BoxDecoration).border == null)
      .length;
}

/// Finds [value] in the same row as [label].
Finder _value(String label, String value) => find.descendant(
  of: find.ancestor(of: find.text(label), matching: find.byType(Row)).first,
  matching: find.text(value),
);

/// Every label and value on the screen, in order. A label can repeat, such as
/// "Fuel Scored" in the autonomous and in the teleop section.
List<(String, String)> _rows(WidgetTester tester, Set<String> labels) {
  final texts = [
    for (final text in tester.widgetList<Text>(find.byType(Text))) text.data!,
  ];
  return [
    for (var i = 0; i < texts.length - 1; i++)
      if (labels.contains(texts[i])) (texts[i], texts[i + 1]),
  ];
}

const _shared = {
  'defense_rating': 4,
  'defense_cause': 'broke',
  'drivetrain_speed': 3,
  'intake_speed': 2,
  'shooter_speed': 5,
  'robot_died': true,
  'died_at_seconds': 95,
  'died_reason':
      'the battery came loose after a hard hit from the blue alliance',
};

void main() {
  for (final (program, extra) in [
    ('FRC', {'auto_fuel': 3, 'driver_skill': 1}),
    ('FTC', {'hive_tips_auto': 3, 'driver_quality': 1.0}),
  ]) {
    final driver = program == 'FRC' ? 'Driver Skill' : 'Driver Quality';

    group(program, () {
      testWidgets('shows every rating, the cause, and why the robot died', (
        tester,
      ) async {
        await _show(tester, program, {..._shared, ...extra});

        expect(_rating(tester, 'Defense Rating'), 4);
        expect(_rating(tester, driver), 1);
        expect(_rating(tester, 'Drivetrain Speed'), 3);
        expect(_rating(tester, 'Intake Speed'), 2);
        expect(_rating(tester, 'Shooter Speed'), 5);
        expect(_value('Defense Cause', 'Robot Broke'), findsOneWidget);
        expect(_value('Died At', '1:35'), findsOneWidget);
        expect(
          _value('Reason', _shared['died_reason']! as String),
          findsOneWidget,
        );
      });

      testWidgets('hides values that were never recorded', (tester) async {
        await _show(tester, program, {
          extra.keys.first: 3,
          'robot_died': true,
          'defense_cause': null,
          'died_at_seconds': null,
          'died_reason': '',
        });

        for (final label in [
          'Defense Rating',
          driver,
          'Drivetrain Speed',
          'Intake Speed',
          'Shooter Speed',
          'Defense Cause',
          'Died At',
          'Reason',
          'performance',
        ]) {
          expect(find.text(label), findsNothing, reason: label);
        }
        expect(find.textContaining('Robot Died'), findsOneWidget);
      });

      testWidgets('a recorded zero is shown', (tester) async {
        await _show(tester, program, {
          ...extra,
          'intake_speed': 0,
          'robot_died': true,
          'died_at_seconds': 0,
        });

        expect(_rating(tester, 'Intake Speed'), 0);
        expect(_value('Died At', '0:00'), findsOneWidget);
      });

      testWidgets('names a strategic cause', (tester) async {
        await _show(tester, program, {
          ...extra,
          'defense_rating': 1,
          'defense_cause': 'strategic',
        });
        expect(_value('Defense Cause', 'Strategic'), findsOneWidget);
      });
    });
  }

  // Each value differs from the one next to it, so a swapped key shows.
  for (final (program, gameData, expected) in [
    (
      'FRC',
      {
        'auto_fuel': 3,
        'auto_tower_l1': true,
        'teleop_fuel': 17,
        'teleop_tower_level': 2,
        'trench_traverse': true,
        'bump_traverse': false,
        'shooting_range_close': false,
        'shooting_range_mid': true,
        'shooting_range_far': false,
      },
      [
        ('Fuel Scored', '3'),
        ('L1 Hang', 'Yes'),
        ('Fuel Scored', '17'),
        ('Climb Level', 'Level 2'),
        ('Trench Traverse', 'Yes'),
        ('Bump Traverse', 'No'),
        ('Close Range', 'No'),
        ('Mid Range', 'Yes'),
        ('Far Range', 'No'),
      ],
    ),
    (
      'FTC',
      {
        'leave': true,
        'hive_tips_auto': 3,
        'hive_tips_teleop': 17,
        'flower_score': true,
        'flower_descore': false,
        'pollen_shooter': true,
        'nectar_shooter': false,
        'park': true,
      },
      [
        ('Leave', 'Yes'),
        ('Hive Tips', '3'),
        ('Hive Tips', '17'),
        ('Can Score Flowers', 'Yes'),
        ('Can Descore Flowers', 'No'),
        ('Pollen Shooter', 'Yes'),
        ('Nectar Shooter', 'No'),
        ('Park', 'Yes'),
      ],
    ),
  ]) {
    testWidgets('$program: each value is next to its own label', (
      tester,
    ) async {
      await _show(tester, program, gameData, comments: 'strong defense');

      expect(
        _rows(tester, {for (final (label, _) in expected) label}),
        expected,
      );
      expect(find.text('strong defense'), findsOneWidget);
    });
  }

  // The app writes the right types, but an edit in the Firebase console can
  // store text.
  testWidgets('a value with a wrong type does not break the screen', (
    tester,
  ) async {
    await _show(tester, 'FRC', const {
      'auto_fuel': '12',
      'auto_tower_l1': 'true',
      'trench_traverse': 'yes',
      'shooting_range_mid': 1,
    });

    expect(_rows(tester, {'L1 Hang', 'Trench Traverse', 'Mid Range'}), [
      ('L1 Hang', 'Yes'),
      ('Trench Traverse', 'No'),
      ('Mid Range', 'No'),
    ]);
  });

  testWidgets('says if the report is still only on this device', (
    tester,
  ) async {
    await _show(tester, 'FRC', const {}, isSynced: false);
    expect(find.text('local'), findsOneWidget);
    expect(find.text('synced'), findsNothing);

    await _show(tester, 'FRC', const {}, isSynced: true);
    expect(find.text('synced'), findsOneWidget);
    expect(find.text('local'), findsNothing);
  });
}
