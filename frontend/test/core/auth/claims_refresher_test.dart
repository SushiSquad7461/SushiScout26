import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/claims_refresher.dart';

void main() {
  group('waitForTeamClaim', () {
    late int calls;
    late List<Duration> waits;

    /// Polls for teamA. [claims] gives the token of each call, from 1.
    Future<bool> poll(Map<String, dynamic> Function(int call) claims) {
      calls = 0;
      waits = [];
      return waitForTeamClaim(
        fetchClaims: () async => claims(++calls),
        expectedTeamId: 'teamA',
        maxAttempts: 3,
        delay: const Duration(milliseconds: 500),
        sleep: (duration) async => waits.add(duration),
      );
    }

    test('does not wait if the first token has the team', () async {
      expect(
        await poll(
          (_) => {
            'teams': {'teamA': 'admin'},
          },
        ),
        isTrue,
      );
      expect(calls, 1);
      expect(waits, isEmpty);
    });

    test('asks again until the team appears', () async {
      expect(
        await poll(
          (call) => {
            'teams': {if (call == 2) 'teamA': 'admin'},
          },
        ),
        isTrue,
      );
      expect(calls, 2);
      expect(waits, [const Duration(milliseconds: 500)]);
    });

    test('gives up after the last attempt', () async {
      expect(
        await poll(
          (_) => {
            'teams': {'teamB': 'admin'},
          },
        ),
        isFalse,
      );
      expect(calls, 3);
      expect(waits, hasLength(2));
    });

    // A person who joins their first team starts with this token.
    test('accepts a token with no teams claim', () async {
      expect(await poll((_) => const {}), isFalse);
    });
  });
}
