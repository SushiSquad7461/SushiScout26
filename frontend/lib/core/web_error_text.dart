/// On web, a second Sentry SDK in JavaScript catches the errors that come from
/// JavaScript, for example from the Firebase libraries. Those reports do not
/// pass the Dart `beforeSend` in sentry_config.dart.
library;

export 'web_error_text_stub.dart'
    if (dart.library.js_interop) 'web_error_text_web.dart';
