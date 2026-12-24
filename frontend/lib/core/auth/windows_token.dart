import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../logger.dart';

/// The server refuses this session for good, for example after a password reset.
const _refusedSession = {
  'invalid-user-token',
  'user-disabled',
  'user-not-found',
  'user-token-expired',
};

/// Connects Firestore only after the signed-in person has a new token.
///
/// On Windows, Firebase does not store a refreshed token. After a restart, the
/// app has the token from before the last join. Firestore then sends the
/// waiting reports with it, the server refuses them, and they are lost.
///
/// Completes when Firestore is connected. Without a network, this tries again
/// until it works, and the reports wait on the device. If the server refuses the
/// session, this signs the person out. Their reports still wait, and Firestore
/// sends them after the next sign-in.
Future<void> connectWithNewToken(
  FirebaseAuth auth,
  FirebaseFirestore firestore, {
  Duration retryDelay = const Duration(seconds: 5),
  Duration tryLimit = const Duration(seconds: 15),
}) async {
  final userId = auth.currentUser?.uid;
  if (userId == null) return;
  await firestore.disableNetwork();
  // A sign-out ends the wait at once. The next sign-in gets a new token, and
  // it fails if Firestore is still disconnected.
  final signedOut = Completer<void>();
  final changes = auth.authStateChanges().listen((user) {
    if (user?.uid != userId && !signedOut.isCompleted) signedOut.complete();
  });
  while (!signedOut.isCompleted && auth.currentUser?.uid == userId) {
    try {
      await Future.any<void>([
        // On a captive portal, a try can get no answer. Without a limit, the
        // app stays offline after the network works again.
        auth.currentUser!.getIdToken(true).timeout(tryLimit),
        signedOut.future,
      ]);
      break;
    } catch (e) {
      if (e is FirebaseAuthException && _refusedSession.contains(e.code)) {
        await auth.signOut();
        break;
      }
      Loggers.auth.d('No new token yet', data: {'error': '$e'});
      await Future.any<void>([
        Future<void>.delayed(retryDelay),
        signedOut.future,
      ]);
    }
  }
  unawaited(changes.cancel());
  await firestore.enableNetwork();
}
