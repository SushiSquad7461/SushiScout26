import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/sentry_config.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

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
