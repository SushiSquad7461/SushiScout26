import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What a match write does, so a later write can replace a rejected one.
enum MatchWriteKind {
  create,
  update,
  delete;

  /// Whether a rejected [older] write to the same match is out of date once
  /// this write is made. An update does not replace a rejected create, because
  /// only the create carries `isDeleted`, which every match query filters on.
  bool supersedes(MatchWriteKind older) => switch (this) {
    create || delete => true,
    update => older == update,
  };
}

/// A save or an edit that the server refused after the app reported success.
///
/// A refused trash, restore or delete is not one of these. It loses no
/// scouting data, and the match goes back to how it was.
class RejectedWrite {
  final String matchId;
  final MatchWriteKind kind; // create or update

  /// What was lost, in words a scout understands.
  final String message;

  /// Sends the same data again. This holds the only remaining copy: Firestore
  /// rolls a rejected write back out of its local cache.
  final void Function() retry;

  const RejectedWrite({
    required this.matchId,
    required this.kind,
    required this.message,
    required this.retry,
  });
}

/// Rejected writes the scout has not handled yet, oldest first.
///
/// Known bound: this list is in memory. Firestore reports a rejection only to
/// the app session that made the write. If the app closes while a write is
/// still queued, a rejection after the restart reaches nobody.
class RejectedWritesNotifier extends Notifier<List<RejectedWrite>> {
  @override
  List<RejectedWrite> build() => const [];

  void add(RejectedWrite write) => state = [...state, write];

  /// Drops the rejected writes that a new write to the same match replaces.
  /// Without this, "Try again" would send old data over the newer data.
  void removeSuperseded(String matchId, MatchWriteKind newer) {
    final kept = [
      for (final write in state)
        if (write.matchId != matchId || !newer.supersedes(write.kind)) write,
    ];
    if (kept.length != state.length) state = kept;
  }

  void discardAll() => state = const [];

  void retryAll() {
    final writes = state;
    // Clear first, so a retry that is rejected again is a new entry.
    state = const [];
    for (final write in writes) {
      write.retry();
    }
  }
}

final rejectedWritesProvider =
    NotifierProvider<RejectedWritesNotifier, List<RejectedWrite>>(
      RejectedWritesNotifier.new,
    );
