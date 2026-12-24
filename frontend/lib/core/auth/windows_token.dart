import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../logger.dart';

/// Connects Firestore only after the signed-in person has a new token.
///
/// On Windows, Firebase does not store a refreshed token. After a restart, the
/// app has the token from before the last join. Firestore then sends the
/// waiting reports with it, the server refuses them, and they are lost.
///
/// Completes when Firestore is connected. Without a network, this tries again
/// until it works, and the reports wait on the device.
Future<void> connectWithNewToken(
  FirebaseAuth auth,
  FirebaseFirestore firestore, {
  Duration retryDelay = const Duration(seconds: 5),
}) async {
  final userId = auth.currentUser?.uid;
  if (userId == null) return;
  await firestore.disableNetwork();
  // A sign-out ends the wait. The next sign-in gets a new token.
  while (auth.currentUser?.uid == userId) {
    try {
      await auth.currentUser?.getIdToken(true);
      break;
    } catch (e) {
      Loggers.auth.d('No new token yet', data: {'error': '$e'});
      await Future<void>.delayed(retryDelay);
    }
  }
  await firestore.enableNetwork();
}
