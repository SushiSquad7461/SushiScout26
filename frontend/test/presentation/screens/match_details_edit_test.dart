import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/event.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/screens/game_form.dart';
import 'package:frontend/presentation/screens/match_details.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/games.dart';

const _eventId = 'teamA_2026test';
const _brand = TeamBrands.fallback;

/// A repository whose event read is whatever the test needs it to be.
class _EventReadRepository extends FirestoreRepository {
  final Future<Event?> Function() onGetEvent;

  _EventReadRepository(this.onGetEvent)
    : super(FakeFirebaseFirestore(), teamId: 'teamA');

  @override
  Future<Event?> getEvent(String eventId) => onGetEvent();
}

MatchReport _frcMatch() {
  return MatchReport(
    id: 'm1',
    matchId: '${_eventId}_qm1',
    matchNumber: 1,
    teamNumber: 4198,
    alliance: 'Red',
    scouterName: 'original scout',
    gameData: {'auto_fuel': 3, 'teleop_fuel': 7},
    comments: '',
    createdAt: DateTime(2026, 7, 22),
    eventId: _eventId,
    teamId: 'teamA',
    programType: 'FRC',
  );
}

void main() {
  late FakeFirebaseFirestore fake;
  late FirestoreRepository repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    fake = FakeFirebaseFirestore();
    repo = FirestoreRepository(fake, teamId: 'teamA');
    await fake.collection('events').doc(_eventId).set({
      'name': '2026 Test Event',
      'programType': 'FRC',
      'tbaKey': '2026test',
      'startDate': Timestamp.fromDate(DateTime(2026, 7, 1)),
      'teamId': 'teamA',
    });
  });

  /// Opens the details of [match] from another page, so a test can see where
  /// the scout lands afterwards.
  Future<void> openDetails(
    WidgetTester tester,
    MatchReport match, {
    FirestoreRepository? repository,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          firestoreRepositoryProvider.overrideWithValue(repository ?? repo),
          gameCatalogProvider.overrideWithValue(catalogWithStarter),
        ],
        child: MaterialApp(
          theme: AppTheme.light(_brand),
          home: BrandScope(
            brand: _brand,
            child: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => MatchDetailsScreen(match: match),
                      ),
                    ),
                    child: const Text('open details'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open details'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'saving an edit stores the report and leaves the outdated details screen',
    (tester) async {
      await repo.createMatch(_eventId, _frcMatch());
      await openDetails(tester, _frcMatch());
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      expect(find.text('edit • 2026 Test Event'), findsOneWidget);

      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('next'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('save'));
      await tester.pumpAndSettle();

      expect(find.text('open details'), findsOneWidget);
      expect(find.byType(MatchDetailsScreen), findsNothing);
      final saved = (await fake.collection('matches').doc('m1').get()).data()!;
      expect(saved['gameData'], contains('driver_skill'), reason: 'saved');
      expect(saved['eventId'], _eventId);
      expect(saved['gameData']['auto_fuel'], 3);
      expect(saved['gameData']['teleop_fuel'], 7);
    },
  );

  // The program or the game of an event can change after the match. Another form
  // would show zeros for the stored values, and then save its own keys.
  for (final (gameId, gameData, expected) in [
    ('', {'auto_fuel': 3}, 'frc-2026'),
    ('', {'hive_tips_auto': 3}, 'ftc-2026'), // stored as FRC by an old build
    ('', {'artifacts_auto': 3}, 'ftc-2026'), // a DECODE report
    (starterId, {'auto_scored': 3}, starterId),
    ('frc-2150', {'auto_x': 3}, null),
  ]) {
    testWidgets('an edit uses the form of the report ($gameId, $gameData)', (
      tester,
    ) async {
      await openDetails(
        tester,
        _frcMatch().copyWith(gameId: gameId, gameData: gameData),
      );
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();

      if (expected == null) {
        expect(find.byType(GameForm), findsNothing);
        expect(find.textContaining('does not have the form'), findsOneWidget);
        // The value is still on the screen.
        expect(find.text('auto_x'), findsOneWidget);
        return;
      }
      final form = tester.widget<GameForm>(find.byType(GameForm));
      expect(form.game.id, expected);
    });
  }

  testWidgets('leaving the wizard without a save returns to the details', (
    tester,
  ) async {
    await openDetails(tester, _frcMatch());
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    expect(find.byType(MatchDetailsScreen), findsOneWidget);
    expect((await fake.collection('matches').get()).docs, isEmpty);
  });

  // The second form would hide what the scout typed in the first one.
  testWidgets('two taps on edit open one form', (tester) async {
    final answer = Completer<Event?>();
    await openDetails(
      tester,
      _frcMatch(),
      repository: _EventReadRepository(() => answer.future),
    );
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byIcon(Icons.edit_outlined));
    answer.complete(null);
    await tester.pumpAndSettle();
    expect(find.byType(GameForm), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(GameForm), findsNothing);
  });

  testWidgets('a slow read for one report does not block another report', (
    tester,
  ) async {
    final slow = Completer<Event?>();
    final answers = [slow.future, Future<Event?>.value()];
    await openDetails(
      tester,
      _frcMatch(),
      repository: _EventReadRepository(() => answers.removeAt(0)),
    );
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pump(const Duration(seconds: 1));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.pop();
    await tester.pumpAndSettle();

    final second = _frcMatch().copyWith(id: 'm2');
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => MatchDetailsScreen(match: second),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    final form = find.byType(GameForm);
    expect(tester.widget<GameForm>(form).existingMatch!.id, 'm2');

    // The late answer must not open the form of the first report.
    slow.complete(null);
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    expect(form, findsNothing);
    expect(find.byType(MatchDetailsScreen), findsOneWidget);
  });

  testWidgets('an answer while the screen goes away opens no form', (
    tester,
  ) async {
    final answer = Completer<Event?>();
    await openDetails(
      tester,
      _frcMatch(),
      repository: _EventReadRepository(() => answer.future),
    );
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pump(const Duration(seconds: 1));
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(MatchDetailsScreen), findsOneWidget);

    answer.complete(null);
    await tester.pumpAndSettle();
    expect(find.byType(GameForm), findsNothing);
    expect(find.text('open details'), findsOneWidget);
  });

  testWidgets('edit works again after the form closes', (tester) async {
    await openDetails(tester, _frcMatch());
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      expect(find.byType(GameForm), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(GameForm), findsNothing);
    }
  });

  // The match list fills the cache, not the events, so an event can be missing
  // offline. The scout must still be able to correct the report.
  for (final (name, onGetEvent) in <(String, Future<Event?> Function())>[
    (
      'fails',
      () => Future.error(
        FirebaseException(plugin: 'cloud_firestore', code: 'unavailable'),
      ),
    ),
    ('never answers', () => Completer<Event?>().future),
    ('finds no event', () async => null),
  ]) {
    testWidgets('the wizard still opens when the event read $name', (
      tester,
    ) async {
      await openDetails(
        tester,
        _frcMatch().copyWith(
          programType: 'FTC',
          gameData: {'hive_tips_auto': 3},
        ),
        repository: _EventReadRepository(onGetEvent),
      );
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      final form = tester.widget<GameForm>(find.byType(GameForm));
      expect(form.game.id, 'ftc-2026');
      expect(form.existingMatch!.id, 'm1');
      expect(form.eventId, _eventId);
      expect(form.event.tbaKey, '2026test');
      expect(form.event.teamId, 'teamA');
    });
  }

  testWidgets(
    'tapping edit on a legacy match with no eventId shows an error instead of a broken wizard',
    (tester) async {
      await openDetails(tester, _frcMatch().copyWith(eventId: ''));
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();

      // No wizard opened — its app bar title never appears — and the scout
      // was told why. ("autonomous" isn't a safe negative check here: the
      // details screen itself has a same-named section card.)
      expect(find.textContaining('edit •'), findsNothing);
      expect(find.textContaining("Can't edit this match"), findsOneWidget);
    },
  );
}
