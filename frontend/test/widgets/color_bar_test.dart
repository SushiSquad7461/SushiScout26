import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';
import 'package:frontend/presentation/widgets/color_bar.dart';

/// The bars and bands here are [ColoredBox]es with no child. Such a box
/// collapses to zero in an axis with loose constraints: it keeps its space
/// but paints nothing. That shipped twice, so these tests measure the painted
/// boxes and not the widget around them, which always has its fixed size.
void main() {
  const brand = TeamBrands.fallback;

  Future<void> pump(WidgetTester tester, Widget home) =>
      tester.pumpWidget(MaterialApp(theme: AppTheme.dark(brand), home: home));

  const bottom = PreferredSize(
    preferredSize: Size.fromHeight(AppTheme.colorBarThickness),
    child: ColorBar(brand: brand),
  );

  for (final (place, screen, thickness) in <(String, Widget, double)>[
    (
      'the body',
      const Scaffold(body: ColorBar(brand: brand)),
      AppTheme.colorBarThickness,
    ),
    (
      'an app bar',
      Scaffold(appBar: AppBar(bottom: bottom)),
      AppTheme.colorBarThickness,
    ),
    (
      'the dashboard sliver app bar',
      const Scaffold(
        body: CustomScrollView(
          slivers: [SliverAppBar(pinned: true, bottom: bottom)],
        ),
      ),
      AppTheme.colorBarThickness,
    ),
    (
      'the action bar',
      Scaffold(
        bottomNavigationBar: BrandActionBar(
          brand: brand,
          label: 'start scouting',
          onPressed: () {},
        ),
      ),
      7,
    ),
  ]) {
    testWidgets('ColorBar paints every segment in $place', (tester) async {
      await pump(tester, screen);

      final segments = find.descendant(
        of: find.byType(ColorBar),
        matching: find.byType(ColoredBox),
      );
      expect(segments, findsNWidgets(brand.accents.length));
      for (var i = 0; i < brand.accents.length; i++) {
        final segment = tester.getRect(segments.at(i));
        expect(segment.height, thickness, reason: 'segment $i: $segment');
        expect(segment.width, greaterThan(0), reason: 'segment $i: $segment');
        expect(segment.top, inInclusiveRange(0, 600), reason: 'segment $i');
      }
    });
  }

  testWidgets('BrandSkewField paints bands at full width', (tester) async {
    await pump(
      tester,
      const Scaffold(
        body: Center(child: BrandSkewField(brand: brand, height: 56)),
      ),
    );

    final bands = find.descendant(
      of: find.byType(BrandSkewField),
      matching: find.byType(ColoredBox),
    );
    // One background box plus one band per accent.
    expect(bands, findsNWidgets(brand.accents.length + 1));

    final field = tester.getSize(find.byType(BrandSkewField));
    expect(field.height, 56);

    // Skip the background box; every band must be oversized so the rotated
    // field still bleeds past all four edges.
    for (var i = 1; i <= brand.accents.length; i++) {
      final band = tester.getSize(bands.at(i));
      expect(band.width, greaterThanOrEqualTo(field.width), reason: 'band $i');
      expect(band.height, greaterThan(0), reason: 'band $i');
    }
  });

  // A scout reads this square to know if a report reached the server.
  testWidgets('SyncSquare is filled only when the report is synced', (
    tester,
  ) async {
    BoxDecoration square() =>
        tester
                .widget<DecoratedBox>(
                  find.descendant(
                    of: find.byType(SyncSquare),
                    matching: find.byType(DecoratedBox),
                  ),
                )
                .decoration
            as BoxDecoration;

    await pump(tester, const SyncSquare(brand: brand, synced: true));
    expect(find.byTooltip('Synced'), findsOneWidget);
    expect(square().color, brand.accentSuccess);

    await pump(tester, const SyncSquare(brand: brand, synced: false));
    expect(find.byTooltip('Pending sync'), findsOneWidget);
    expect(square().color, Colors.transparent);
    expect(square().border, isNotNull);
  });
}
