import 'dart:async';

import 'package:sentry_flutter/sentry_flutter.dart';

/// Times [run] as a Sentry trace. Only [name], [operation], the duration and
/// whether it failed leave the device, so keep [name] a fixed text.
Future<T> traced<T>(
  String name,
  String operation,
  Future<T> Function() run,
) async {
  // A no-op span when Sentry is off.
  final transaction = Sentry.startTransaction(name, operation);
  var status = const SpanStatus.internalError();
  try {
    final result = await run();
    status = const SpanStatus.ok();
    return result;
  } finally {
    unawaited(transaction.finish(status: status));
  }
}
