// This test needs a browser, so a plain `flutter test` skips it. To run it:
//   dart run test:test -p chrome test/core/web_error_text_web_test.dart
// `flutter test --platform chrome` cannot load a test on Windows (Flutter
// 3.41), so this file uses package:test and no Flutter code.
// ignore_for_file: depend_on_referenced_packages
@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:frontend/core/web_error_text.dart';
import 'package:test/test.dart';

@JS('JSON.parse')
external JSObject _parse(String text);

@JS('JSON.stringify')
external String _stringify(JSObject value);

void main() {
  tearDown(() => globalContext.delete('Sentry'.toJS));

  /// The report that is left after the app's filter, as JSON.
  Map<String, dynamic> filtered(Map<String, dynamic> report) {
    JSFunction? filter;
    final sentry = JSObject();
    sentry['addEventProcessor'] = ((JSFunction processor) {
      filter = processor;
    }).toJS;
    globalContext['Sentry'] = sentry;

    dropJavaScriptErrorText();

    final result =
        filter!.callAsFunction(null, _parse(jsonEncode(report)), JSObject())
            as JSObject;
    return jsonDecode(_stringify(result)) as Map<String, dynamic>;
  }

  test('a JavaScript error leaves the browser without its text', () {
    final report = filtered({
      'message': 'scout@example.com',
      'level': 'error',
      'exception': {
        'values': [
          {'type': 'FirebaseError', 'value': 'No document: matches/abc'},
          {'type': 'TypeError', 'value': 'robot is slow'},
        ],
      },
      'extra': {
        '__serialized__': {'scouterName': 'Zoe'},
      },
    });

    expect(report, {
      'level': 'error',
      'exception': {
        'values': [
          {'type': 'FirebaseError', 'value': ''},
          {'type': 'TypeError', 'value': ''},
        ],
      },
    });
  });

  // An event processor that throws would lose the report.
  test('a report with no exception passes', () {
    expect(filtered({'level': 'info'}), {'level': 'info'});
  });

  test('does nothing if the JavaScript SDK did not load', () {
    expect(globalContext.has('Sentry'), isFalse);
    dropJavaScriptErrorText();
  });
}
