import 'package:sentry_flutter/sentry_flutter.dart';

/// The Sentry settings, apart from the DSN.
///
/// A report must hold no personal data and no scouting data. See the rule in
/// logger.dart.
void configureSentry(
  SentryFlutterOptions options, {
  required String environment,
}) {
  // Add no IP address or other personal data to a report.
  options.sendDefaultPii = false;
  // Release builds attach print and debugPrint lines to reports by default.
  // Some of those lines quote raw error text.
  options.enablePrintBreadcrumbs = false;
  options.environment = environment;
  options.tracesSampleRate = environment == 'production' ? 0.1 : 1.0;
  options.enableLogs = true;
  options.beforeSend = (event, hint) => _dropErrorText(event);
}

/// The SDK catches the errors that the app does not, with their text.
SentryEvent _dropErrorText(SentryEvent event) {
  for (final exception in event.exceptions ?? <SentryException>[]) {
    exception.value = '';
  }
  // Flutter's diagnostics can quote the text of a widget on the screen.
  event.contexts.remove('flutter_error_details');
  return event;
}
