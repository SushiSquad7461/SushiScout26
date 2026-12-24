import 'package:flutter/material.dart';

/// Shows [message] with an "Undo" button. [undo] gets a function to call if the
/// server refuses the write. That happens if somebody else just deleted the
/// report for good.
void showUndoSnackBar(
  ScaffoldMessengerState messenger, {
  required String message,
  required void Function(VoidCallback onRejected) undo,
}) {
  messenger.showSnackBar(
    SnackBar(
      content: Text(message),
      duration: const Duration(seconds: 6),
      // By default, a bar with a button stays until somebody closes it.
      persist: false,
      action: SnackBarAction(
        label: "Undo",
        onPressed: () => undo(() {
          if (!messenger.mounted) return;
          messenger.showSnackBar(
            const SnackBar(
              content: Text(
                "Couldn't undo. Somebody may have deleted the report for good.",
              ),
            ),
          );
        }),
      ),
    ),
  );
}
