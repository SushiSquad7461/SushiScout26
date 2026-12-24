import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/event.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/event_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A repository whose event list is whatever the test needs it to be.
class _EventListRepository extends FirestoreRepository {
  final Future<List<Event>> Function() onGetEvents;

  _EventListRepository(this.onGetEvents)
    : super(FakeFirebaseFirestore(), teamId: 'teamA');

  @override
  Future<List<Event>> getEvents() => onGetEvents();
}

/// A repository whose event read is whatever the test needs it to be.
class _EventRepository extends FirestoreRepository {
  final Stream<Event?> Function(String eventId) onWatchEvent;

  _EventRepository(this.onWatchEvent)
    : super(FakeFirebaseFirestore(), teamId: 'teamA');

  @override
  Stream<Event?> watchEvent(String eventId) => onWatchEvent(eventId);
}

/// Fails like the web build when the browser's storage is full or blocked.
class _FullStorage extends Fake implements SharedPreferences {
  @override
  String? getString(String key) =>
      key == PrefKeys.eventCode ? '2026wasno' : null;

  @override
  Future<bool> setString(String key, String value) async =>
      throw StateError('QuotaExceededError');
}

Event _event(String id) => Event(
  id: id,
  name: id,
  programType: 'FRC',
  tbaKey: id,
  startDate: DateTime(2026),
  teamId: 'teamA',
);

void main() {
  group('composeEventId', () {
    test('combines team id and event code with an underscore', () {
      expect(composeEventId('aB3kZx9Q', '2026casf'), 'aB3kZx9Q_2026casf');
    });

    test('falls back to bare code when team id is null', () {
      expect(composeEventId(null, '2026casf'), '2026casf');
    });

    test('falls back to bare code when team id is empty', () {
      expect(composeEventId('', '2026casf'), '2026casf');
    });
  });

  group('the current event', () {
    var activeTeam = 'teamA';

    Future<ProviderContainer> containerWith(
      Stream<Event?> Function(String eventId) onWatchEvent,
    ) async {
      activeTeam = 'teamA';
      SharedPreferences.setMockInitialValues({PrefKeys.eventCode: '2026casj'});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          currentTeamIdProvider.overrideWith((ref) => activeTeam),
          firestoreRepositoryProvider.overrideWithValue(
            _EventRepository(onWatchEvent),
          ),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    // Every match read and write uses this id. With the old team in it, the
    // app shows and saves reports for the wrong team.
    test('id follows the active team and the event code', () async {
      final container = await containerWith((_) => Stream.value(null));
      expect(container.read(currentEventIdProvider), 'teamA_2026casj');

      activeTeam = 'teamB';
      container.invalidate(currentTeamIdProvider);
      expect(container.read(currentEventIdProvider), 'teamB_2026casj');

      await container.read(settingsProvider.notifier).setEventCode('2026wasno');
      expect(container.read(currentEventIdProvider), 'teamB_2026wasno');
      expect(container.read(currentEventCodeProvider), '2026wasno');
    });

    test('document is read by its team-scoped id', () async {
      final container = await containerWith((id) => Stream.value(_event(id)));
      container.listen(currentEventProvider, (_, _) {});

      final event = await container.read(currentEventProvider.future);

      expect(event?.id, 'teamA_2026casj');
    });

    // Regression: the app read the event once and kept the answer. After another
    // scout's first report, Settings still offered the FRC/FTC choice.
    test('appears when another device creates it', () async {
      final documents = StreamController<Event?>();
      addTearDown(documents.close);
      final container = await containerWith((_) => documents.stream);
      container.listen(currentEventProvider, (_, _) {});

      documents.add(null);
      await pumpEventQueue();
      expect(container.read(currentEventProvider).asData?.value, isNull);

      documents.add(_event('teamA_2026casj'));
      await pumpEventQueue();
      expect(
        container.read(currentEventProvider).asData?.value?.id,
        'teamA_2026casj',
      );
    });

    // An unknown event leaves the program type editable. An error or an endless
    // load would leave the scout with no way to pick it.
    test('is unknown when the read is refused', () async {
      final container = await containerWith(
        (_) => Stream.error(
          FirebaseException(
            plugin: 'cloud_firestore',
            code: 'permission-denied',
          ),
        ),
      );
      container.listen(currentEventProvider, (_, _) {});

      expect(await container.read(currentEventProvider.future), isNull);
    });

    test('is unknown while the read does not answer', () async {
      final documents = StreamController<Event?>();
      addTearDown(documents.close);
      final container = await containerWith((_) => documents.stream);
      container.listen(currentEventProvider, (_, _) {});
      await pumpEventQueue();

      expect(container.read(currentEventProvider).asData?.value, isNull);
    });
  });

  group('normalizeEventCode', () {
    test('gives one code for every way to type it', () {
      for (final typed in ['2026casj', '2026CASJ', ' 2026Casj ']) {
        expect(normalizeEventCode(typed), '2026casj', reason: '"$typed"');
      }
    });

    test('keeps the spelling of an event the team already has', () {
      expect(
        normalizeEventCode(
          '2026casj',
          existingCodes: ['2026wasno', '2026CASJ'],
        ),
        '2026CASJ',
      );
      expect(
        normalizeEventCode('2026casj', existingCodes: ['2026casj ']),
        '2026casj ',
      );
    });

    test('ignores events with another code', () {
      expect(
        normalizeEventCode(
          '2026CASJ',
          existingCodes: ['2026casjx', '2026TEST'],
        ),
        '2026casj',
      );
    });

    // Older builds could split an event, so a team can have both spellings.
    test('prefers the typed spelling, then lower case', () {
      const both = ['2026CASJ', '2026casj'];
      expect(normalizeEventCode('2026CASJ', existingCodes: both), '2026CASJ');
      expect(normalizeEventCode('2026casj', existingCodes: both), '2026casj');
      expect(normalizeEventCode('2026Casj', existingCodes: both), '2026casj');
    });
  });

  group('EventCodeSaver', () {
    Future<ProviderContainer> containerWith(
      Future<List<Event>> Function() onGetEvents, {
      String? stored,
    }) async {
      SharedPreferences.setMockInitialValues({PrefKeys.eventCode: ?stored});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          currentTeamIdProvider.overrideWithValue('teamA'),
          firestoreRepositoryProvider.overrideWithValue(
            _EventListRepository(onGetEvents),
          ),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    Future<String> save(ProviderContainer container, String typed) async {
      await container.read(eventCodeSaverProvider).save(typed);
      return container.read(currentEventCodeProvider);
    }

    test('stores the normalized code on the device', () async {
      final container = await containerWith(() async => []);

      expect(await save(container, ' 2026CASJ '), '2026casj');
      expect(
        container.read(sharedPreferencesProvider).getString(PrefKeys.eventCode),
        '2026casj',
      );
    });

    test('uses the spelling of the existing event', () async {
      final container = await containerWith(
        // The second id has no team prefix, so the app cannot open it.
        () async => [_event('teamA_2026CASJ'), _event('2026WASNO')],
      );

      expect(await save(container, '2026casj'), '2026CASJ');
      expect(await save(container, '2026WASNO'), '2026wasno');
    });

    test('ignores an invalid code', () async {
      final container = await containerWith(() async => []);
      await save(container, '2026casj');

      for (final typed in ['', '202', 'my event/1', 'a' * 21]) {
        expect(await save(container, typed), '2026casj', reason: '"$typed"');
      }
    });

    test('still saves when the event list cannot be read', () async {
      final container = await containerWith(
        () async => throw FirebaseException(
          plugin: 'cloud_firestore',
          code: 'unavailable',
        ),
      );

      expect(await save(container, '2026CASJ'), '2026casj');
    });

    testWidgets('still saves when the event list never answers', (
      tester,
    ) async {
      final container = await containerWith(
        () => Completer<List<Event>>().future,
      );
      unawaited(container.read(eventCodeSaverProvider).save('2026CASJ'));
      await tester.pump(const Duration(seconds: 3));

      expect(container.read(currentEventCodeProvider), '2026casj');
    });

    test('leaves the stored code alone when it did not change', () async {
      final container = await containerWith(() async => [], stored: '2026CASJ');

      expect(await save(container, '2026CASJ'), '2026CASJ');
    });

    test('leaves the shipped default alone', () async {
      final container = await containerWith(() async => []);

      expect(await save(container, '2026TEST'), '2026TEST');
    });

    // The reports on this device are under the stored spelling.
    test('keeps the stored spelling when the list cannot be read', () async {
      final container = await containerWith(
        () async => throw FirebaseException(
          plugin: 'cloud_firestore',
          code: 'unavailable',
        ),
        stored: '2026CASJ',
      );

      expect(await save(container, '2026casj'), '2026CASJ');
    });

    test('the last save wins, whatever answers first', () async {
      final slow = Completer<List<Event>>();
      var reads = 0;
      final container = await containerWith(
        () => reads++ == 0 ? slow.future : Future.value([]),
      );
      final saver = container.read(eventCodeSaverProvider);
      final first = saver.save('2026casj');
      final second = saver.save('2026wasno');
      await second;
      slow.complete([]);
      await first;

      expect(container.read(currentEventCodeProvider), '2026wasno');
    });

    test(
      'going back to the stored code cancels a save that still runs',
      () async {
        final events = Completer<List<Event>>();
        final container = await containerWith(
          () => events.future,
          stored: '2026wasno',
        );
        final saver = container.read(eventCodeSaverProvider);
        final typo = saver.save('2026casj');
        await saver.save('2026wasno');
        events.complete([]);
        await typo;

        expect(container.read(currentEventCodeProvider), '2026wasno');
      },
    );

    test('pending waits for a save that still runs', () async {
      final events = Completer<List<Event>>();
      final container = await containerWith(() => events.future);
      final saver = container.read(eventCodeSaverProvider);
      unawaited(saver.save('2026casj'));
      unawaited(saver.save('not valid!'));
      var done = false;
      final pending = saver.pending.then((_) => done = true);
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);

      events.complete([]);
      await pending;
      expect(container.read(currentEventCodeProvider), '2026casj');
    });

    // "Start scouting" awaits `pending`, so an error there would block it. And
    // with the old code, the scout's reports would go to the wrong event.
    test('uses the new code even if the device cannot store it', () async {
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(_FullStorage()),
          currentTeamIdProvider.overrideWithValue('teamA'),
          firestoreRepositoryProvider.overrideWithValue(
            _EventListRepository(() async => []),
          ),
        ],
      );
      addTearDown(container.dispose);
      final saver = container.read(eventCodeSaverProvider);

      await saver.save('2026casj');
      await saver.pending;
      expect(container.read(currentEventCodeProvider), '2026casj');
    });
  });
}
