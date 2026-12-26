import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/logger.dart';
import '../../data/games/game.dart';
import 'auth_provider.dart';

/// Set by `--dart-define=LOCAL_GAMES=true`, to look at a game before it is
/// published.
const _localGames = bool.fromEnvironment('LOCAL_GAMES');

/// The published games, as `scripts/games.py` stores them. Only a signed-in user
/// can read them. Offline, Firestore answers from its cache.
final publishedGamesProvider = StreamProvider<Object?>((ref) {
  if (_localGames || ref.watch(currentUserIdProvider) == null) {
    return Stream.value(null);
  }
  return FirebaseFirestore.instance
      .doc('config/games')
      .snapshots()
      .map((snapshot) => snapshot.data()?['json']);
});

/// The published games, or the ones that came with the app if there are none or
/// if this app cannot read them. A scout must always get a form.
final liveGameCatalogProvider = Provider<GameCatalog>((ref) {
  final text = ref.watch(publishedGamesProvider).value;
  if (text == null) return GameCatalog.bundled;
  try {
    return GameCatalog.parse(text as String);
  } catch (e, stackTrace) {
    Loggers.api.e(
      'Could not read the published games',
      error: e,
      stackTrace: stackTrace,
    );
    return GameCatalog.bundled;
  }
});
