import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/screens/game_form.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/screens/dashboard.dart';
import 'package:frontend/presentation/widgets/connection_status.dart';
import 'package:frontend/presentation/widgets/scouting_form_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/games.dart';

const _eventId = 'teamA_2026casj';

/// Both forms share the rules for a new report, so every test runs on both.
/// The forms open from the real dashboard, over the real matches stream.
void main() {
  for (final program in ['FRC', 'FTC']) {
    group(program, () => _newReportTests(program));
  }
}

void _newReportTests(String program) {
  late FakeFirebaseFirestore fake;

  setUp(() {
    fake = FakeFirebaseFirestore();
    SharedPreferences.setMockInitialValues({
      PrefKeys.eventCode: '2026casj',
      PrefKeys.scouterName: 'bob',
      PrefKeys.programType: program,
    });
  });

  Future<void> seedReport({
    int match = 7,
    int team = 254,
    String scouter = 'alice',
    String? id,
    bool isDeleted = false,
    DateTime? createdAt,
  }) => fake
      .collection('matches')
      .doc(id ?? '${_eventId}_qm${match}_$team')
      .set(
        MatchReport(
          id: '',
          matchId: '${_eventId}_qm$match',
          matchNumber: match,
          teamNumber: team,
          alliance: 'Red',
          scouterName: scouter,
          gameData: const {},
          createdAt: createdAt ?? DateTime(2026, 7, 22),
          isDeleted: isDeleted,
          eventId: _eventId,
          teamId: 'teamA',
          programType: program,
        ).toFirestore(),
      );

  Future<Map<String, Map<String, dynamic>>> reports() async => {
    for (final doc in (await fake.collection('matches').get()).docs)
      doc.id: doc.data(),
  };

  Future<void> pumpApp(
    WidgetTester tester, {
    Stream<MatchesView> Function()? matchesView,
  }) async {
    await fake.collection('events').doc(_eventId).set({
      'name': '2026casj',
      'programType': program,
      'tbaKey': '2026casj',
      'startDate': Timestamp.fromDate(DateTime(2026)),
      'teamId': 'teamA',
    });
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          firestoreRepositoryProvider.overrideWithValue(
            FirestoreRepository(fake, teamId: 'teamA'),
          ),
          currentTeamIdProvider.overrideWithValue('teamA'),
          if (matchesView != null)
            matchesViewProvider.overrideWith((ref) => matchesView()),
        ],
        child: const MaterialApp(home: DashboardScreen()),
      ),
    );
    // Not pumpAndSettle: a loading match list shows an endless spinner.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> enterNumbers(
    WidgetTester tester, {
    required String match,
    required String team,
  }) async {
    await tester.enterText(
      find.widgetWithText(TextFormField, 'match #'),
      match,
    );
    await tester.enterText(find.widgetWithText(TextFormField, 'team #'), team);
    await tester.tap(find.text('next'));
    await tester.pumpAndSettle();
  }

  Future<void> openForm(
    WidgetTester tester, {
    required String match,
    required String team,
    Stream<MatchesView> Function()? matchesView,
  }) async {
    await pumpApp(tester, matchesView: matchesView);
    await tester.tap(find.text('start scouting'));
    await tester.pumpAndSettle();
    await enterNumbers(tester, match: match, team: team);
  }

  Future<void> goToReview(WidgetTester tester) async {
    while (find.text('review & submit').evaluate().isEmpty) {
      await tester.tap(find.text('next'));
      await tester.pumpAndSettle();
    }
  }

  Future<void> submit(WidgetTester tester) async {
    await tester.tap(find.text('submit'));
    await tester.pumpAndSettle();
  }

  final dialog = find.byType(AlertDialog);

  group('duplicate report', () {
    testWidgets('warns on the setup page, before the match', (tester) async {
      await seedReport();
      await openForm(tester, match: '07', team: '0254');

      expect(find.text('already scouted'), findsOneWidget);
      expect(
        find.text(
          'alice already saved a report for match 7, team 254. If you '
          'continue, your report replaces it.\n\n'
          'Check the match and team numbers first.',
        ),
        findsOneWidget,
      );
      // The match clock must not run while the scout fixes a typo.
      expect(find.text('pre-match'), findsOneWidget);

      await tester.tap(find.text('fix the numbers'));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(find.text('setup'), findsOneWidget);
      expect(find.text('pre-match'), findsOneWidget);

      await enterNumbers(tester, match: '8', team: '254');
      expect(dialog, findsNothing);
      expect(find.text('autonomous'), findsOneWidget);
      expect(find.text('pre-match'), findsNothing);
    });

    testWidgets('two quick taps on next open one dialog', (tester) async {
      await seedReport();
      await openForm(tester, match: '7', team: '254');
      await tester.tap(find.text('fix the numbers'));
      await tester.pumpAndSettle();

      // The second tap comes before the dialog can cover the button.
      await tester.tap(find.text('next'));
      await tester.tap(find.text('next'));
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);

      // Neither tap may leave the button locked.
      await tester.tap(find.text('fix the numbers'));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      await enterNumbers(tester, match: '8', team: '254');
      expect(find.text('autonomous'), findsOneWidget);
    });

    testWidgets('a tap outside the dialog replaces nothing', (tester) async {
      await seedReport();
      await openForm(tester, match: '7', team: '254');
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();

      expect(dialog, findsNothing);
      expect(find.text('setup'), findsOneWidget);
    });

    testWidgets('replaces after one yes, and does not ask twice', (
      tester,
    ) async {
      await seedReport();
      await openForm(tester, match: '7', team: '254');
      await tester.tap(find.text('replace report'));
      await tester.pumpAndSettle();
      expect(find.text('autonomous'), findsOneWidget);

      await goToReview(tester);
      await submit(tester);

      expect(dialog, findsNothing);
      final saved = await reports();
      expect(saved.keys, ['${_eventId}_qm7_254']);
      expect(saved.values.single['scouterName'], 'bob');
    });

    testWidgets("catches a teammate's report that arrives later", (
      tester,
    ) async {
      await openForm(tester, match: '7', team: '254');
      expect(dialog, findsNothing);
      await seedReport(scouter: 'carol');
      await goToReview(tester);
      await submit(tester);

      expect(
        find.textContaining('carol already saved a report for match 7'),
        findsOneWidget,
      );
      await tester.tap(find.text('fix the numbers'));
      await tester.pumpAndSettle();
      expect((await reports()).values.single['scouterName'], 'carol');
      expect(find.text('setup'), findsOneWidget);

      // Everything the scout recorded is still there for the right numbers.
      await enterNumbers(tester, match: '7', team: '971');
      await goToReview(tester);
      await submit(tester);
      expect((await reports()).keys, [
        '${_eventId}_qm7_254',
        '${_eventId}_qm7_971',
      ]);
    });

    testWidgets('asks again when a different report took its place', (
      tester,
    ) async {
      await seedReport();
      await openForm(tester, match: '7', team: '254');
      await tester.tap(find.text('replace report'));
      await tester.pumpAndSettle();
      await seedReport(scouter: 'carol', createdAt: DateTime(2026, 7, 23));
      await goToReview(tester);
      await submit(tester);

      expect(find.textContaining('carol already saved'), findsOneWidget);
    });

    testWidgets('names nobody when the old report has no name', (tester) async {
      await seedReport(scouter: ' ');
      await openForm(tester, match: '7', team: '254');

      expect(
        find.textContaining('Another scout already saved a report'),
        findsOneWidget,
      );
    });

    testWidgets('ignores other matches, other teams and the trash', (
      tester,
    ) async {
      await seedReport(match: 8);
      await seedReport(team: 971);
      await seedReport(isDeleted: true);
      await openForm(tester, match: '7', team: '254');

      expect(dialog, findsNothing);
      expect(find.text('autonomous'), findsOneWidget);
    });

    testWidgets('never blocks a save while the match list loads', (
      tester,
    ) async {
      await seedReport();
      await openForm(
        tester,
        match: '7',
        team: '254',
        matchesView: () => const Stream.empty(),
      );
      await goToReview(tester);
      await tester.tap(find.text('submit'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(dialog, findsNothing);
      expect((await reports()).values.single['scouterName'], 'bob');
    });

    testWidgets('never blocks a save when the match list failed', (
      tester,
    ) async {
      await seedReport();
      await openForm(
        tester,
        match: '7',
        team: '254',
        matchesView: () => Stream.error(StateError('denied')),
      );
      await goToReview(tester);
      await submit(tester);

      expect(dialog, findsNothing);
      expect((await reports()).values.single['scouterName'], 'bob');
    });

    // An older build put the typed text into the id, so the new report does
    // not overwrite that document by itself.
    testWidgets('moves a replaced report with an old id to the trash', (
      tester,
    ) async {
      await seedReport(id: '${_eventId}_qm07_0254');
      await openForm(tester, match: '7', team: '254');
      await tester.tap(find.text('replace report'));
      await tester.pumpAndSettle();
      await goToReview(tester);
      await submit(tester);

      final saved = await reports();
      expect(saved['${_eventId}_qm07_0254']!['isDeleted'], isTrue);
      expect(saved['${_eventId}_qm7_254']!['isDeleted'], isFalse);
      expect(saved['${_eventId}_qm7_254']!['scouterName'], 'bob');
    });
  });

  group('document id', () {
    testWidgets('ignores leading zeros', (tester) async {
      await openForm(tester, match: '07', team: '0254');
      await goToReview(tester);
      expect(find.text('Team 254'), findsOneWidget);
      await submit(tester);

      final saved = await reports();
      expect(saved.keys, ['${_eventId}_qm7_254']);
      expect(saved.values.single['matchId'], '${_eventId}_qm7');
      expect(saved.values.single['matchNumber'], 7);
      expect(saved.values.single['teamNumber'], 254);
    });

    testWidgets('an edit keeps an old id that has leading zeros', (
      tester,
    ) async {
      const oldId = '${_eventId}_qm07_0254';
      await seedReport(id: oldId);
      await pumpApp(tester);
      final repo = FirestoreRepository(fake, teamId: 'teamA');
      final event = (await repo.getEvent(_eventId))!;
      final match = (await repo.getMatches(_eventId)).single;
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(
            MaterialPageRoute<void>(
              builder: (_) =>
                  GameForm(event: event, game: frcGame, existingMatch: match),
            ),
          );
      await tester.pumpAndSettle();
      expect(find.byType(ScoutingLockedMatchBanner), findsOneWidget);
      await goToReview(tester);
      await tester.tap(find.text('save'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect((await reports()).keys, [oldId]);
    });
  });
}
