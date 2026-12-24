import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/sentry_config.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// Keeps each envelope item as the text that would go over the network.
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
  SentryFlutterOptions configured({String environment = 'production'}) {
    final options = SentryFlutterOptions(dsn: 'https://key@example.invalid/1');
    configureSentry(options, environment: environment);
    return options;
  }

  test('no personal data and no print output leave the device', () {
    final options = configured();

    expect(options.sendDefaultPii, isFalse);
    // debugPrint calls in this app quote raw error text. With breadcrumbs on,
    // a release build attaches those lines to the next report.
    expect(options.enablePrintBreadcrumbs, isFalse);
  });

  test('an error leaves the device without its text', () async {
    final event = SentryEvent(
      exceptions: [
        SentryException(type: 'StateError', value: 'scout@example.com'),
      ],
    );
    event.contexts['flutter_error_details'] = {'information': 'Text("Zoe")'};

    final sent = (await configured().beforeSend!(event, Hint()))!;

    expect(sent.exceptions!.single.type, 'StateError');
    expect(sent.exceptions!.single.value, isEmpty);
    expect(sent.contexts.containsKey('flutter_error_details'), isFalse);
  });

  // The tests above check each setting. This one checks what the SDK sends.
  test('a crash after a print sends neither text', () async {
    addTearDown(Sentry.close);
    final transport = _RecordingTransport();
    await Sentry.init(
      (options) => options.transport = transport,
      // ignore: invalid_use_of_internal_member
      options: configured(),
      appRunner: () {
        // ignore: avoid_print
        print('Event read failed: scout@example.com');
        throw StateError('robot is slow');
      },
    );

    // Do not use pumpEventQueue. See waitUntil in logger_test.dart.
    final timer = Stopwatch()..start();
    while (transport.sent.isEmpty &&
        timer.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final event = transport.sent.single;
    expect(event, contains('StateError'));
    expect(event, isNot(contains('robot is slow')));
    expect(event, isNot(contains('scout@example.com')));
  });

  test('logs are on', () {
    expect(configured().enableLogs, isTrue);
  });

  test('production samples one trace in ten', () {
    expect(configured().tracesSampleRate, 0.1);
    expect(configured().environment, 'production');
  });

  test('other environments keep every trace', () {
    expect(configured(environment: 'development').tracesSampleRate, 1.0);
  });
}
