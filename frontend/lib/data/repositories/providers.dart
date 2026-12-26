import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../games/game.dart';
import 'firestore_repository.dart';

/// The team whose data the app is currently showing.
///
/// Overridden in `main.dart` from `currentTeamIdProvider`. Defaults to null so
/// widget tests can construct a container without auth.
final activeTeamIdProvider = Provider<String?>((ref) => null);

/// The games that the app can scout.
///
/// Overridden in `main.dart` with the published games. Defaults to the ones that
/// came with the app, so widget tests need no Firebase.
final gameCatalogProvider = Provider<GameCatalog>((ref) => GameCatalog.bundled);

/// The app's single data repository.
///
/// Overridden in `main.dart` with a real `FirebaseFirestore` instance scoped to
/// the active team. Firestore's own on-disk persistence is the offline store —
/// there is no second local database.
final firestoreRepositoryProvider = Provider<FirestoreRepository>((ref) {
  throw UnimplementedError('Initialize with proper Firebase instance');
});
