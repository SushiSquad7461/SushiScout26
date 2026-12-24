import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/windows_token.dart';
import 'package:mockito/mockito.dart';

import 'auth_service_test.mocks.dart';

class _Network extends Fake implements FirebaseFirestore {
  _Network(this.calls);

  final List<String> calls;

  @override
  Future<void> disableNetwork() async => calls.add('disable');

  @override
  Future<void> enableNetwork() async => calls.add('enable');
}

void main() {
  late MockFirebaseAuth auth;
  late MockUser user;
  late List<String> calls;

  setUp(() {
    auth = MockFirebaseAuth();
    user = MockUser();
    calls = [];
    when(user.uid).thenReturn('alice');
    when(auth.currentUser).thenReturn(user);
  });

  Future<void> connect() =>
      connectWithNewToken(auth, _Network(calls), retryDelay: Duration.zero);

  test('waits for a new token before it connects', () async {
    when(user.getIdToken(true)).thenAnswer((_) async {
      calls.add('token');
      return 'new';
    });
    await connect();
    expect(calls, ['disable', 'token', 'enable']);
  });

  test('stays disconnected until a new token arrives', () async {
    var tries = 0;
    when(user.getIdToken(true)).thenAnswer((_) async {
      calls.add('token');
      if (++tries < 3) throw FirebaseAuthException(code: 'unknown');
      return 'new';
    });
    await connect();
    expect(calls, ['disable', 'token', 'token', 'token', 'enable']);
  });

  test('tries again if a try gets no answer', () async {
    var tries = 0;
    when(user.getIdToken(true)).thenAnswer((_) {
      calls.add('token');
      return ++tries < 2 ? Completer<String?>().future : Future.value('new');
    });
    await connectWithNewToken(
      auth,
      _Network(calls),
      retryDelay: Duration.zero,
      tryLimit: const Duration(milliseconds: 20),
    ).timeout(const Duration(seconds: 5));
    expect(calls, ['disable', 'token', 'token', 'enable']);
  });

  // A password reset on a phone ends the session here. Each try then fails, and
  // the app said "offline" for ever.
  test('signs out if the server refuses the session', () async {
    when(
      user.getIdToken(true),
    ).thenThrow(FirebaseAuthException(code: 'user-token-expired'));
    when(auth.signOut()).thenAnswer((_) async {
      calls.add('sign out');
      when(auth.currentUser).thenReturn(null);
    });
    await connect();
    expect(calls, ['disable', 'sign out', 'enable']);
  });

  // Another person can sign in directly after a sign-out, and that needs
  // Firestore.
  for (final (state, token) in [
    ('between two tries', () async => throw Exception('network')),
    ('during a try', () => Completer<String?>().future),
  ]) {
    test('a sign-out $state connects at once', () async {
      final changes = StreamController<User?>();
      addTearDown(changes.close);
      when(auth.authStateChanges()).thenAnswer((_) => changes.stream);
      when(user.getIdToken(true)).thenAnswer((_) => token());
      final connected = connectWithNewToken(
        auth,
        _Network(calls),
        retryDelay: const Duration(hours: 1),
      );
      changes.add(user);
      await pumpEventQueue();
      expect(calls, ['disable']);

      when(auth.currentUser).thenReturn(null);
      changes.add(null);
      await connected.timeout(const Duration(seconds: 5));
      expect(calls, ['disable', 'enable']);
    });
  }

  test('does nothing if nobody is signed in', () async {
    when(auth.currentUser).thenReturn(null);
    await connect();
    expect(calls, isEmpty);
  });
}
