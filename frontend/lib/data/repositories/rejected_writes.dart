import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A write that the server refused after the app already reported success.
class RejectedWrite {
  /// What was lost, in words a scout understands.
  final String message;

  /// Sends the same data again. This holds the only remaining copy: Firestore
  /// rolls a rejected write back out of its local cache.
  final void Function() retry;

  const RejectedWrite({required this.message, required this.retry});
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
