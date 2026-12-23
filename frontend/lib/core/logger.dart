import 'dart:async';
import 'dart:developer' as developer;

import 'package:firebase_core/firebase_core.dart' show FirebaseException;
import 'package:sentry_flutter/sentry_flutter.dart'
    show Sentry, SentryAttribute, SentryEvent, SentryLevel, SentryMessage;

/// Severity levels for logging
enum LogLevel { verbose, debug, info, warning, error, fatal }

/// A structured logging utility for the app
///
/// Provides consistent logging format with support for:
/// - Different log levels
/// - Structured data (JSON-like)
/// - Source location tracking
/// - Automatic error reporting integration
class Logger {
  final String name;

  const Logger(this.name);

  /// Log a verbose message (detailed debugging)
  void v(String message, {Map<String, dynamic>? data}) {
    _log(LogLevel.verbose, message, data: data);
  }

  /// Log a debug message
  void d(String message, {Map<String, dynamic>? data}) {
    _log(LogLevel.debug, message, data: data);
  }

  /// Log an info message. [message] goes to Sentry Logs, so the rule of [e]
  /// applies to it. The same holds for [w].
  void i(String message, {Map<String, dynamic>? data}) {
    _log(LogLevel.info, message, data: data);
  }

  /// Log a warning
  void w(
    String message, {
    dynamic error,
    StackTrace? stackTrace,
    Map<String, dynamic>? data,
  }) {
    _log(
      LogLevel.warning,
      message,
      error: error,
      stackTrace: stackTrace,
      data: data,
    );
  }

  /// Log an error, and report it to Sentry when Sentry is on.
  ///
  /// [message] leaves the device, so keep it a fixed text with no names,
  /// emails or scouting data. Put those in [data], which does not.
  void e(
    String message, {
    dynamic error,
    StackTrace? stackTrace,
    Map<String, dynamic>? data,
  }) {
    _log(
      LogLevel.error,
      message,
      error: error,
      stackTrace: stackTrace,
      data: data,
    );
  }

  /// Log a fatal error. Reports to Sentry in the same way as [e].
  void f(
    String message, {
    dynamic error,
    StackTrace? stackTrace,
    Map<String, dynamic>? data,
  }) {
    _log(
      LogLevel.fatal,
      message,
      error: error,
      stackTrace: stackTrace,
      data: data,
    );
  }

  void _log(
    LogLevel level,
    String message, {
    dynamic error,
    StackTrace? stackTrace,
    Map<String, dynamic>? data,
  }) {
    // Only log in debug mode for verbose and debug levels
    if ((level == LogLevel.verbose || level == LogLevel.debug)) {
      assert(() {
        _printLog(
          level,
          message,
          error: error,
          stackTrace: stackTrace,
          data: data,
        );
        return true;
      }());
      return;
    }

    _printLog(level, message, error: error, stackTrace: stackTrace, data: data);

    _sendToSentryLogs(level, message, error);

    // Report errors and fatals to crash reporting service
    if (level == LogLevel.error || level == LogLevel.fatal) {
      _reportToCrashReporting(
        level,
        message,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _printLog(
    LogLevel level,
    String message, {
    dynamic error,
    StackTrace? stackTrace,
    Map<String, dynamic>? data,
  }) {
    final emoji = _getEmoji(level);
    final levelString = level.name.toUpperCase();
    final timestamp = DateTime.now().toIso8601String();

    final buffer = StringBuffer();
    buffer.writeln('$emoji [$levelString] $name: $message');
    buffer.writeln('   📅 $timestamp');

    if (data != null && data.isNotEmpty) {
      buffer.writeln(
        '   📦 ${data.entries.map((e) => '${e.key}=${e.value}').join(', ')}',
      );
    }

    if (error != null) {
      buffer.writeln('   ❌ Error: $error');
    }

    if (stackTrace != null) {
      buffer.writeln('   📍 Stack trace:\n$stackTrace');
    }

    // Use developer.log for better IDE integration
    developer.log(
      buffer.toString(),
      name: name,
      error: error,
      stackTrace: stackTrace,
      level: _getLogLevelValue(level),
    );
  }

  String _getEmoji(LogLevel level) {
    return switch (level) {
      LogLevel.verbose => '💬',
      LogLevel.debug => '🐛',
      LogLevel.info => 'ℹ️',
      LogLevel.warning => '⚠️',
      LogLevel.error => '❌',
      LogLevel.fatal => '💥',
    };
  }

  int _getLogLevelValue(LogLevel level) {
    return switch (level) {
      LogLevel.verbose => 500,
      LogLevel.debug => 700,
      LogLevel.info => 800,
      LogLevel.warning => 900,
      LogLevel.error => 1000,
      LogLevel.fatal => 1200,
    };
  }

  /// The error's type and code, never its text: a server error can quote a
  /// document path or a value that a scout typed.
  (String?, String?) _describe(dynamic error) {
    if (error is FirebaseException) {
      // The web build shortens class names, so name this common one here.
      return ('FirebaseException', '${error.plugin}/${error.code}');
    }
    return (error?.runtimeType.toString(), null);
  }

  void _sendToSentryLogs(LogLevel level, String message, dynamic error) {
    if (!Sentry.isEnabled) return;

    final (type, code) = _describe(error);
    final attributes = {
      'logger': SentryAttribute.string(name),
      if (type != null) 'error_type': SentryAttribute.string(type),
      if (code != null) 'error_code': SentryAttribute.string(code),
    };
    final send = switch (level) {
      LogLevel.info => Sentry.logger.info,
      LogLevel.warning => Sentry.logger.warn,
      LogLevel.error => Sentry.logger.error,
      LogLevel.fatal => Sentry.logger.fatal,
      // Debug lines stay on the device.
      LogLevel.verbose || LogLevel.debug => null,
    };
    send?.call(message, attributes: attributes);
  }

  void _reportToCrashReporting(
    LogLevel level,
    String message, {
    dynamic error,
    StackTrace? stackTrace,
  }) {
    if (!Sentry.isEnabled) return;

    final (type, code) = _describe(error);

    unawaited(
      Sentry.captureEvent(
        SentryEvent(
          level: level == LogLevel.fatal
              ? SentryLevel.fatal
              : SentryLevel.error,
          logger: name,
          message: SentryMessage(message),
          tags: {'error_type': ?type, 'error_code': ?code},
          // Without this, Sentry merges different errors that were logged
          // from the same line.
          fingerprint: [name, message, ?type, ?code],
        ),
        stackTrace: stackTrace,
      ),
    );
  }
}

/// Global logger instances for different components
class Loggers {
  static const Logger api = Logger('API');
  static const Logger database = Logger('DB');
  static const Logger sync = Logger('SYNC');
  static const Logger ui = Logger('UI');
  static const Logger repository = Logger('REPO');
  static const Logger auth = Logger('AUTH');
}
