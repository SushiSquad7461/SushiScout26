import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';
import 'package:frontend/presentation/widgets/match_timer.dart';
import 'package:frontend/presentation/widgets/scouting_form_widget.dart';

import '../support/games.dart';

void main() {
  group('ScoutingWizardBottomSlot', () {
    // Unequal slots push the page dots off center. A label that is wider
    // than its slot must shrink, because the slot cannot grow.
    testWidgets('every button of the bottom bar takes the same width', (
      tester,
    ) async {
      final buttons = [
        TextButton.icon(
          onPressed: () {},
          icon: const Icon(Icons.arrow_back_rounded),
          label: const Text('back'),
        ),
        for (final (isLastPage, submitting) in [
          (false, false),
          (true, false),
          (true, true),
        ])
          ScoutingWizardNextButton(
            isLastPage: isLastPage,
            submitting: submitting,
            onPressed: () {},
          ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(TeamBrands.fallback),
          home: Scaffold(
            body: Column(
              children: [
                for (final button in buttons)
                  ScoutingWizardBottomSlot(child: button),
              ],
            ),
          ),
        ),
      );

      final slots = find.byType(ScoutingWizardBottomSlot);
      for (final (i, button) in buttons.indexed) {
        final slot = tester.getRect(slots.at(i));
        final painted = tester.getRect(find.byWidget(button));
        expect(slot.width, kWizardBottomBarSlotWidth);
        expect(painted.width, lessThanOrEqualTo(slot.width + 0.01));
      }
    });
  });

  group('PhaseFlashOverlay', () {
    testWidgets('shows no flash before controller.flash is called', (
      tester,
    ) async {
      final controller = PhaseFlashController();
      await tester.pumpWidget(
        MaterialApp(
          home: PhaseFlashOverlay(
            controller: controller,
            child: const Scaffold(body: Text('content')),
          ),
        ),
      );

      expect(find.text('content'), findsOneWidget);
      expect(find.byType(DecoratedBox), findsNothing);
    });

    testWidgets('shows a colored glow once controller.flash is called', (
      tester,
    ) async {
      final controller = PhaseFlashController();
      await tester.pumpWidget(
        MaterialApp(
          home: PhaseFlashOverlay(
            controller: controller,
            child: const Scaffold(body: Text('content')),
          ),
        ),
      );

      controller.flash(Colors.red);
      await tester.pump();

      final decoratedBoxes = tester.widgetList<DecoratedBox>(
        find.byType(DecoratedBox),
      );
      expect(
        decoratedBoxes.any((box) {
          final decoration = box.decoration as BoxDecoration;
          return decoration.border?.top.color == Colors.red;
        }),
        isTrue,
      );

      // The glow must actually cover the screen, not just exist somewhere
      // in the tree — a DecoratedBox with no child sizes to Size.zero
      // inside a Stack's loose constraints unless explicitly positioned to
      // fill, in which case its border paints nothing.
      final glowSize = tester.getSize(find.byType(DecoratedBox));
      final screenSize = tester.getSize(find.byType(MaterialApp));
      expect(glowSize, screenSize);

      // ...and it must go away again.
      await tester.pumpAndSettle();
      final glow = find.ancestor(
        of: find.byType(DecoratedBox),
        matching: find.byType(Opacity),
      );
      expect(tester.widget<Opacity>(glow).opacity, 0);
    });

    testWidgets('the glow ignores pointer events', (tester) async {
      final controller = PhaseFlashController();
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: PhaseFlashOverlay(
            controller: controller,
            child: Scaffold(
              body: GestureDetector(
                // Opaque, so an empty SizedBox still registers the tap —
                // GestureDetector defaults to deferToChild, and an
                // uncolored child never self-registers a hit.
                behavior: HitTestBehavior.opaque,
                onTap: () => tapped = true,
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );

      controller.flash(Colors.red);
      await tester.pump();

      await tester.tap(find.byType(GestureDetector));
      expect(tapped, isTrue);
    });
  });

  group('ScoutingFormBrandBand onPhaseChanged', () {
    testWidgets(
      'invokes onPhaseChanged when the inner MatchTimer crosses a phase boundary',
      (tester) async {
        Color? flashed;
        final timerController = MatchTimerController();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              appBar: AppBar(
                title: const Text('Test'),
                bottom: ScoutingFormBrandBand(
                  timerController: timerController,
                  onPhaseChanged: (c) => flashed = c,
                  timing: frcGame.timing,
                ),
              ),
              body: const SizedBox(),
            ),
          ),
        );

        expect(flashed, isNull);

        // Same technique as match_timer_test.dart's phase-change tests:
        // start the timer, then advance a real duration far enough to
        // cross the AUTO -> TRANSITION boundary (durationless pump() never
        // advances the fake clock, so Timer.periodic would never fire).
        await tester.tap(find.byIcon(Icons.play_arrow_rounded));
        await tester.pump(const Duration(seconds: 20));

        expect(find.text('transition'), findsOneWidget);
        expect(flashed, isNotNull);

        timerController.dispose();
      },
    );
  });

  group('RobotDiedTimeAndReason', () {
    testWidgets('shows a "mark now" button when no time is set yet', (
      tester,
    ) async {
      final liveSeconds = ValueNotifier<int>(120);
      int? captured;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RobotDiedTimeAndReason(
              diedAtSeconds: null,
              liveSecondsRemaining: liveSeconds,
              timing: ftcGame.timing,
              onDiedAtSecondsChanged: (s) => captured = s,
              reasonController: TextEditingController(),
            ),
          ),
        ),
      );

      expect(find.text('mark now'), findsOneWidget);

      await tester.tap(find.text('mark now'));
      await tester.pump();

      expect(captured, 120);
    });

    testWidgets('shows the formatted mm:ss once a time is set', (tester) async {
      final liveSeconds = ValueNotifier<int>(90);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RobotDiedTimeAndReason(
              diedAtSeconds: 65,
              liveSecondsRemaining: liveSeconds,
              timing: ftcGame.timing,
              onDiedAtSecondsChanged: (_) {},
              reasonController: TextEditingController(),
            ),
          ),
        ),
      );

      expect(find.textContaining('1:05'), findsOneWidget);
    });
  });

  group('the died-time dialog', () {
    // Each program has its own match clock: FRC starts at 2:40.
    testWidgets('allows the whole FRC clock', (tester) async {
      int? saved;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RobotDiedTimeAndReason(
              diedAtSeconds: null,
              liveSecondsRemaining: null,
              timing: frcGame.timing,
              onDiedAtSecondsChanged: (value) => saved = value,
              reasonController: TextEditingController(),
            ),
          ),
        ),
      );
      await tester.tap(find.text('set time'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'min'), '9');
      await tester.tap(find.text('set'));
      await tester.pumpAndSettle();
      expect(saved, 160);
    });

    testWidgets('text that is not a number stays open and stores nothing', (
      tester,
    ) async {
      int? saved;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RobotDiedTimeAndReason(
              diedAtSeconds: null,
              liveSecondsRemaining: null,
              timing: frcGame.timing,
              onDiedAtSecondsChanged: (value) => saved = value,
              reasonController: TextEditingController(),
            ),
          ),
        ),
      );
      await tester.tap(find.text('set time'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'min'), '1:30');
      await tester.tap(find.text('set'));
      await tester.pumpAndSettle();
      expect(find.text('numbers only'), findsOneWidget);
      expect(saved, isNull);

      await tester.enterText(find.widgetWithText(TextField, 'min'), '1');
      await tester.enterText(find.widgetWithText(TextField, 'sec'), '30');
      await tester.tap(find.text('set'));
      await tester.pumpAndSettle();
      expect(saved, 90);
    });

    for (final (name, minutes, seconds, button, expected) in [
      ('stores the time', '0', '45', 'set', 45),
      ('accepts more than 59 seconds', '1', '75', 'set', 135),
      ('limits the time to the match clock', '9', '0', 'set', 150),
      ('changes nothing on cancel', '0', '45', 'cancel', null),
    ]) {
      testWidgets(name, (tester) async {
        int? saved;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RobotDiedTimeAndReason(
                diedAtSeconds: 65,
                liveSecondsRemaining: ValueNotifier<int>(120),
                timing: ftcGame.timing,
                onDiedAtSecondsChanged: (value) => saved = value,
                reasonController: TextEditingController(),
              ),
            ),
          ),
        );
        await tester.tap(find.text('died at 1:05'));
        await tester.pumpAndSettle();

        await tester.enterText(find.widgetWithText(TextField, 'min'), minutes);
        await tester.enterText(find.widgetWithText(TextField, 'sec'), seconds);
        await tester.tap(find.text(button));
        await tester.pumpAndSettle();
        expect(saved, expected);
      });
    }

    // An edit has no match clock, so there is no time to start from.
    for (final (name, minutes, seconds, button, expected) in [
      ('stores the time', '1', '5', 'set', 65),
      ('stores a time with no minutes', '', '45', 'set', 45),
      ('stores nothing when it is left empty', '', '', 'set', null),
      ('stores nothing on cancel', '1', '5', 'cancel', null),
    ]) {
      testWidgets('with no match clock: $name', (tester) async {
        int? saved;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RobotDiedTimeAndReason(
                diedAtSeconds: null,
                liveSecondsRemaining: null,
                timing: ftcGame.timing,
                onDiedAtSecondsChanged: (value) => saved = value,
                reasonController: TextEditingController(),
              ),
            ),
          ),
        );
        expect(find.text('mark now'), findsNothing);
        await tester.tap(find.text('set time'));
        await tester.pumpAndSettle();
        final fields = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        );
        for (final field in tester.widgetList<TextField>(fields)) {
          expect(field.controller!.text, isEmpty);
        }

        await tester.enterText(find.widgetWithText(TextField, 'min'), minutes);
        await tester.enterText(find.widgetWithText(TextField, 'sec'), seconds);
        await tester.tap(find.text(button));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(saved, expected);
      });
    }
  });

  group('DefenseCauseSelector', () {
    // The exports know only these two values, and leave any other one blank.
    for (final (label, cause) in [
      ('robot broke', 'broke'),
      ('strategic', 'strategic'),
    ]) {
      testWidgets('"$label" selects $cause', (tester) async {
        String? selected;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DefenseCauseSelector(
                cause: null,
                onChanged: (v) => selected = v,
              ),
            ),
          ),
        );

        await tester.tap(find.text(label));
        expect(selected, cause);
      });
    }

    testWidgets('tapping the already-selected segment deselects it', (
      tester,
    ) async {
      String? selected = 'sentinel-unset';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DefenseCauseSelector(
              cause: 'broke',
              onChanged: (v) => selected = v,
            ),
          ),
        ),
      );

      await tester.tap(find.text('robot broke'));
      await tester.pump();

      expect(selected, isNull);
    });
  });
}
