import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'auth_service_claims_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<FirebaseAuth>(),
  MockSpec<FirebaseFirestore>(),
  MockSpec<User>(),
  MockSpec<IdTokenResult>(),
])
void main() {
  group('AuthService.refreshStaleClaims', () {
    /// Whether a token with [claims] is refreshed, for a teamA admin.
    Future<bool> refreshes(Map<String, dynamic>? claims) async {
      final auth = MockFirebaseAuth();
      final user = MockUser();
      final token = MockIdTokenResult();
      when(auth.currentUser).thenReturn(user);
      when(token.claims).thenReturn(claims);
      when(user.getIdTokenResult(any)).thenAnswer((_) async => token);

      await AuthService(
        auth: auth,
        firestore: MockFirebaseFirestore(),
      ).refreshStaleClaims({'teamA': 'admin'});
      return verify(user.getIdTokenResult(captureAny)).captured.contains(true);
    }

    test('refreshes after a promotion', () async {
      expect(
        await refreshes({
          'teams': {'teamA': 'member'},
        }),
        isTrue,
      );
    });

    test('refreshes after a removal from another team', () async {
      expect(
        await refreshes({
          'teams': {'teamA': 'admin', 'teamB': 'member'},
        }),
        isTrue,
      );
    });

    test('refreshes a token with no teams', () async {
      expect(await refreshes({}), isTrue);
      expect(await refreshes(null), isTrue);
    });

    test('keeps a token that is up to date', () async {
      // The web plugin returns nested maps with untyped keys.
      expect(
        await refreshes({
          'teams': <Object?, Object?>{'teamA': 'admin'},
        }),
        isFalse,
      );
    });
  });
}
