import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../data/repositories/rejected_writes.dart';
import '../providers/auth_provider.dart';

/// Tells the scout when the server refuses a save or an edit.
///
/// Goes in `MaterialApp.builder`, so one banner covers every screen. The form
/// has usually closed by the time the server answers. A banner is used rather
/// than a snack bar because it stays until the scout acts on it.
class RejectedWriteBanner extends ConsumerWidget {
  final Widget child;

  const RejectedWriteBanner({super.key, required this.child});

  static const _maxListed = 3;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(rejectedWritesProvider, (_, writes) {
      final messenger = ScaffoldMessenger.of(context)
        ..removeCurrentMaterialBanner();
      if (writes.isEmpty) return;

      final colorScheme = Theme.of(context).colorScheme;
      final notifier = ref.read(rejectedWritesProvider.notifier);
      final buttonStyle = TextButton.styleFrom(
        foregroundColor: colorScheme.onErrorContainer,
      );
      messenger.showMaterialBanner(
        MaterialBanner(
          backgroundColor: colorScheme.errorContainer,
          leading: Icon(
            Icons.error_outline,
            color: colorScheme.onErrorContainer,
          ),
          // Scroll a long message, so the buttons stay on the screen and the
          // form keeps some room while the keyboard is open.
          content: Builder(
            builder: (context) {
              final visibleHeight =
                  MediaQuery.sizeOf(context).height -
                  MediaQuery.viewInsetsOf(context).bottom;
              return ConstrainedBox(
                constraints: BoxConstraints(maxHeight: visibleHeight / 4),
                child: SingleChildScrollView(
                  child: Text(
                    _describe(writes),
                    style: TextStyle(color: colorScheme.onErrorContainer),
                  ),
                ),
              );
            },
          ),
          actions: [
            TextButton(
              style: buttonStyle,
              onPressed: notifier.discardAll,
              child: const Text('Discard'),
            ),
            TextButton(
              style: buttonStyle,
              onPressed: () => _retry(ref),
              child: const Text('Try again'),
            ),
          ],
        ),
      );
    });
    return child;
  }

  /// Refreshes the team claims, then sends the rejected writes again. The rules
  /// read the claims from the ID token, which can be an hour out of date, so
  /// without this a retry can fail after the membership is already fixed.
  static Future<void> _retry(WidgetRef ref) async {
    final notifier = ref.read(rejectedWritesProvider.notifier);
    try {
      await ref
          .read(authServiceProvider)
          .forceRefreshClaims()
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      // Offline: Firestore queues the retry and sends it after it reconnects.
    }
    notifier.retryAll();
  }

  static String _describe(List<RejectedWrite> writes) {
    final count = writes.length == 1 ? 'a change' : '${writes.length} changes';
    final hidden = writes.length - _maxListed;
    return [
      'The server rejected $count:',
      for (final write in writes.take(_maxListed)) '• ${write.message}',
      if (hidden > 0) '• and $hidden more',
      'Keep the app open and tell your scouting lead.',
    ].join('\n');
  }
}
