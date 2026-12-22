import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/factories/scouting_form_factory.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/screens/dashboard.dart';
import 'package:frontend/presentation/widgets/scouting_form_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  Future<void> pumpApp(WidgetTester tester) async {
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
        ],
        child: const MaterialApp(home: DashboardScreen()),
      ),
    );
    await tester.pumpAndSettle();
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
  }) async {
    await pumpApp(tester);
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
                  ScoutingFormFactory.create(event, existingMatch: match),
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
