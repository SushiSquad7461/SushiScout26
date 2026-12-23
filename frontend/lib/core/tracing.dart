import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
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
  } on FirebaseFunctionsException catch (e) {
    status = _statusOf(e.code);
    rethrow;
  } finally {
    unawaited(transaction.finish(status: status));
  }
}

/// A refusal, for example a wrong invite code, is not a fault of the server.
SpanStatus _statusOf(String code) => switch (code) {
  'invalid-argument' => const SpanStatus.invalidArgument(),
  'not-found' => const SpanStatus.notFound(),
  'already-exists' => const SpanStatus.alreadyExists(),
  'permission-denied' => const SpanStatus.permissionDenied(),
  'unauthenticated' => const SpanStatus.unauthenticated(),
  'failed-precondition' => const SpanStatus.failedPrecondition(),
  'resource-exhausted' => const SpanStatus.resourceExhausted(),
  'unimplemented' => const SpanStatus.unimplemented(),
  'unavailable' => const SpanStatus.unavailable(),
  'deadline-exceeded' => const SpanStatus.deadlineExceeded(),
  _ => const SpanStatus.internalError(),
};
