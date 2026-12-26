import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' show User;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/games/game.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/event.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/auth_repository.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/data/repositories/rejected_writes.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/event_providers.dart';
import 'package:frontend/presentation/screens/dashboard.dart';
import 'package:frontend/presentation/screens/game_form.dart';
import 'package:frontend/presentation/screens/match_details.dart';
import 'package:frontend/presentation/widgets/color_bar.dart';
import 'package:frontend/presentation/widgets/connection_status.dart';
import 'package:frontend/presentation/widgets/rejected_write_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/games.dart';

/// A repository whose event read is whatever the test needs it to be. Offline
/// with no cached document, Firestore throws instead of returning null.
class _EventReadRepository extends FirestoreRepository {
  final Future<Event?> Function() onGetEvent;
  final Future<List<Event>>? events;

  _EventReadRepository(this.onGetEvent, {this.events})
    : super(FakeFirebaseFirestore(), teamId: 'teamA');

  @override
  Future<List<Event>> getEvents() => events ?? super.getEvents();

  @override
  Future<Event?> getEvent(String eventId) => onGetEvent();
}

/// The server refuses each restore, because the report is gone for good.
class _NoRestoreRepository extends FirestoreRepository {
  _NoRestoreRepository(super.firestore) : super(teamId: 'teamA');

  @override
  Future<void> restoreMatch(
    String eventId,
    String matchId, {
    void Function()? onRejected,
  }) async => onRejected?.call();
}

/// A repository that counts how often the app opens the matches stream.
class _MatchesRepository extends FirestoreRepository {
  final Stream<MatchesView> Function() onWatch;
  int watches = 0;

  _MatchesRepository(this.onWatch)
    : super(FakeFirebaseFirestore(), teamId: 'teamA');

  @override
  Stream<MatchesView> watchMatchesView(String eventId) {
    watches++;
    return onWatch();
  }
}

class _FakeAuthRepository extends Fake implements AuthRepository {
  int signOuts = 0;

  @override
  Stream<User?> get authStateChanges => const Stream.empty();

  @override
  Future<void> signOut() async => signOuts++;
}

const _eventId = 'teamA_2026casj';

MatchReport _match(
  int number, {
  int team = 4198,
  Map<String, dynamic> gameData = const {'auto_fuel': 3, 'teleop_fuel': 17},
  bool isSynced = true,
  String programType = 'FRC',
}) => MatchReport(
  id: '${_eventId}_qm${number}_$team',
  matchId: '${_eventId}_qm$number',
  matchNumber: number,
  teamNumber: team,
  alliance: 'Red',
  scouterName: 'alice',
  gameData: gameData,
  createdAt: DateTime(2026, 7, 22, number),
  isSynced: isSynced,
  eventId: _eventId,
  teamId: 'teamA',
  programType: programType,
);

void main() {
  /// Shows the dashboard for team A at 2026casj. Without [matches], the list
  /// comes from the matches stream of [repo].
  Future<ProviderContainer> pumpDashboard(
    WidgetTester tester, {
    FirestoreRepository? repo,
    MatchesView? matches,
    AuthRepository? auth,
    String programType = 'FRC',
    TransitionBuilder? builder,
    GameCatalog? games,
  }) async {
    SharedPreferences.setMockInitialValues({
      PrefKeys.eventCode: '2026casj',
      PrefKeys.programType: programType,
    });
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        firestoreRepositoryProvider.overrideWithValue(
          repo ?? FirestoreRepository(FakeFirebaseFirestore(), teamId: 'teamA'),
        ),
        currentTeamIdProvider.overrideWithValue('teamA'),
        if (matches != null)
          matchesViewProvider.overrideWith((ref) => Stream.value(matches)),
        if (games != null) gameCatalogProvider.overrideWithValue(games),
        if (auth != null) authRepositoryProvider.overrideWithValue(auth),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(builder: builder, home: const DashboardScreen()),
      ),
    );
    await tester.pump();
    // Not pumpAndSettle: a loading match list shows an endless spinner.
    await tester.pump(const Duration(seconds: 1));
    return container;
  }

  const noMatches = MatchesView(matches: [], isFromCache: false);

  Stream<MatchesView> refused() => Stream.error(
    FirebaseException(plugin: 'cloud_firestore', code: 'permission-denied'),
  );

  /// Riverpod retries a failed stream for about 40 s. A test must not end
  /// while one of those timers runs.
  Future<void> finishRetries(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(seconds: 5));
    }
  }

  Future<void> openMenu(WidgetTester tester, String item) async {
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    await tester.tap(find.text(item));
    await tester.pumpAndSettle();
  }

  // If a scout's first report is rejected, the dashboard is empty and the
  // banner takes much of a small screen. The empty state must scroll then.
  testWidgets('empty state fits under a rejected-write banner', (tester) async {
    tester.view.physicalSize = const Size(412, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = await pumpDashboard(
      tester,
      matches: noMatches,
      builder: (context, child) => RejectedWriteBanner(child: child!),
    );
    container
        .read(rejectedWritesProvider.notifier)
        .add(
          RejectedWrite(
            matchId: 'teamA_2026test_qm1_7461',
            kind: MatchWriteKind.create,
            message: 'Match 1 · Team 7461 was not saved',
            retry: () {},
          ),
        );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Try again'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('start scouting', () {
    Future<void> tapStart(
      WidgetTester tester,
      Future<Event?> Function() onGetEvent, {
      String programType = 'FRC',
    }) async {
      await pumpDashboard(
        tester,
        repo: _EventReadRepository(onGetEvent),
        matches: const MatchesView(matches: [], isFromCache: true),
        programType: programType,
      );
      await tester.tap(find.text('start scouting'));
      await tester.pump();
    }

    const readFailed =
        "Couldn't load event 2026casj. Using the FRC form. "
        'You can keep scouting.';

    testWidgets('opens the form when the event read is unavailable', (
      tester,
    ) async {
      await tapStart(
        tester,
        () async => throw FirebaseException(
          plugin: 'cloud_firestore',
          code: 'unavailable',
        ),
      );
      await tester.pumpAndSettle();

      final form = tester.widget<GameForm>(find.byType(GameForm));
      expect(form.eventId, 'teamA_2026casj');
      expect(form.event.tbaKey, '2026casj');
      expect(form.event.teamId, 'teamA');
      expect(find.text(readFailed), findsOneWidget);
      expect(find.textContaining('Failed to open'), findsNothing);
    });

    testWidgets('opens the form when the event read never answers', (
      tester,
    ) async {
      await tapStart(tester, () => Completer<Event?>().future);
      expect(find.byType(GameForm), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.byType(GameForm), findsOneWidget);
      expect(find.text(readFailed), findsOneWidget);
    });

    // The first form would be under the second one, with all its input.
    testWidgets('two taps open one form', (tester) async {
      final answer = Completer<Event?>();
      await tapStart(tester, () => answer.future);
      await tester.pump(const Duration(seconds: 2));
      await tester.tap(find.text('start scouting'));
      await tester.pump();
      answer.complete(null);
      await tester.pumpAndSettle();
      expect(find.byType(GameForm), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(GameForm), findsNothing);

      await tester.tap(find.text('start scouting'));
      await tester.pumpAndSettle();
      expect(find.byType(GameForm), findsOneWidget);
    });

    testWidgets('a change of the event during the read opens the new event', (
      tester,
    ) async {
      final answer = Completer<Event?>();
      await tapStart(tester, () => answer.future);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(DashboardScreen)),
      );
      await container.read(settingsProvider.notifier).setEventCode('2026wasno');
      answer.complete(null);
      await tester.pumpAndSettle();

      final form = tester.widget<GameForm>(find.byType(GameForm));
      expect(form.eventId, 'teamA_2026wasno');
    });

    // Settings can close while the new event code is still being saved. The
    // match would otherwise go to the old event.
    testWidgets('waits for an event code that is still being saved', (
      tester,
    ) async {
      final events = Completer<List<Event>>();
      final container = await pumpDashboard(
        tester,
        repo: _EventReadRepository(() async => null, events: events.future),
        matches: noMatches,
      );
      unawaited(container.read(eventCodeSaverProvider).save('2026wasno'));
      await tester.tap(find.text('start scouting'));
      await tester.pump();
      events.complete([]);
      await tester.pumpAndSettle();

      final form = tester.widget<GameForm>(find.byType(GameForm));
      expect(form.eventId, 'teamA_2026wasno');
    });

    testWidgets("falls back to the scout's own program", (tester) async {
      await tapStart(
        tester,
        () async => throw FirebaseException(
          plugin: 'cloud_firestore',
          code: 'unavailable',
        ),
        programType: 'FTC',
      );
      await tester.pumpAndSettle();

      expect(find.byType(GameForm), findsOneWidget);
      expect(
        tester.widget<GameForm>(find.byType(GameForm)).game.id,
        GameCatalog.bundled.current('FTC').id,
      );
    });

    // Without this, one scout with the wrong setting records an FRC report at
    // an FTC event.
    testWidgets("the event's program wins over the scout's own", (
      tester,
    ) async {
      await tapStart(
        tester,
        () async => Event(
          id: _eventId,
          name: '2026casj',
          programType: 'FTC',
          tbaKey: '2026casj',
          startDate: DateTime(2026),
          teamId: 'teamA',
        ),
        programType: 'FRC',
      );
      await tester.pumpAndSettle();

      expect(find.byType(GameForm), findsOneWidget);
      expect(
        tester.widget<GameForm>(find.byType(GameForm)).game.id,
        'ftc-2026',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(PrefKeys.programType), 'FTC');
    });

    // Kickoff day: a new game is published, and no app was updated.
    for (final (name, event, expected) in [
      ('a new event gets the new game', null, starterId),
      ('an event from before the game files keeps its game', '', 'frc-2026'),
      ('an event of last season keeps its game', 'frc-2026', 'frc-2026'),
      ('an event of an unknown game opens no form', 'frc-2150', null),
    ]) {
      testWidgets('after a publish, $name', (tester) async {
        await pumpDashboard(
          tester,
          repo: _EventReadRepository(
            () async => event == null
                ? null
                : Event(
                    id: _eventId,
                    name: '2026casj',
                    programType: 'FRC',
                    tbaKey: '2026casj',
                    startDate: DateTime(2026),
                    teamId: 'teamA',
                    gameId: event,
                  ),
          ),
          matches: noMatches,
          games: catalogWithStarter,
        );
        await tester.tap(find.text('start scouting'));
        await tester.pumpAndSettle();

        if (expected == null) {
          expect(find.byType(GameForm), findsNothing);
          expect(find.textContaining('does not have the form'), findsOneWidget);
          return;
        }
        final form = tester.widget<GameForm>(find.byType(GameForm));
        expect(form.game.id, expected);
      });
    }

    testWidgets('says that a missing event is not set up yet', (tester) async {
      await tapStart(tester, () async => null);
      await tester.pumpAndSettle();

      expect(find.byType(GameForm), findsOneWidget);
      expect(
        find.text(
          "Event 2026casj isn't set up yet. The next match you save sets it "
          'up as FRC.',
        ),
        findsOneWidget,
      );
    });
  });

  group('sign out', () {
    late _FakeAuthRepository auth;

    setUp(() => auth = _FakeAuthRepository());

    Future<ProviderContainer> openSignOutDialog(
      WidgetTester tester, {
      required int rejectedCount,
      int pendingCount = 0,
    }) async {
      final container = await pumpDashboard(
        tester,
        auth: auth,
        matches: MatchesView(
          matches: [
            for (var i = 1; i <= pendingCount; i++) _match(i, isSynced: false),
          ],
          isFromCache: pendingCount > 0,
        ),
      );
      for (var i = 1; i <= rejectedCount; i++) {
        container
            .read(rejectedWritesProvider.notifier)
            .add(
              RejectedWrite(
                matchId: 'teamA_2026test_qm${i}_7461',
                kind: MatchWriteKind.create,
                message: 'Match $i · Team 7461 was not saved',
                retry: () {},
              ),
            );
      }

      await openMenu(tester, 'sign out');
      expect(find.byType(AlertDialog), findsOneWidget);
      return container;
    }

    // On a shared tablet the next scout sees the banner and can discard the
    // only copy of these reports.
    testWidgets('warns while rejected saves are waiting', (tester) async {
      await openSignOutDialog(tester, rejectedCount: 2);

      expect(find.textContaining('2 changes were not saved'), findsOneWidget);
    });

    testWidgets('signs out without a warning when all is uploaded', (
      tester,
    ) async {
      await openSignOutDialog(tester, rejectedCount: 0);

      expect(
        find.text('You will need to sign in again to access your team data.'),
        findsOneWidget,
      );
      expect(auth.signOuts, 0);
      await tester.tap(find.widgetWithText(FilledButton, 'sign out'));
      await tester.pumpAndSettle();
      expect(auth.signOuts, 1);
    });

    // Firestore keeps its offline write queue per user, so these reports do
    // not upload while somebody else is signed in.
    testWidgets('warns while reports wait to upload', (tester) async {
      await openSignOutDialog(tester, rejectedCount: 0, pendingCount: 2);

      expect(
        find.textContaining(
          '2 reports are still waiting to upload. If you sign out now, they '
          'stay on this device until you sign in here again. Wait for the '
          'upload first, or sign back in on this device later.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('not saved'), findsNothing);
    });

    testWidgets('uses the singular for one waiting report', (tester) async {
      await openSignOutDialog(tester, rejectedCount: 0, pendingCount: 1);

      expect(
        find.textContaining(
          '1 report is still waiting to upload. If you sign out now, it '
          'stays on this device',
        ),
        findsOneWidget,
      );
    });

    testWidgets('shows both warnings when both apply', (tester) async {
      await openSignOutDialog(tester, rejectedCount: 1, pendingCount: 3);

      expect(find.textContaining('1 change was not saved'), findsOneWidget);
      expect(
        find.textContaining('3 reports are still waiting to upload'),
        findsOneWidget,
      );
    });

    testWidgets('cancel stays signed in and keeps the rejected saves', (
      tester,
    ) async {
      final container = await openSignOutDialog(tester, rejectedCount: 1);

      expect(find.textContaining('1 change was not saved'), findsOneWidget);
      await tester.tap(find.text('cancel'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(container.read(rejectedWritesProvider), hasLength(1));
      expect(auth.signOuts, 0);
    });
  });

  group('match list', () {
    testWidgets('shows the numbers and the upload state of each report', (
      tester,
    ) async {
      await pumpDashboard(
        tester,
        matches: MatchesView(
          matches: [
            _match(1, team: 254),
            _match(
              2,
              team: 19458,
              programType: 'FTC',
              gameData: const {'hive_tips_auto': 4, 'hive_tips_teleop': 21},
              isSynced: false,
            ),
          ],
          isFromCache: false,
        ),
      );

      for (final (title, summary, synced) in [
        ('q1 • team 254', 'auto 3 · tele 17', true),
        ('q2 • team 19458', 'hive tips: auto 4 · tele 21', false),
      ]) {
        final card = find.widgetWithText(Card, title);
        expect(
          find.descendant(of: card, matching: find.text(summary)),
          findsOneWidget,
        );
        expect(
          tester
              .widget<SyncSquare>(
                find.descendant(of: card, matching: find.byType(SyncSquare)),
              )
              .synced,
          synced,
          reason: title,
        );
      }
    });

    testWidgets('a tap opens that report', (tester) async {
      await pumpDashboard(
        tester,
        matches: MatchesView(
          matches: [_match(1, team: 254), _match(2, team: 971)],
          isFromCache: false,
        ),
      );
      await tester.tap(find.text('q2 • team 971'));
      await tester.pumpAndSettle();

      final details = tester.widget<MatchDetailsScreen>(
        find.byType(MatchDetailsScreen),
      );
      expect(details.match.teamNumber, 971);
    });

    // The list, the bar and the count must agree, and each extra listener
    // costs Firestore reads.
    testWidgets('opens the matches stream only once', (tester) async {
      final repo = _MatchesRepository(
        () =>
            Stream.value(MatchesView(matches: [_match(1)], isFromCache: true)),
      );
      await pumpDashboard(tester, repo: repo);

      expect(find.text('q1 • team 4198'), findsOneWidget);
      expect(find.text('Offline — showing saved data'), findsOneWidget);
      expect(find.text('1 synced'), findsOneWidget);
      expect(repo.watches, 1);
    });

    // "no matches yet" would tell the scout that the reports are gone.
    testWidgets('a list that still loads does not look empty', (tester) async {
      await pumpDashboard(
        tester,
        repo: _MatchesRepository(() => const Stream.empty()),
      );

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('no matches yet'), findsNothing);
    });

    testWidgets('a failed list shows an error, and a pull loads it again', (
      tester,
    ) async {
      var online = false;
      await pumpDashboard(
        tester,
        repo: _MatchesRepository(
          () => online
              ? Stream.value(
                  MatchesView(matches: [_match(1)], isFromCache: false),
                )
              : refused(),
        ),
      );
      // Riverpod retries for about 40 s. The scout must not wait that long.
      for (var i = 0; i < 12; i++) {
        expect(find.text('Error loading matches'), findsOneWidget);
        expect(find.textContaining("don't have permission"), findsOneWidget);
        expect(find.textContaining('cloud_firestore'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('no matches yet'), findsNothing);
        await tester.pump(const Duration(seconds: 5));
      }

      online = true;
      await tester.fling(
        find.text('Error loading matches'),
        const Offset(0, 400),
        1000,
      );
      await tester.pumpAndSettle();
      expect(find.text('Error loading matches'), findsNothing);
      expect(find.text('q1 • team 4198'), findsOneWidget);
    });

    testWidgets('a pull on a stream that fails stops its spinner', (
      tester,
    ) async {
      var online = true;
      await pumpDashboard(
        tester,
        repo: _MatchesRepository(
          () => online
              ? Stream.value(
                  MatchesView(matches: [_match(1)], isFromCache: false),
                )
              : refused(),
        ),
      );
      online = false;

      Future<void> pull(String text) async {
        await tester.fling(find.text(text), const Offset(0, 400), 1000);
        await tester.pump(const Duration(seconds: 1)); // the pull settles
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      }

      await pull('q1 • team 4198');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(RefreshProgressIndicator), findsNothing);
      expect(find.text('Error loading matches'), findsOneWidget);

      // The same error again gives no new state, so this one takes longer.
      await pull('Error loading matches');
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(RefreshProgressIndicator), findsNothing);

      // When the retries end, the error must not escape from the pull.
      await finishRetries(tester);
      expect(tester.takeException(), isNull);
    });
  });

  group('trash', () {
    late FakeFirebaseFirestore fake;

    setUp(() => fake = FakeFirebaseFirestore());

    Future<Map<String, Object?>> trashed() async => {
      for (final doc in (await fake.collection('matches').get()).docs)
        doc.id: doc.data()['isDeleted'],
    };

    Future<void> longPress(
      WidgetTester tester,
      String title, {
      FirestoreRepository? repo,
    }) async {
      for (final match in [_match(1, team: 254), _match(2, team: 971)]) {
        await fake.collection('matches').doc(match.id).set(match.toFirestore());
      }
      await pumpDashboard(
        tester,
        repo: repo ?? FirestoreRepository(fake, teamId: 'teamA'),
      );
      await tester.longPress(find.text(title));
      await tester.pumpAndSettle();
    }

    testWidgets('moves only the chosen report, and undo puts it back', (
      tester,
    ) async {
      await longPress(tester, 'q2 • team 971');
      expect(find.text('Q2 • Team 971'), findsOneWidget);
      await tester.tap(find.text('Move to Trash'));
      await tester.pumpAndSettle();

      expect(await trashed(), {
        '${_eventId}_qm1_254': false,
        '${_eventId}_qm2_971': true,
      });
      expect(find.text('q2 • team 971'), findsNothing);
      expect(find.text('q1 • team 254'), findsOneWidget);

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect((await trashed()).values, everyElement(isFalse));
      expect(find.text('q2 • team 971'), findsOneWidget);
    });

    // By default, Flutter keeps a bar with a button until somebody closes it.
    testWidgets('the undo bar goes away without a tap', (tester) async {
      await longPress(tester, 'q2 • team 971');
      await tester.tap(find.text('Move to Trash'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('Undo'), findsOneWidget);

      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect((await trashed())['${_eventId}_qm2_971'], isTrue);
    });

    testWidgets('an undo that the server refuses says so', (tester) async {
      await longPress(
        tester,
        'q2 • team 971',
        repo: _NoRestoreRepository(fake),
      );
      await tester.tap(find.text('Move to Trash'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();

      expect(find.textContaining("Couldn't undo"), findsOneWidget);
    });

    // A teammate's change makes the list shorter, and the card goes away.
    group('when the card goes away while its menu is open', () {
      Future<void> openMenuThenLoseCard(WidgetTester tester) async {
        await longPress(tester, 'q1 • team 254'); // the last card
        await fake.collection('matches').doc('${_eventId}_qm2_971').delete();
        await tester.pumpAndSettle();
        expect(find.text('q2 • team 971'), findsNothing);
      }

      testWidgets('"Move to Trash" still works', (tester) async {
        await openMenuThenLoseCard(tester);
        await tester.tap(find.text('Move to Trash'));
        await tester.pumpAndSettle();

        expect(await trashed(), {'${_eventId}_qm1_254': true});
        expect(find.text('Match moved to trash'), findsOneWidget);
      });

      testWidgets('"view details" still works', (tester) async {
        await openMenuThenLoseCard(tester);
        await tester.tap(find.text('view details'));
        await tester.pumpAndSettle();

        final details = tester.widget<MatchDetailsScreen>(
          find.byType(MatchDetailsScreen),
        );
        expect(details.match.teamNumber, 254);
      });
    });

    testWidgets('a trashed report is in the trash screen', (tester) async {
      await longPress(tester, 'q2 • team 971');
      await tester.tap(find.text('Move to Trash'));
      await tester.pumpAndSettle();
      await openMenu(tester, 'trash');

      expect(find.text('Team 971'), findsOneWidget);
      expect(find.text('Team 254'), findsNothing);
    });
  });

  testWidgets('search covers the reports in the list', (tester) async {
    await pumpDashboard(
      tester,
      matches: MatchesView(
        matches: [_match(1, team: 254), _match(2, team: 971)],
        isFromCache: false,
      ),
    );
    await openMenu(tester, 'search matches');
    await tester.enterText(find.byType(TextField), '971');
    await tester.pumpAndSettle();

    expect(find.text('Team 971'), findsOneWidget);
    expect(find.text('Team 254'), findsNothing);
  });

  // The provider keeps the reports of the event before while the next list
  // loads, and after it failed.
  group('after a change of the event', () {
    const didNotLoad =
        'The match list did not load. Pull down on the list to try again.';

    /// Loads one report of 2026casj, then changes to an event whose list is
    /// [next].
    Future<void> changeEvent(
      WidgetTester tester,
      Stream<MatchesView> Function() next,
    ) async {
      var matches = () =>
          Stream.value(MatchesView(matches: [_match(1)], isFromCache: false));
      final container = await pumpDashboard(
        tester,
        repo: _MatchesRepository(() => matches()),
      );
      expect(find.text('q1 • team 4198'), findsOneWidget);
      matches = next;
      await container.read(settingsProvider.notifier).setEventCode('2026wasno');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    /// Not [openMenu]: a list that loads shows an endless spinner.
    Future<void> tapInMenu(WidgetTester tester, String item) async {
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text(item));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    for (final (state, next) in [
      ('loads', () => const Stream<MatchesView>.empty()),
      ('failed', refused),
    ]) {
      testWidgets('export does not use the old reports while the list $state', (
        tester,
      ) async {
        await changeEvent(tester, next);
        await tapInMenu(tester, 'export');

        expect(find.text('export as csv'), findsNothing);
        expect(find.text(didNotLoad), findsOneWidget);
        await finishRetries(tester);
      });

      testWidgets('search does not use the old reports while the list $state', (
        tester,
      ) async {
        await changeEvent(tester, next);
        await tapInMenu(tester, 'search matches');

        expect(find.text('Team 4198'), findsNothing);
        expect(find.text(didNotLoad), findsOneWidget);
        await finishRetries(tester);
      });
    }

    testWidgets('an empty list has nothing to export', (tester) async {
      await changeEvent(tester, () => Stream.value(noMatches));
      await tapInMenu(tester, 'export');

      expect(find.text('No matches to export.'), findsOneWidget);
    });
  });

  // export_service_share_test.dart checks the files. Here the device refuses
  // the temporary file, so no test writes to the disk. The message names the
  // exporter that ran.
  group('export', () {
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

    testWidgets('says that there is nothing to export', (tester) async {
      await pumpDashboard(tester, matches: noMatches);
      await openMenu(tester, 'export');

      expect(find.text('No matches to export.'), findsOneWidget);
      expect(find.text('export as csv'), findsNothing);
    });

    // The list on the device is still correct, only not up to date.
    testWidgets('still offers the reports when the stream fails later', (
      tester,
    ) async {
      await pumpDashboard(
        tester,
        repo: _MatchesRepository(() async* {
          yield MatchesView(matches: [_match(1)], isFromCache: false);
          yield* refused();
        }),
      );
      expect(find.text('Error loading matches'), findsOneWidget);
      await openMenu(tester, 'export');

      expect(find.text('export as csv'), findsOneWidget);
      await finishRetries(tester);
    });

    for (final (item, message) in [
      ('export as csv', 'CSV export failed'),
      ('export as excel', 'Excel export failed'),
      ('export as pdf', 'PDF export failed'),
    ]) {
      testWidgets('$item tells the scout when it fails', (tester) async {
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          pathChannel,
          (_) async => throw PlatformException(code: 'disk full'),
        );
        addTearDown(
          () => messenger.setMockMethodCallHandler(pathChannel, null),
        );
        await pumpDashboard(
          tester,
          matches: MatchesView(matches: [_match(1)], isFromCache: false),
        );
        await openMenu(tester, 'export');
        await tester.tap(find.text(item));
        await tester.pumpAndSettle();

        expect(
          find.text(
            '$message: Storage error. Please free up space and try again.',
          ),
          findsOneWidget,
        );
      });
    }
  });
}
