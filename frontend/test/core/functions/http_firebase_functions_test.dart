import 'dart:async';
import 'dart:convert';

import 'package:cloud_functions_platform_interface/cloud_functions_platform_interface.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/functions/http_firebase_functions.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _App extends Fake implements FirebaseApp {
  @override
  FirebaseOptions get options => const FirebaseOptions(
    apiKey: 'key',
    appId: 'app',
    messagingSenderId: 'sender',
    projectId: 'my-project',
  );
}

void main() {
  late http.Request sent;

  /// Calls `join_team` against a server that gives [answer].
  Future<dynamic> call(
    FutureOr<http.Response> Function() answer, {
    dynamic data,
    String? token = 'token',
    String? origin,
    Duration timeout = const Duration(seconds: 60),
    IdTokenGetter? idToken,
  }) {
    final platform = HttpFirebaseFunctions(
      client: MockClient((request) async {
        sent = request;
        return answer();
      }),
      idToken: idToken ?? (_) async => token,
    );
    return platform
        .delegateFor(app: _App(), region: 'us-central1')
        .httpsCallable(
          origin,
          'join_team',
          HttpsCallableOptions(timeout: timeout),
        )
        .call(data);
  }

  http.Response json(Object? body, [int status = 200]) => http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: {'content-type': 'application/json'},
  );

  Matcher fails(String code, {Object? message = anything}) => throwsA(
    isA<FirebaseFunctionsException>()
        .having((e) => e.code, 'code', code)
        .having((e) => e.message, 'message', message),
  );

  test('sends the data and the token, and returns the result', () async {
    final result = await call(
      () => json({
        'result': {
          'teamId': 'a',
          'name': 'Zürich',
          'memberCount': 2,
          'teams': ['x'],
        },
      }),
      data: {'inviteCode': 'CODE', 'syncVersion': 1},
    );

    expect(
      sent.url.toString(),
      'https://us-central1-my-project.cloudfunctions.net/join_team',
    );
    expect(sent.method, 'POST');
    expect(sent.headers['Authorization'], 'Bearer token');
    expect(sent.headers['Content-Type'], startsWith('application/json'));
    expect(jsonDecode(sent.body), {
      'data': {'inviteCode': 'CODE', 'syncVersion': 1},
    });
    expect(result, {
      'teamId': 'a',
      'name': 'Zürich',
      'memberCount': 2,
      'teams': ['x'],
    });
  });

  test('sends no token if nobody is signed in', () async {
    await call(() => json({'result': null}), token: null);
    expect(sent.headers, isNot(contains('Authorization')));
  });

  // Without this, a test against the emulator would change the live project.
  test('uses the emulator if one is set', () async {
    await call(() => json({'result': null}), origin: 'http://localhost:5001');
    expect(
      sent.url.toString(),
      'http://localhost:5001/my-project/us-central1/join_team',
    );
  });

  test('gives the code and the text of a refusal', () async {
    await expectLater(
      call(
        () => json({
          'error': {
            'status': 'FAILED_PRECONDITION',
            'message': 'You own this team',
          },
        }, 400),
      ),
      fails('failed-precondition', message: 'You own this team'),
    );
  });

  test('gives the details of a refusal', () async {
    await expectLater(
      call(
        () => json({
          'error': {
            'status': 'NOT_FOUND',
            'message': 'no',
            'details': {'a': 1},
          },
        }, 404),
      ),
      throwsA(
        isA<FirebaseFunctionsException>().having((e) => e.details, 'details', {
          'a': 1,
        }),
      ),
    );
  });

  group('a failure without an answer from our code', () {
    final failures = <String, (String, Future<dynamic> Function())>{
      'no network': (
        'unavailable',
        () => call(() => throw http.ClientException('no route')),
      ),
      'no new token': (
        'unavailable',
        () => call(
          () => json({'result': null}),
          idToken: (_) async => throw Exception('network'),
        ),
      ),
      'a stalled network': (
        'deadline-exceeded',
        () => call(
          () => Completer<http.Response>().future,
          timeout: const Duration(milliseconds: 20),
        ),
      ),
      'an error page': (
        'internal',
        () => call(() => http.Response('<html>403 Forbidden</html>', 403)),
      ),
      'an answer that is not a result': ('internal', () => call(() => json(1))),
      'an error with no status': (
        'internal',
        () => call(() => json({'error': {}}, 500)),
      ),
    };
    failures.forEach((name, expected) {
      final (code, run) = expected;
      test('$name: $code, in plain words', () async {
        final Object error;
        try {
          fail('no error: ${await run()}');
        } on FirebaseFunctionsException catch (e) {
          expect(e.code, code);
          error = e;
        }
        final text = userMessageFor(error);
        expect(text, contains(' '));
        expect(text.toLowerCase(), isNot(contains(code)));
      });
    });
  });

  group('registerOnWindows', () {
    final before = FirebaseFunctionsPlatform.instance;
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      FirebaseFunctionsPlatform.instance = before;
    });

    test('replaces the plugin on Windows', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      HttpFirebaseFunctions.registerOnWindows();
      expect(FirebaseFunctionsPlatform.instance, isA<HttpFirebaseFunctions>());
    });

    test('keeps the plugin on a phone', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      HttpFirebaseFunctions.registerOnWindows();
      expect(FirebaseFunctionsPlatform.instance, same(before));
    });
  });
}
