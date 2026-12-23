import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/sync_version.dart';
import 'package:frontend/data/repositories/team_repository.dart';

/// Records each call, then answers with [answer].
class _FakeFunctions extends Fake implements FirebaseFunctions {
  final calls = <String, Object?>{};
  Object Function() answer = () => {'teamId': 't1', 'name': '254'};

  @override
  HttpsCallable httpsCallable(String name, {HttpsCallableOptions? options}) =>
      _FakeCallable((data) {
        calls[name] = data;
        return answer();
      });
}

class _FakeCallable extends Fake implements HttpsCallable {
  _FakeCallable(this._run);
  final Object Function(Object? data) _run;

  @override
  Future<HttpsCallableResult<T>> call<T>([Object? parameters]) async =>
      _FakeResult<T>(_run(parameters) as T);
}

class _FakeResult<T> extends Fake implements HttpsCallableResult<T> {
  _FakeResult(this.data);
  @override
  final T data;
}

void main() {
  late _FakeFunctions functions;
  late TeamRepository repo;

  setUp(() {
    functions = _FakeFunctions();
    final FirebaseFirestore firestore = FakeFirebaseFirestore();
    repo = TeamRepository(firestore: firestore, functions: functions);
  });

  test('create and join send the sync version', () async {
    await repo.createTeam(name: '254', createdBy: 'u1');
    await repo.joinTeamByCode(inviteCode: 'CODE', userId: 'u1');

    for (final name in ['create_team', 'join_team']) {
      expect((functions.calls[name]! as Map)['syncVersion'], syncVersion);
    }
  });

  test('a refused version shows the message from the server', () async {
    functions.answer = () => throw FirebaseFunctionsException(
      code: 'unimplemented',
      message: 'Install the latest version.',
    );

    await expectLater(
      repo.joinTeamByCode(inviteCode: 'CODE', userId: 'u1'),
      throwsA(
        isA<AuthException>().having(
          (e) => e.message,
          'message',
          'Install the latest version.',
        ),
      ),
    );
  });
}
