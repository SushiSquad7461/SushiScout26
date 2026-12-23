import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../theme/app_theme.dart';

/// Replaces the app when its version is too old to sync. The server would
/// refuse each report, so the scout must not start one.
class UpdateRequiredScreen extends StatelessWidget {
  const UpdateRequiredScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(AppTheme.spacingLg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.system_update,
                  size: 48,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(height: AppTheme.spacingMd),
                Text(
                  'Update SushiScout',
                  style: theme.textTheme.headlineSmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: AppTheme.spacingSm),
                const Text(
                  // Hosting lets a browser keep the old files for 5 minutes.
                  kIsWeb
                      ? 'This version is too old to sync with your team. '
                            'Reload this page. If you still see this message, '
                            'wait 5 minutes and reload again.'
                      : 'This version is too old to sync with your team. '
                            'Install the latest version, then open the app '
                            'again.',
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
