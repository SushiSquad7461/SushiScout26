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

  test('connects after a sign-out', () async {
    when(user.getIdToken(true)).thenAnswer((_) async {
      when(auth.currentUser).thenReturn(null);
      throw FirebaseAuthException(code: 'user-disabled');
    });
    await connect();
    expect(calls, ['disable', 'enable']);
  });

  test('does nothing if nobody is signed in', () async {
    when(auth.currentUser).thenReturn(null);
    await connect();
    expect(calls, isEmpty);
  });
}
