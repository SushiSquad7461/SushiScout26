import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/providers/event_providers.dart';
import 'package:frontend/presentation/screens/trash_screen.dart';

const _eventId = 'teamA_2026casj';

/// A repository whose trash stream is whatever the test needs it to be.
class _TrashStreamRepository extends FirestoreRepository {
  final Stream<List<MatchReport>> trash;

  _TrashStreamRepository(this.trash)
    : super(FakeFirebaseFirestore(), teamId: 'teamA');

  @override
  Stream<List<MatchReport>> watchTrash(String eventId) => trash;
}

void main() {
  late FakeFirebaseFirestore fake;

  setUp(() => fake = FakeFirebaseFirestore());

  Future<void> seedReport(
    String id, {
    int match = 7,
    int team = 254,
    bool isDeleted = true,
    String eventId = _eventId,
    String teamId = 'teamA',
  }) => fake
      .collection('matches')
      .doc(id)
      .set(
        MatchReport(
          id: '',
          matchId: '${eventId}_qm$match',
          matchNumber: match,
          teamNumber: team,
          alliance: 'Red',
          scouterName: 'alice',
          gameData: const {'auto_fuel': 3},
          createdAt: DateTime(2026, 7, 22),
          isDeleted: isDeleted,
          eventId: eventId,
          teamId: teamId,
        ).toFirestore(),
      );

  /// The `isDeleted` flag of every stored report. A report that is gone is
  /// not in the map.
  Future<Map<String, bool>> stored() async => {
    for (final doc in (await fake.collection('matches').get()).docs)
      doc.id: doc.data()['isDeleted'] as bool,
  };

  Future<void> pumpTrash(
    WidgetTester tester, {
    FirestoreRepository? repo,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          firestoreRepositoryProvider.overrideWithValue(
            repo ?? FirestoreRepository(fake, teamId: 'teamA'),
          ),
          currentEventIdProvider.overrideWithValue(_eventId),
        ],
        child: const MaterialApp(home: TrashScreen()),
      ),
    );
    await tester.pump();
  }

  Finder inDialog(String text) =>
      find.descendant(of: find.byType(AlertDialog), matching: find.text(text));

  testWidgets('lists only the trashed reports of this event', (tester) async {
    await seedReport('trashed', team: 254);
    await seedReport('live', team: 971, isDeleted: false);
    await seedReport('other event', team: 1678, eventId: 'teamA_2026wasno');
    await seedReport('other team', team: 4198, teamId: 'teamB');
    await pumpTrash(tester);
    await tester.pumpAndSettle();

    expect(find.byType(Card), findsOneWidget);
    expect(find.text('Team 254'), findsOneWidget);
  });

  group('stream states', () {
    testWidgets('waits, then says that the trash is empty', (tester) async {
      final trash = StreamController<List<MatchReport>>();
      // Not awaited: close() never completes if nothing listened.
      addTearDown(() => unawaited(trash.close()));
      await pumpTrash(tester, repo: _TrashStreamRepository(trash.stream));

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Trash is empty'), findsNothing);

      trash.add(const []);
      await tester.pumpAndSettle();
      expect(find.text('Trash is empty'), findsOneWidget);
    });

    // "Trash is empty" would tell the scout that the report is lost.
    testWidgets('a failed read does not look like an empty trash', (
      tester,
    ) async {
      await pumpTrash(
        tester,
        repo: _TrashStreamRepository(
          Stream.error(
            FirebaseException(
              plugin: 'cloud_firestore',
              code: 'permission-denied',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Error loading trash'), findsOneWidget);
      expect(find.textContaining("don't have permission"), findsOneWidget);
      expect(find.textContaining('cloud_firestore'), findsNothing);
      expect(find.text('Trash is empty'), findsNothing);
    });
  });

  group('restore', () {
    testWidgets('puts back the chosen report, and undo trashes it again', (
      tester,
    ) async {
      await seedReport('a', match: 7, team: 254);
      await seedReport('b', match: 8, team: 971);
      await pumpTrash(tester);
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(
          of: find.widgetWithText(Card, 'Team 971'),
          matching: find.byTooltip('Restore'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Match 8 (Team 971)'), findsOneWidget);
      expect(await stored(), {'a': true, 'b': true});

      await tester.tap(inDialog('Restore'));
      await tester.pumpAndSettle();
      expect(await stored(), {'a': true, 'b': false});
      expect(find.text('Team 971'), findsNothing);
      expect(find.text('Team 254'), findsOneWidget);

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(await stored(), {'a': true, 'b': true});
      expect(find.text('Team 971'), findsOneWidget);
    });

    testWidgets('the undo bar goes away without a tap', (tester) async {
      await seedReport('a');
      await pumpTrash(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Restore'));
      await tester.pumpAndSettle();
      await tester.tap(inDialog('Restore'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('Undo'), findsOneWidget);

      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(await stored(), {'a': false});
    });

    testWidgets('cancel leaves the report in the trash', (tester) async {
      await seedReport('a');
      await pumpTrash(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Restore'));
      await tester.pumpAndSettle();
      await tester.tap(inDialog('Cancel'));
      await tester.pumpAndSettle();

      expect(await stored(), {'a': true});
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  // This is the only action in the app that destroys a report for good.
  group('delete forever', () {
    testWidgets('removes only the chosen report, after one confirmation', (
      tester,
    ) async {
      await seedReport('a', match: 7, team: 254);
      await seedReport('b', match: 8, team: 971);
      await pumpTrash(tester);
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(
          of: find.widgetWithText(Card, 'Team 971'),
          matching: find.byTooltip('Delete Forever'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('cannot be undone'), findsOneWidget);
      expect(await stored(), {'a': true, 'b': true});

      await tester.tap(inDialog('Delete'));
      await tester.pumpAndSettle();
      expect(await stored(), {'a': true});
      expect(find.text('Team 971'), findsNothing);
      expect(find.text('Team 254'), findsOneWidget);
    });

    // The bar can come from the match list, for the same report.
    testWidgets('takes away an undo bar that is still open', (tester) async {
      await seedReport('a', match: 7, team: 254);
      await seedReport('b', match: 8, team: 971);
      await pumpTrash(tester);
      await tester.pumpAndSettle();
      Future<void> press(String team, String button, String confirm) async {
        await tester.tap(
          find.descendant(
            of: find.widgetWithText(Card, team),
            matching: find.byTooltip(button),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(inDialog(confirm));
        await tester.pumpAndSettle();
      }

      await press('Team 254', 'Restore', 'Restore');
      expect(find.text('Undo'), findsOneWidget);
      await press('Team 971', 'Delete Forever', 'Delete');

      expect(find.text('Undo'), findsNothing);
      expect(find.text('Permanently deleted match.'), findsOneWidget);
      expect(await stored(), {'a': false});
    });

    for (final (name, dismiss) in [
      ('cancel', (WidgetTester tester) => tester.tap(inDialog('Cancel'))),
      (
        'a tap outside the dialog',
        (WidgetTester tester) => tester.tapAt(const Offset(5, 5)),
      ),
    ]) {
      testWidgets('$name keeps the report', (tester) async {
        await seedReport('a');
        await pumpTrash(tester);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Delete Forever'));
        await tester.pumpAndSettle();
        await dismiss(tester);
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsNothing);
        expect(await stored(), {'a': true});
        expect(find.text('Team 254'), findsOneWidget);
      });
    }
  });

  // A swipe is easy to do by accident, so it must ask first, like the buttons.
  group('swipe', () {
    for (final (direction, offset, title, confirm, after) in [
      (
        'right restores',
        const Offset(600, 0),
        'Restore Match?',
        'Restore',
        {'a': false},
      ),
      (
        'left deletes',
        const Offset(-600, 0),
        'Delete Forever?',
        'Delete',
        <String, bool>{},
      ),
    ]) {
      testWidgets('$direction, but only after a confirmation', (tester) async {
        await seedReport('a');
        await pumpTrash(tester);
        await tester.pumpAndSettle();

        await tester.drag(find.byType(Dismissible), offset);
        await tester.pumpAndSettle();
        expect(find.text(title), findsOneWidget);
        await tester.tap(inDialog('Cancel'));
        await tester.pumpAndSettle();
        expect(await stored(), {'a': true});
        expect(find.text('Team 254'), findsOneWidget);

        await tester.drag(find.byType(Dismissible), offset);
        await tester.pumpAndSettle();
        await tester.tap(inDialog(confirm));
        await tester.pumpAndSettle();
        expect(await stored(), after);
      });
    }
  });
}
