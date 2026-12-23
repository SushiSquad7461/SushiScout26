import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/theme/team_brand.dart';
import 'package:frontend/presentation/widgets/color_bar.dart';
import 'package:frontend/presentation/widgets/connection_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A repository whose matches streams the test controls, one for each event.
class _MatchesRepository extends FirestoreRepository {
  final Stream<MatchesView> Function(String eventId) onWatch;

  _MatchesRepository(this.onWatch)
    : super(FakeFirebaseFirestore(), teamId: 'teamA');

  @override
  Stream<MatchesView> watchMatchesView(String eventId) => onWatch(eventId);
}

MatchReport _match(int number, {required bool isSynced}) => MatchReport(
  id: 'teamA_e_qm${number}_254',
  matchId: 'teamA_e_qm$number',
  matchNumber: number,
  teamNumber: 254,
  alliance: 'Red',
  scouterName: 'alice',
  gameData: const {},
  createdAt: DateTime(2026, 7, 22),
  isSynced: isSynced,
);

void main() {
  group('connectionStatusFrom', () {
    test('reports everything uploaded when online with no pending writes', () {
      final status = connectionStatusFrom(isFromCache: false, pendingCount: 0);

      expect(status.isOffline, isFalse);
      expect(status.pendingCount, 0);
      expect(status.isFullySynced, isTrue);
      expect(status.message, 'All reports uploaded');
    });

    test('reports uploading when online with pending writes', () {
      final status = connectionStatusFrom(isFromCache: false, pendingCount: 3);

      expect(status.isOffline, isFalse);
      expect(status.isFullySynced, isFalse);
      expect(status.message, 'Uploading 3 reports…');
    });

    test('singularises the count for a single pending report', () {
      final status = connectionStatusFrom(isFromCache: false, pendingCount: 1);

      expect(status.message, 'Uploading 1 report…');
    });

    test('reports offline with a saved count when unreachable', () {
      final status = connectionStatusFrom(isFromCache: true, pendingCount: 2);

      expect(status.isOffline, isTrue);
      expect(status.isFullySynced, isFalse);
      expect(status.message, 'Offline — 2 reports saved on this device');
    });

    // The captive-portal case: the device has wifi, so connectivity_plus would
    // say "online", but no snapshot reaches us.
    test('a cache-served snapshot is offline even with nothing pending', () {
      final status = connectionStatusFrom(isFromCache: true, pendingCount: 0);

      expect(status.isOffline, isTrue);
      expect(status.isFullySynced, isFalse);
      expect(status.message, 'Offline — showing saved data');
    });
  });

  group('live status', () {
    Future<void> pumpStatus(
      WidgetTester tester,
      Stream<MatchesView> Function(String eventId) onWatch,
    ) async {
      SharedPreferences.setMockInitialValues({PrefKeys.eventCode: '2026casj'});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            firestoreRepositoryProvider.overrideWithValue(
              _MatchesRepository(onWatch),
            ),
            currentTeamIdProvider.overrideWithValue('teamA'),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ConnectionStatusBar(),
                  EventSyncRow(brand: TeamBrands.fallback, eventCode: 'casj'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    bool showsSynced(WidgetTester tester) =>
        tester.widget<SyncSquare>(find.byType(SyncSquare)).synced;

    testWidgets('counts the reports that still wait to upload', (tester) async {
      final views = StreamController<MatchesView>();
      // Not awaited: close() never completes if nothing listened.
      addTearDown(() => unawaited(views.close()));
      await pumpStatus(tester, (_) => views.stream);

      views.add(
        MatchesView(
          matches: [
            _match(1, isSynced: true),
            _match(2, isSynced: false),
            _match(3, isSynced: true),
          ],
          isFromCache: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Uploading 1 report…'), findsOneWidget);
      expect(find.text('2 synced · 1 pending'), findsOneWidget);
      expect(showsSynced(tester), isFalse);

      // Everything landed: the bar goes away, and the row confirms it.
      views.add(
        MatchesView(
          matches: [for (var i = 1; i <= 3; i++) _match(i, isSynced: true)],
          isFromCache: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(Icon), findsNothing);
      expect(find.text('3 synced'), findsOneWidget);
      expect(showsSynced(tester), isTrue);

      // The network drops: only the snapshot metadata changes.
      views.add(
        MatchesView(
          matches: [for (var i = 1; i <= 3; i++) _match(i, isSynced: true)],
          isFromCache: true,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Offline — showing saved data'), findsOneWidget);
    });

    // Uses the error that Firestore sends. Riverpod retries it for about 40 s
    // before it reports it, but it never retries a Dart Error.
    testWidgets('a stream that failed for good shows no synced count', (
      tester,
    ) async {
      var watches = 0;
      await pumpStatus(tester, (_) async* {
        if (watches++ == 0) {
          yield MatchesView(
            matches: [_match(1, isSynced: true), _match(2, isSynced: false)],
            isFromCache: false,
          );
        }
        throw FirebaseException(
          plugin: 'cloud_firestore',
          code: 'permission-denied',
        );
      });
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(seconds: 5));
      }

      expect(
        find.text(
          "Can't reach the server — recent reports may not be uploaded",
        ),
        findsOneWidget,
      );
      expect(find.text("can't reach server"), findsOneWidget);
      expect(find.textContaining('synced'), findsNothing);
      expect(showsSynced(tester), isFalse);
    });

    // The same failure, but in the 40 s before Riverpod gives up. The scout
    // still has a report to upload, and must not read that all is uploaded.
    testWidgets('a failed stream never shows all uploaded while it retries', (
      tester,
    ) async {
      var watches = 0;
      await pumpStatus(tester, (_) async* {
        if (watches++ == 0) {
          yield MatchesView(
            matches: [_match(1, isSynced: true), _match(2, isSynced: false)],
            isFromCache: false,
          );
        }
        throw FirebaseException(
          plugin: 'cloud_firestore',
          code: 'permission-denied',
        );
      });
      final container = ProviderScope.containerOf(
        tester.element(find.byType(EventSyncRow)),
      );
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(seconds: 5));
        expect(find.text("can't reach server"), findsOneWidget);
        expect(showsSynced(tester), isFalse);
        // The sign-out dialog warns with this count.
        expect(container.read(connectionStatusProvider).pendingCount, 1);
      }
      expect(watches, greaterThan(1));
    });

    testWidgets('a list that still loads shows no synced count', (
      tester,
    ) async {
      final next = StreamController<MatchesView>();
      addTearDown(() => unawaited(next.close()));
      await pumpStatus(
        tester,
        (eventId) => eventId == 'teamA_2026casj'
            ? Stream.value(
                MatchesView(
                  matches: [_match(1, isSynced: true)],
                  isFromCache: false,
                ),
              )
            : next.stream,
      );
      expect(find.text('1 synced'), findsOneWidget);

      // Riverpod still holds the list of the event before.
      final container = ProviderScope.containerOf(
        tester.element(find.byType(EventSyncRow)),
      );
      await container.read(settingsProvider.notifier).setEventCode('2026wasno');
      await tester.pump();
      expect(find.text('loading…'), findsOneWidget);
      expect(find.textContaining('synced'), findsNothing);
      expect(showsSynced(tester), isFalse);

      next.add(const MatchesView(matches: [], isFromCache: false));
      await tester.pump();
      await tester.pump();
      expect(find.text('0 synced'), findsOneWidget);
    });

    testWidgets('follows the event that the scout picks', (tester) async {
      await pumpStatus(
        tester,
        (eventId) => Stream.value(
          MatchesView(
            matches: [
              if (eventId == 'teamA_2026casj')
                for (var i = 1; i <= 3; i++) _match(i, isSynced: true)
              else if (eventId == 'teamA_2026wasno')
                _match(1, isSynced: false),
            ],
            isFromCache: false,
          ),
        ),
      );
      expect(find.text('3 synced'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(EventSyncRow)),
      );
      await container.read(settingsProvider.notifier).setEventCode('2026wasno');
      await tester.pump();
      await tester.pump();

      expect(find.text('0 synced · 1 pending'), findsOneWidget);
    });
  });
}
