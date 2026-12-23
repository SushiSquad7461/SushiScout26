import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';

double _contrast(Color a, Color b) {
  final lights = [a.computeLuminance() + 0.05, b.computeLuminance() + 0.05]
    ..sort();
  return lights.last / lights.first;
}

void main() {
  const brand = TeamBrands.fallback;

  group('AppTheme', () {
    // The color scheme is written by hand, so nothing else keeps a label
    // apart from its own background.
    for (final brightness in Brightness.values) {
      test('text is legible on every surface in ${brightness.name} mode', () {
        final colors = AppTheme.colorScheme(brand, brightness);
        for (final (name, background, foreground) in [
          ('primary', colors.primary, colors.onPrimary),
          (
            'primaryContainer',
            colors.primaryContainer,
            colors.onPrimaryContainer,
          ),
          ('secondary', colors.secondary, colors.onSecondary),
          (
            'secondaryContainer',
            colors.secondaryContainer,
            colors.onSecondaryContainer,
          ),
          ('tertiary', colors.tertiary, colors.onTertiary),
          (
            'tertiaryContainer',
            colors.tertiaryContainer,
            colors.onTertiaryContainer,
          ),
          ('error', colors.error, colors.onError),
          ('errorContainer', colors.errorContainer, colors.onErrorContainer),
          ('surface', colors.surface, colors.onSurface),
          ('surface, muted', colors.surface, colors.onSurfaceVariant),
          ('inverseSurface', colors.inverseSurface, colors.onInverseSurface),
        ]) {
          expect(
            _contrast(background, foreground),
            greaterThanOrEqualTo(4.5),
            reason: name,
          );
        }
      });
    }

    // The app keeps the stored value of the old color setting.
    test('an old or missing color setting gives the default brand', () {
      for (final id in [null, 'salmon', 'blue', brand.id]) {
        expect(AppTheme.brandFor(id), same(brand), reason: '$id');
      }
    });

    // These are copies, because the forms need `const` colors.
    test('the alliance colors match the brand', () {
      expect(AppTheme.allianceColor('Red'), AppTheme.allianceRed);
      expect(AppTheme.allianceColor('Blue'), AppTheme.allianceBlue);
      expect(AppTheme.allianceRed, isNot(AppTheme.allianceBlue));
    });

  });
}
