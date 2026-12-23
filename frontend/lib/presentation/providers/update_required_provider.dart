import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/sync_version.dart';
import 'auth_provider.dart';

/// The `config/app` document. Only a signed-in user can read it.
final appConfigProvider = StreamProvider<Map<String, dynamic>?>((ref) {
  if (ref.watch(currentUserIdProvider) == null) return Stream.value(null);
  return FirebaseFirestore.instance
      .doc('config/app')
      .snapshots()
      .map((snapshot) => snapshot.data());
});

/// Whether this app is too old to sync.
///
/// False when the document cannot be read. A scout with no connection must be
/// able to work, and the Firestore rules still refuse an old app.
final updateRequiredProvider = Provider<bool>((ref) {
  final minimum = ref.watch(appConfigProvider).value?['minSyncVersion'];
  return minimum is num && minimum > syncVersion;
});
