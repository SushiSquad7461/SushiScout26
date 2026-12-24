import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/rejected_writes.dart';
import 'package:mockito/mockito.dart';

import 'firestore_repository_stamp_test.mocks.dart';

/// A rejected write must reach the scout.
///
/// Writes are fire-and-forget (see firestore_repository_offline_write_test),
/// so the form says "Match Saved!" before the server answers. If the server
/// then denies the write, Firestore rolls the report back out of the local
/// cache. `onWriteRejected` is the only signal that the report is gone.
void main() {
  const teamId = 'teamA';
  const eventId = 'teamA_2026casf';
  const reportId = 'teamA_2026casf_qm12_7461';

  late MockFirebaseFirestore firestore;
  late MockDocumentReference matchDoc;
  late MockDocumentReference eventDoc;
  late MockDocumentSnapshot eventSnapshot;
  late List<RejectedWrite> rejected;
  late FirestoreRepository repo;

  final denied = FirebaseException(
    plugin: 'cloud_firestore',
    code: 'permission-denied',
  );

  final match = MatchReport(
    id: reportId,
    matchId: 'teamA_2026casf_qm12',
    matchNumber: 12,
    teamNumber: 7461,
    alliance: 'Red',
    scouterName: 'Scout',
    gameData: const {},
    createdAt: DateTime(2026, 1, 1),
  );

  setUp(() {
    firestore = MockFirebaseFirestore();
    final matches = MockCollectionReference();
    final events = MockCollectionReference();
    matchDoc = MockDocumentReference();
    eventDoc = MockDocumentReference();
    eventSnapshot = MockDocumentSnapshot();
    rejected = [];

    when(firestore.collection('matches')).thenReturn(matches);
    when(firestore.collection('events')).thenReturn(events);
    when(matches.doc(any)).thenReturn(matchDoc);
    when(events.doc(any)).thenReturn(eventDoc);
    when(eventDoc.get()).thenAnswer((_) async => eventSnapshot);
    when(eventSnapshot.exists).thenReturn(true);
    when(eventSnapshot.data()).thenReturn({'programType': 'FRC'});
    when(eventDoc.set(any, any)).thenAnswer((_) async {});
    when(matchDoc.set(any, any)).thenAnswer((_) async => throw denied);
    when(matchDoc.update(any)).thenAnswer((_) async => throw denied);
    when(matchDoc.delete()).thenAnswer((_) async => throw denied);

    repo = FirestoreRepository(
      firestore,
      teamId: teamId,
      onWriteRejected: (write) => rejected.add(write),
    );
  });

  final operations = <String, (Future<void> Function(), String)>{
    'createMatch': (
      () => repo.createMatch(eventId, match),
      'Match 12 · Team 7461 was not saved',
    ),
    'updateMatch': (
      () => repo.updateMatch(eventId, match),
      'Changes to Match 12 · Team 7461 were not saved',
    ),
  };

  for (final MapEntry(key: name, value: (run, message)) in operations.entries) {
    test('$name reports a write the server denies', () async {
      await run();
      await pumpEventQueue();

      expect(rejected.map((w) => w.message), [message]);
    });
  }

  // These lose no scouting data: the match goes back to how it was. A denial is
  // also normal here, when another device already deleted the match for good.
  test('a denied trash, restore or delete is not shown to the scout', () async {
    await repo.trashMatch(eventId, reportId);
    await repo.restoreMatch(eventId, reportId);
    await repo.deleteMatch(eventId, reportId);
    await pumpEventQueue();

    expect(rejected, isEmpty);
  });

  // A tap on "Undo" must not do nothing in silence.
  test('a denied trash or restore tells the caller', () async {
    final told = <String>[];
    await repo.trashMatch(eventId, reportId, onRejected: () => told.add('t'));
    await repo.restoreMatch(eventId, reportId, onRejected: () => told.add('r'));
    await pumpEventQueue();

    expect(told, ['t', 'r']);
    expect(rejected, isEmpty);
  });

  test('retry sends the same data again', () async {
    await repo.createMatch(eventId, match);
    await pumpEventQueue();
    when(matchDoc.set(any, any)).thenAnswer((_) async {});

    rejected.single.retry();
    await pumpEventQueue();

    final sent = verify(matchDoc.set(captureAny, any)).captured;
    expect(sent, hasLength(2));
    expect(sent[1], sent[0]);
    expect(rejected, hasLength(1), reason: 'the retry succeeded');
  });

  test('a retry that is denied again is reported again', () async {
    await repo.createMatch(eventId, match);
    await pumpEventQueue();

    rejected.single.retry();
    await pumpEventQueue();

    expect(rejected, hasLength(2));
  });

  group('a later write to the same match', () {
    late ProviderContainer container;

    setUp(() {
      container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(rejectedWritesProvider.notifier);
      // Mirrors main.dart.
      repo = FirestoreRepository(
        firestore,
        teamId: teamId,
        onWriteRejected: notifier.add,
        onMatchWrite: notifier.removeSuperseded,
      );
    });

    Future<List<MatchWriteKind>> pendingAfter(
      Future<void> Function() rejectedWrite,
      Future<void> Function() acceptedWrite,
    ) async {
      await rejectedWrite();
      await pumpEventQueue();
      when(matchDoc.set(any, any)).thenAnswer((_) async {});
      when(matchDoc.update(any)).thenAnswer((_) async {});
      when(matchDoc.delete()).thenAnswer((_) async {});
      await acceptedWrite();
      await pumpEventQueue();
      return [
        for (final write in container.read(rejectedWritesProvider)) write.kind,
      ];
    }

    test('drops a rejected write that it replaces', () async {
      Future<void> create() => repo.createMatch(eventId, match);
      Future<void> update() => repo.updateMatch(eventId, match);
      Future<void> delete() => repo.deleteMatch(eventId, reportId);

      for (final (older, newer) in [
        (create, create),
        (update, update),
        (create, delete),
        (update, delete),
      ]) {
        when(matchDoc.set(any, any)).thenAnswer((_) async => throw denied);
        when(matchDoc.update(any)).thenAnswer((_) async => throw denied);
        when(matchDoc.delete()).thenAnswer((_) async => throw denied);
        expect(await pendingAfter(older, newer), isEmpty);
      }
    });

    test('keeps a rejected write that it does not replace', () async {
      expect(
        await pendingAfter(
          () => repo.updateMatch(eventId, match),
          () => repo.trashMatch(eventId, reportId),
        ),
        [MatchWriteKind.update],
      );
    });

    test('keeps a rejected write to another match', () async {
      expect(
        await pendingAfter(
          () => repo.createMatch(eventId, match),
          () => repo.createMatch(eventId, match.copyWith(id: 'other')),
        ),
        [MatchWriteKind.create],
      );
    });

    test('a retry keeps the other rejected writes', () async {
      await repo.createMatch(eventId, match);
      await repo.updateMatch(eventId, match);
      await pumpEventQueue();

      container.read(rejectedWritesProvider.notifier).retryAll();
      await pumpEventQueue();

      expect(
        [for (final w in container.read(rejectedWritesProvider)) w.kind],
        [MatchWriteKind.create, MatchWriteKind.update],
      );
    });
  });

  test('an offline write is not reported as rejected', () async {
    when(matchDoc.set(any, any)).thenAnswer((_) => Completer<void>().future);

    await repo.createMatch(eventId, match);
    await pumpEventQueue();

    expect(rejected, isEmpty);
  });

  test('an accepted write is not reported', () async {
    when(matchDoc.set(any, any)).thenAnswer((_) async {});

    await repo.createMatch(eventId, match);
    await pumpEventQueue();

    expect(rejected, isEmpty);
  });

  // The event doc is bookkeeping the scout never asked to save. Only the
  // report itself is worth an alert.
  test('a denied event auto-create is not shown to the scout', () async {
    when(eventSnapshot.exists).thenReturn(false);
    when(eventDoc.set(any, any)).thenAnswer((_) async => throw denied);
    when(matchDoc.set(any, any)).thenAnswer((_) async {});

    await repo.createMatch(eventId, match);
    await pumpEventQueue();

    expect(rejected, isEmpty);
  });
}
