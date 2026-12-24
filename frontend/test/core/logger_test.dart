import 'dart:convert';
import 'dart:io';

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
  late List<SentryLog> logs;

  Future<void> enableSentry() => Sentry.init((options) {
    options.dsn = 'https://key@example.invalid/1';
    options.transport = transport;
    options.enableLogs = true;
    // Logs go out in batches. Read each one here, before that.
    options.beforeSendLog = (log) {
      logs.add(log);
      return log;
    };
  });

  setUp(() {
    transport = _RecordingTransport();
    logs = [];
  });
  tearDown(Sentry.close);

  /// Waits until [done] is true.
  ///
  /// Do not use [pumpEventQueue] here. On Linux, Sentry starts a process to
  /// read the device memory before it sends an event. A fixed number of event
  /// loop turns can end before that process does.
  Future<void> waitUntil(bool Function() done) async {
    final timer = Stopwatch()..start();
    while (!done() && timer.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> waitForEvents(int count) =>
      waitUntil(() => transport.sent.length >= count);

  Future<Map<String, dynamic>> onlyEvent() async {
    await waitForEvents(1);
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
    await waitForEvents(2);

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

  test(
    'info and above reach Sentry Logs, without error text or data',
    () async {
      await enableSentry();
      logger.d('debug line');
      logger.i('info line', data: {'scouterName': 'Zoe'});
      logger.w('warn line', error: StateError('robot is slow'));
      logger.e('error line', error: StateError('scout@example.com'));
      await waitUntil(() => logs.length >= 3);

      expect(logs.map((log) => (log.level, log.body)), [
        (SentryLogLevel.info, 'info line'),
        (SentryLogLevel.warn, 'warn line'),
        (SentryLogLevel.error, 'error line'),
      ]);
      expect(logs[1].attributes['logger']?.value, 'FIRESTORE');
      expect(logs[1].attributes['error_type']?.value, 'StateError');
      final all = jsonEncode([for (final log in logs) log.toJson()]);
      for (final private in ['Zoe', 'robot is slow', 'scout@example.com']) {
        expect(all, isNot(contains(private)));
      }
    },
  );

  test('a warning and below do not create an issue', () async {
    await enableSentry();
    logger.w('offline', error: StateError('x'));
    logger.i('info');
    logger.d('debug');
    // An error goes last. When it arrives, the others had time to arrive too.
    logger.e('marker');

    final event = await onlyEvent();
    expect(event['message']['formatted'], 'marker');
  });

  // A build with no DSN never starts Sentry.
  test('logging works when Sentry is off', () {
    expect(Sentry.isEnabled, isFalse);
    logger.i('info line');
    logger.e('Firestore rejected a write', error: StateError('x'));
  });

  // `v` and `d` stay on the device. The message of every other call goes to
  // Sentry, so it must be a fixed text.
  test('no log call in the app builds its message from a value', () {
    final source = [
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File && file.path.endsWith('.dart'))
          file.readAsStringSync(),
    ].join('\n');
    const call = r'\b(?:_logger|Loggers\.\w+)\.[iwef]\(';
    const fixedText = r"""\s*(?:'[^'$]*'\s*|"[^"$]*"\s*)+[,)]""";

    // If the names change, this test must not pass with nothing to check.
    expect(RegExp(call).allMatches(source), isNotEmpty);
    expect([
      for (final match in RegExp(
        '$call(?!$fixedText)\\s*.*',
      ).allMatches(source))
        match[0],
    ], isEmpty);
  });
}
