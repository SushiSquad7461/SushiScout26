import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/repositories/team_repository.dart';

class _FakeResult<T> extends Fake implements HttpsCallableResult<T> {
  _FakeResult(this.data);

  @override
  final T data;
}

class _FakeCallable extends Fake implements HttpsCallable {
  dynamic parameters;

  @override
  Future<HttpsCallableResult<T>> call<T>([dynamic parameters]) async {
    this.parameters = parameters;
    return _FakeResult<T>(
      <String, dynamic>{
            'success': true,
            'eventId': 'teamA_2026casj',
            'syncedCount': 3,
            'failedCount': 1,
          }
          as T,
    );
  }
}

class _FakeFunctions extends Fake implements FirebaseFunctions {
  final callable = _FakeCallable();
  String? name;
  HttpsCallableOptions? options;

  @override
  HttpsCallable httpsCallable(String name, {HttpsCallableOptions? options}) {
    this.name = name;
    this.options = options;
    return callable;
  }
}

void main() {
  // A full event takes longer than the 60 second default. The client then
  // reported a failure while the server was still exporting.
  test('backfillEventToSheets waits 9 minutes for the server', () async {
    final functions = _FakeFunctions();
    final repo = TeamRepository(
      firestore: FakeFirebaseFirestore(),
      functions: functions,
    );

    final result = await repo.backfillEventToSheets(eventId: 'teamA_2026casj');

    expect(functions.name, 'backfill_event_to_sheets');
    expect(functions.options?.timeout, const Duration(minutes: 9));
    expect(functions.callable.parameters, {'eventId': 'teamA_2026casj'});
    expect(result['syncedCount'], 3);
    expect(result['failedCount'], 1);
  });
}
