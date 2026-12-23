import 'dart:convert';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/tracing.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

class _RecordingTransport implements Transport {
  final sent = <String>[];

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    for (final item in envelope.items) {
      sent.add(utf8.decode(await item.dataFactory()));
    }
    return envelope.header.eventId;
  }
}

void main() {
  late _RecordingTransport transport;

  Future<void> enableSentry() => Sentry.init((options) {
    options.dsn = 'https://key@example.invalid/1';
    options.transport = transport;
    options.tracesSampleRate = 1.0;
  });

  setUp(() => transport = _RecordingTransport());
  tearDown(Sentry.close);

  Future<Map<String, dynamic>> onlyTransaction() async {
    final timer = Stopwatch()..start();
    while (transport.sent.isEmpty &&
        timer.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return jsonDecode(transport.sent.single) as Map<String, dynamic>;
  }

  test('a call is timed under its name and returns its result', () async {
    await enableSentry();

    expect(await traced('join_team', 'function.call', () async => 7), 7);

    final event = await onlyTransaction();
    expect(event['type'], 'transaction');
    expect(event['transaction'], 'join_team');
    expect(event['contexts']['trace']['op'], 'function.call');
    expect(event['contexts']['trace']['status'], 'ok');
  });

  test('a failed call keeps its error and sends no error text', () async {
    await enableSentry();
    final error = StateError('scout@example.com');

    await expectLater(
      traced('join_team', 'function.call', () async => throw error),
      throwsA(same(error)),
    );

    final event = await onlyTransaction();
    expect(event['contexts']['trace']['status'], 'internal_error');
    expect(transport.sent.join(), isNot(contains('scout@example.com')));
  });

  test('a refusal keeps its own status', () async {
    await enableSentry();

    await expectLater(
      traced(
        'join_team',
        'function.call',
        () async => throw FirebaseFunctionsException(
          code: 'not-found',
          message: 'Invalid invite code',
        ),
      ),
      throwsA(isA<FirebaseFunctionsException>()),
    );

    final event = await onlyTransaction();
    expect(event['contexts']['trace']['status'], 'not_found');
  });

  test('a call runs when Sentry is off', () async {
    expect(await traced('join_team', 'function.call', () async => 7), 7);
    expect(transport.sent, isEmpty);
  });
}
