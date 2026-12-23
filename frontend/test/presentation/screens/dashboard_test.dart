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
import 'package:frontend/data/repositories/rejected_writes.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/event_providers.dart';
import 'package:frontend/presentation/screens/dashboard.dart';
import 'package:frontend/presentation/screens/frc_rebuilt_form.dart';
import 'package:frontend/presentation/screens/ftc_biobuzz_form.dart';
import 'package:frontend/presentation/widgets/connection_status.dart';
import 'package:frontend/presentation/widgets/rejected_write_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

void main() {
  testWidgets('shows "start scouting" as the primary action label', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final fake = FakeFirebaseFirestore();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          firestoreRepositoryProvider.overrideWithValue(
            FirestoreRepository(fake, teamId: 'teamA'),
          ),
          currentTeamIdProvider.overrideWithValue('teamA'),
          currentEventIdProvider.overrideWithValue('teamA_2026test'),
          matchesViewProvider.overrideWith(
            (ref) => Stream.value(
              const MatchesView(matches: [], isFromCache: false),
            ),
          ),
        ],
        child: const MaterialApp(home: DashboardScreen()),
      ),
    );
    await tester.pump();

    expect(find.text('start scouting'), findsOneWidget);
    expect(find.text('scout match'), findsNothing);
  });

  // If a scout's first report is rejected, the dashboard is empty and the
  // banner takes much of a small screen. The empty state must scroll then.
  testWidgets('empty state fits under a rejected-write banner', (tester) async {
    tester.view.physicalSize = const Size(412, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        firestoreRepositoryProvider.overrideWithValue(
          FirestoreRepository(FakeFirebaseFirestore(), teamId: 'teamA'),
        ),
        currentTeamIdProvider.overrideWithValue('teamA'),
        currentEventIdProvider.overrideWithValue('teamA_2026test'),
        matchesViewProvider.overrideWith(
          (ref) =>
              Stream.value(const MatchesView(matches: [], isFromCache: false)),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => RejectedWriteBanner(child: child!),
          home: const DashboardScreen(),
        ),
      ),
    );
    await tester.pump();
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
      SharedPreferences.setMockInitialValues({
        PrefKeys.eventCode: '2026casj',
        PrefKeys.programType: programType,
      });
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            firestoreRepositoryProvider.overrideWithValue(
              _EventReadRepository(onGetEvent),
            ),
            currentTeamIdProvider.overrideWithValue('teamA'),
            matchesViewProvider.overrideWith(
              (ref) => Stream.value(
                const MatchesView(matches: [], isFromCache: true),
              ),
            ),
          ],
          child: const MaterialApp(home: DashboardScreen()),
        ),
      );
      await tester.pump();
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

      final form = tester.widget<FrcRebuiltForm>(find.byType(FrcRebuiltForm));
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
      expect(find.byType(FrcRebuiltForm), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      expect(find.byType(FrcRebuiltForm), findsOneWidget);
      expect(find.text(readFailed), findsOneWidget);
    });

    // Settings can close while the new event code is still being saved. The
    // match would otherwise go to the old event.
    testWidgets('waits for an event code that is still being saved', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({PrefKeys.eventCode: '2026casj'});
      final prefs = await SharedPreferences.getInstance();
      final events = Completer<List<Event>>();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          firestoreRepositoryProvider.overrideWithValue(
            _EventReadRepository(() async => null, events: events.future),
          ),
          currentTeamIdProvider.overrideWithValue('teamA'),
          matchesViewProvider.overrideWith(
            (ref) => Stream.value(
              const MatchesView(matches: [], isFromCache: false),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: DashboardScreen()),
        ),
      );
      await tester.pump();
      unawaited(container.read(eventCodeSaverProvider).save('2026wasno'));
      await tester.tap(find.text('start scouting'));
      await tester.pump();
      events.complete([]);
      await tester.pumpAndSettle();

      final form = tester.widget<FrcRebuiltForm>(find.byType(FrcRebuiltForm));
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

      expect(find.byType(FtcBioBuzzForm), findsOneWidget);
    });

    testWidgets('says that a missing event is not set up yet', (tester) async {
      await tapStart(tester, () async => null);
      await tester.pumpAndSettle();

      expect(find.byType(FrcRebuiltForm), findsOneWidget);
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
    Future<ProviderContainer> openSignOutDialog(
      WidgetTester tester, {
      required int rejectedCount,
      int pendingCount = 0,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          firestoreRepositoryProvider.overrideWithValue(
            FirestoreRepository(FakeFirebaseFirestore(), teamId: 'teamA'),
          ),
          currentTeamIdProvider.overrideWithValue('teamA'),
          currentEventIdProvider.overrideWithValue('teamA_2026test'),
          matchesViewProvider.overrideWith(
            (ref) => Stream.value(
              MatchesView(
                matches: [
                  for (var i = 1; i <= pendingCount; i++)
                    MatchReport(
                      id: 'teamA_2026test_qm${i}_4198',
                      matchId: 'teamA_2026test_qm$i',
                      matchNumber: i,
                      teamNumber: 4198,
                      alliance: 'Red',
                      scouterName: 'alice',
                      gameData: const {},
                      createdAt: DateTime(2026, 7, 22),
                    ),
                ],
                isFromCache: pendingCount > 0,
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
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

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: DashboardScreen()),
        ),
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.menu));
      await tester.pumpAndSettle();
      await tester.tap(find.text('sign out'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      return container;
    }

    // On a shared tablet the next scout sees the banner and can discard the
    // only copy of these reports.
    testWidgets('warns while rejected saves are waiting', (tester) async {
      await openSignOutDialog(tester, rejectedCount: 2);

      expect(find.textContaining('2 changes were not saved'), findsOneWidget);
    });

    testWidgets('does not warn when nothing was rejected', (tester) async {
      await openSignOutDialog(tester, rejectedCount: 0);

      expect(find.textContaining('not saved'), findsNothing);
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

    testWidgets('does not mention uploads when all is uploaded', (
      tester,
    ) async {
      await openSignOutDialog(tester, rejectedCount: 0);

      expect(find.textContaining('waiting to upload'), findsNothing);
    });

    testWidgets('cancel keeps the rejected saves', (tester) async {
      final container = await openSignOutDialog(tester, rejectedCount: 1);

      expect(find.textContaining('1 change was not saved'), findsOneWidget);
      await tester.tap(find.text('cancel'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(container.read(rejectedWritesProvider), hasLength(1));
    });
  });
}
