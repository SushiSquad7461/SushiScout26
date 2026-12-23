import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/event.dart';

void main() {
  group('Event.rawCodeFromComposite', () {
    test('removes only the prefix of the given team', () {
      expect(Event.rawCodeFromComposite('teamA_2026casj', 'teamA'), '2026casj');
      // Another team's id can start with the same characters.
      expect(
        Event.rawCodeFromComposite('teamAB_2026casj', 'teamA'),
        'teamAB_2026casj',
      );
    });

    test('keeps an underscore that is part of the code', () {
      expect(
        Event.rawCodeFromComposite('teamA_fall_classic', 'teamA'),
        'fall_classic',
      );
    });

    test('returns the id unchanged when no team is known', () {
      expect(Event.rawCodeFromComposite('_2026casj', ''), '_2026casj');
      expect(Event.rawCodeFromComposite('2026casj', null), '2026casj');
    });
  });

  group('Event.fromFirestore', () {
    Future<Event> read(Map<String, dynamic> data) async {
      final doc = FakeFirebaseFirestore()
          .collection('events')
          .doc('teamA_2026casj');
      await doc.set(data);
      return Event.fromFirestore(await doc.get());
    }

    test('reads every field', () async {
      final event = await read({
        'name': 'Silicon Valley',
        'programType': 'FTC',
        'tbaKey': '2026casj',
        'startDate': Timestamp.fromDate(DateTime(2026, 3, 15)),
        'teamId': 'teamA',
      });

      expect(
        event,
        Event(
          id: 'teamA_2026casj',
          name: 'Silicon Valley',
          programType: 'FTC',
          tbaKey: '2026casj',
          startDate: DateTime(2026, 3, 15),
          teamId: 'teamA',
        ),
      );
    });

    // Every save reads the event first, so an error here blocks the save.
    test('reads a document with no fields as an FRC event', () async {
      final event = await read({});

      expect(event.id, 'teamA_2026casj');
      expect(event.programType, 'FRC');
      expect(event.name, '');
      expect(event.tbaKey, '');
      expect(event.teamId, '');
    });
  });
}
