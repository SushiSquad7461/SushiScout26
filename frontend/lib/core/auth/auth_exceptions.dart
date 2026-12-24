import 'package:cloud_functions/cloud_functions.dart';
import '../errors/error_mapper.dart';

/// The text to show a person for [error]: our own or the server's message, or
/// else a plain sentence. `toString()` would add exception names and codes.
String userMessageFor(Object error) {
  final message = switch (error) {
    // The sign-in puts the text of any unknown error in this one.
    AuthExceptionNetworkError() => null,
    AuthException(:final message) => message,
    FirebaseFunctionsException(:final message) => message,
    _ => null,
  };
  // With no server message, the functions SDK sends the bare code: "INTERNAL",
  // "DEADLINE EXCEEDED", or on the web "internal".
  if (message == null ||
      !message.contains(' ') ||
      message == message.toUpperCase()) {
    return ErrorMapper.toUserMessage(error);
  }
  return message;
}

class AuthException implements Exception {
  final String message;
  final String? code;
  
  const AuthException(this.message, {this.code});
  
  @override
  String toString() => 'AuthException: $message';
}

class AuthExceptionNotSignedIn extends AuthException {
  const AuthExceptionNotSignedIn() : super('User is not signed in');
}

class AuthExceptionUserNotFound extends AuthException {
  const AuthExceptionUserNotFound() : super('User profile not found');
}

class AuthExceptionTeamNotFound extends AuthException {
  const AuthExceptionTeamNotFound() : super('Team not found');
}

class AuthExceptionInvalidInviteCode extends AuthException {
  const AuthExceptionInvalidInviteCode() : super('Invalid invite code');
}

class AuthExceptionAlreadyInTeam extends AuthException {
  const AuthExceptionAlreadyInTeam() : super('Already a member of this team');
}

class AuthExceptionCannotLeaveTeam extends AuthException {
  const AuthExceptionCannotLeaveTeam() : super('Transfer ownership before you leave the team');
}

class AuthExceptionNetworkError extends AuthException {
  const AuthExceptionNetworkError([super.message = 'Network error']);
}

class AuthExceptionWeakPassword extends AuthException {
  const AuthExceptionWeakPassword()
      : super('Password must be at least 8 characters with uppercase, lowercase, and number');
}

class AuthExceptionInvalidEmail extends AuthException {
  const AuthExceptionInvalidEmail() : super('Please enter a valid email address');
}

class AuthExceptionWrongPassword extends AuthException {
  const AuthExceptionWrongPassword() : super('Incorrect email or password');
}

class AuthExceptionTooManyAttempts extends AuthException {
  const AuthExceptionTooManyAttempts()
      : super('Too many failed attempts. Please try again later');
}
