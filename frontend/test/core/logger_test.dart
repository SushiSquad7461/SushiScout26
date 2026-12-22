import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/logger.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// Keeps each event as the JSON text that would go over the network.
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
  const logger = Logger('FIRESTORE');
  late _RecordingTransport transport;

  Future<void> enableSentry() => Sentry.init((options) {
    options.dsn = 'https://key@example.invalid/1';
    options.transport = transport;
  });

  setUp(() => transport = _RecordingTransport());
  tearDown(Sentry.close);

  Future<Map<String, dynamic>> onlyEvent() async {
    await pumpEventQueue(times: 100);
    return jsonDecode(transport.sent.single) as Map<String, dynamic>;
  }

  test('an error reaches Sentry with its type, code and stack', () async {
    await enableSentry();
    logger.e(
      'Firestore rejected a write',
      error: FirebaseException(
        plugin: 'cloud_firestore',
        code: 'permission-denied',
      ),
      stackTrace: StackTrace.current,
    );

    final event = await onlyEvent();
    expect(event['logger'], 'FIRESTORE');
    expect(event['level'], 'error');
    expect(event['message']['formatted'], 'Firestore rejected a write');
    expect(event['tags'], {
      'error_type': 'FirebaseException',
      'error_code': 'cloud_firestore/permission-denied',
    });
    expect(jsonEncode(event['threads']), contains('logger_test.dart'));
  });

  test('a fatal error reaches Sentry as fatal', () async {
    await enableSentry();
    logger.f('Cannot start', error: StateError('x'));

    final event = await onlyEvent();
    expect(event['level'], 'fatal');
    expect(event['tags'], {'error_type': 'StateError'});
  });

  test('no error text and no data leave the device', () async {
    await enableSentry();
    logger.e(
      'Firestore rejected a write',
      error: FirebaseException(
        plugin: 'cloud_firestore',
        code: 'not-found',
        message: 'No document: matches/abc by scout@example.com',
      ),
      stackTrace: StackTrace.current,
      data: {'scouterName': 'Zoe', 'token': 'secret-token'},
    );
    logger.e('Second', error: 'comment: robot is slow');
    await pumpEventQueue(times: 100);

    expect(transport.sent, hasLength(2));
    final all = transport.sent.join();
    for (final private in [
      'scout@example.com',
      'matches/abc',
      'Zoe',
      'secret-token',
      'robot is slow',
    ]) {
      expect(all, isNot(contains(private)));
    }
  });

  test('a warning and below stay on the device', () async {
    await enableSentry();
    logger.w('offline', error: StateError('x'));
    logger.i('info');
    logger.d('debug');
    await pumpEventQueue(times: 100);

    expect(transport.sent, isEmpty);
  });

  test('nothing is sent when Sentry is off', () async {
    expect(Sentry.isEnabled, isFalse);
    logger.e('Firestore rejected a write', error: StateError('x'));
    await pumpEventQueue(times: 100);

    expect(transport.sent, isEmpty);
  });
}
