import 'package:cloud_firestore/cloud_firestore.dart';

/// Which versions of the app can share data. This is not the app version.
///
/// Raise it only when older apps must not sync, for example because the shape
/// of a match report changed. 1.0.0 is 1. Older apps have no sync version. 1.2.0
/// is 2: it gets the games from Firestore, and an older app has only the forms of
/// the 2026 games.
///
/// To stop older apps: release the new app on every platform, then set
/// `minSyncVersion` in the Firestore document `config/app` to the new number. Do
/// this only for a new major version, because all 1.x.x apps must work together.
/// Do it between events. A report that an old app saved offline still has the old number, so
/// the server refuses it when it uploads.
const int syncVersion = 2;

/// The fields that `firestore.rules` needs on each match and event write.
///
/// `syncedAt` is the time that the write reaches the server, so a report that
/// waited offline still passes.
Map<String, dynamic> syncStamp() => {
  'syncVersion': syncVersion,
  'syncedAt': FieldValue.serverTimestamp(),
};
