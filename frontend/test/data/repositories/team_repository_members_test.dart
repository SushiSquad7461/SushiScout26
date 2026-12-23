import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/data/repositories/team_repository.dart';

class _FakeResult<T> extends Fake implements HttpsCallableResult<T> {
  @override
  T get data => <String, dynamic>{'success': true} as T;
}

/// Records each call as (callable name, parameters).
class _FakeFunctions extends Fake implements FirebaseFunctions {
  final calls = <(String, dynamic)>[];
  Exception? error;

  @override
  HttpsCallable httpsCallable(String name, {HttpsCallableOptions? options}) =>
      _FakeCallable(this, name);
}

class _FakeCallable extends Fake implements HttpsCallable {
  _FakeCallable(this.functions, this.name);

  final _FakeFunctions functions;
  final String name;

  @override
  Future<HttpsCallableResult<T>> call<T>([dynamic parameters]) async {
    functions.calls.add((name, parameters));
    if (functions.error != null) throw functions.error!;
    return _FakeResult<T>();
  }
}

void main() {
  late _FakeFunctions functions;
  late TeamRepository repo;

  setUp(() {
    functions = _FakeFunctions();
    repo = TeamRepository(
      firestore: FakeFirebaseFirestore(),
      functions: functions,
    );
  });

  test('each member action calls its own server function', () async {
    await repo.promoteMember(teamId: 'teamA', userId: 'sam');
    await repo.removeMember(teamId: 'teamA', userId: 'kim');

    expect(functions.calls.map((c) => c.$1), [
      'promote_team_member',
      'remove_team_member',
    ]);
    expect(functions.calls.map((c) => c.$2), [
      {'teamId': 'teamA', 'userId': 'sam'},
      {'teamId': 'teamA', 'userId': 'kim'},
    ]);
  });

  test("a refused promotion keeps the server's reason", () async {
    functions.error = FirebaseFunctionsException(
      code: 'failed-precondition',
      message: "That account was deleted, so it can't be an admin",
    );

    await expectLater(
      repo.promoteMember(teamId: 'teamA', userId: 'sam'),
      throwsA(
        isA<AuthException>().having(
          (e) => e.message,
          'message',
          contains('account was deleted'),
        ),
      ),
    );
  });
}
