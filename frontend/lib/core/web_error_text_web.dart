import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// Removes the error text from each report of the JavaScript SDK. Call this
/// after Sentry starts. It does nothing when the SDK did not load.
void dropJavaScriptErrorText() {
  final sentry = globalContext['Sentry'] as JSObject?;
  sentry?.callMethod('addEventProcessor'.toJS, _dropText.toJS);
}

JSObject _dropText(JSObject event, JSAny? hint) {
  final exception = event['exception'] as JSObject?;
  final values = exception?['values'] as JSArray<JSObject>?;
  for (final value in values?.toDart ?? <JSObject>[]) {
    value['value'] = ''.toJS;
  }
  event.delete('message'.toJS);
  // The SDK copies a rejected object into `extra`, with all its fields.
  event.delete('extra'.toJS);
  return event;
}
