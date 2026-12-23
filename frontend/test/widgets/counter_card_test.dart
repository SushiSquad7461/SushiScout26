import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/presentation/widgets/counter_card.dart';

void main() {
  group('CounterCard', () {
    // Use a simple theme that doesn't require Google Fonts
    Widget buildTestWidget({
      required int value,
      required Function(int) onChanged,
      String label = 'Test Counter',
      String? helperText,
      int minValue = 0,
      int maxValue = 999,
      int stepSize = 1,
      Function(int)? onStepChanged,
    }) {
      // Mirrors `value` into local state via StatefulBuilder, so a
      // CounterCard held down across multiple ticks sees its own prior
      // writes on the next tick — matching how a real (Riverpod-backed)
      // caller rebuilds this widget after every onChanged call. Without
      // this, `value` stays frozen at its initial argument, onPressed's
      // closure never sees a fresh base value, and a hold that fires
      // onChanged three times would compute the same `value + 1` each
      // time instead of accumulating.
      int displayValue = value;
      return MaterialApp(
        theme: ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        ),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              return CounterCard(
                label: label,
                value: displayValue,
                onChanged: (v) {
                  setState(() => displayValue = v);
                  onChanged(v);
                },
                helperText: helperText,
                minValue: minValue,
                maxValue: maxValue,
                stepSize: stepSize,
                showStepControl: onStepChanged != null,
                onStepChanged: onStepChanged,
              );
            },
          ),
        ),
      );
    }

    testWidgets('shows the label, the value and the helper text', (
      tester,
    ) async {
      await tester.pumpWidget(
        buildTestWidget(
          value: 42,
          onChanged: (_) {},
          label: 'Fuel Count',
          helperText: 'Pieces scored in auto',
        ),
      );

      expect(find.text('Fuel Count'), findsOneWidget);
      expect(find.text('42'), findsOneWidget);
      expect(find.text('Pieces scored in auto'), findsOneWidget);
    });

    testWidgets('increment button increases value', (tester) async {
      int currentValue = 5;

      await tester.pumpWidget(
        buildTestWidget(
          value: currentValue,
          onChanged: (v) => currentValue = v,
        ),
      );

      // Find and tap the add button
      await tester.tap(find.byIcon(Icons.add));
      await tester.pump();

      expect(currentValue, 6);
    });

    testWidgets('decrement button decreases value', (tester) async {
      int currentValue = 5;

      await tester.pumpWidget(
        buildTestWidget(
          value: currentValue,
          onChanged: (v) => currentValue = v,
        ),
      );

      // Find and tap the remove button
      await tester.tap(find.byIcon(Icons.remove));
      await tester.pump();

      expect(currentValue, 4);
    });

    testWidgets('decrement button is disabled at minValue', (tester) async {
      int currentValue = 0;
      bool wasCalled = false;

      await tester.pumpWidget(
        buildTestWidget(
          value: currentValue,
          onChanged: (v) {
            currentValue = v;
            wasCalled = true;
          },
          minValue: 0,
        ),
      );

      // Tap the remove button - should not call onChanged
      await tester.tap(find.byIcon(Icons.remove));
      await tester.pump();

      expect(wasCalled, isFalse);
      expect(currentValue, 0);
    });

    testWidgets('increment button is disabled at maxValue', (tester) async {
      int currentValue = 10;
      bool wasCalled = false;

      await tester.pumpWidget(
        buildTestWidget(
          value: currentValue,
          onChanged: (v) {
            currentValue = v;
            wasCalled = true;
          },
          maxValue: 10,
        ),
      );

      // Tap the add button - should not call onChanged
      await tester.tap(find.byIcon(Icons.add));
      await tester.pump();

      expect(wasCalled, isFalse);
      expect(currentValue, 10);
    });

    testWidgets('keeps a 3-digit value on a single line under text scaling', (
      tester,
    ) async {
      // "some phones" = larger accessibility text scale + a narrow value slot.
      // A 3-digit score must stay on one row, never wrap into a second line.
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
          ),
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
            child: Scaffold(
              body: CounterCard(label: 'Score', value: 100, onChanged: (_) {}),
            ),
          ),
        ),
      );

      final paragraph = tester.renderObject<RenderParagraph>(find.text('100'));
      final boxes = paragraph.getBoxesForSelection(
        const TextSelection(baseOffset: 0, extentOffset: 3),
      );
      final distinctLineTops = boxes.map((b) => b.top.round()).toSet();
      expect(
        distinctLineTops.length,
        1,
        reason: '3-digit value must render on a single line, not wrap',
      );

      // ...and it must be SCALED to fit the 80px slot, not clamped-and-clipped.
      // Under the FittedBox the paragraph lays out at its natural width (wider
      // than the slot), and the FittedBox's scale transform shrinks the painted
      // result to fit. Both together fail if the FittedBox were dropped (a plain
      // SizedBox would instead clamp the paragraph to 80 and clip the overflow).
      expect(
        paragraph.size.width,
        greaterThan(80.0),
        reason: 'value must lay out at natural width, then be scaled to fit',
      );
      final onScreenWidth = tester.getRect(find.text('100')).width;
      expect(
        onScreenWidth,
        lessThanOrEqualTo(80.0),
        reason: '3-digit value must fit the fixed slot on screen, not overflow',
      );
    });

    testWidgets('holding the increment button repeats once per second', (
      tester,
    ) async {
      int currentValue = 0;

      await tester.pumpWidget(
        buildTestWidget(
          value: currentValue,
          onChanged: (v) => currentValue = v,
          maxValue: 999,
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.add)),
      );
      await tester.pump(kLongPressTimeout);
      // Pump each second separately, not one 3-second pump. A single
      // multi-second pump elapses the whole fake clock — and fires every
      // due Timer.periodic tick — before the one frame at its end, so all
      // ticks would read the same pre-hold `onPressed` closure. Pumping a
      // frame after each second lets CounterCard rebuild in between, so
      // each tick's onPressed closes over the value the previous tick
      // just wrote.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await gesture.up();
      await tester.pump();

      // 1 immediate step when the long press begins + 3 repeat ticks.
      expect(currentValue, 4);
    });

    testWidgets(
      'a hold released before the first repeat tick still counts once',
      (tester) async {
        int currentValue = 0;

        await tester.pumpWidget(
          buildTestWidget(
            value: currentValue,
            onChanged: (v) => currentValue = v,
          ),
        );

        // Long enough to become a long press (which cancels the tap), short
        // of the first 1s repeat tick: the scout still expects +1.
        final gesture = await tester.startGesture(
          tester.getCenter(find.byIcon(Icons.add)),
        );
        await tester.pump(kLongPressTimeout);
        await tester.pump(const Duration(milliseconds: 300));
        await gesture.up();
        await tester.pump();

        expect(currentValue, 1);
      },
    );

    testWidgets('releasing the button stops the repeat', (tester) async {
      int currentValue = 0;

      await tester.pumpWidget(
        buildTestWidget(
          value: currentValue,
          onChanged: (v) => currentValue = v,
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.add)),
      );
      await tester.pump(kLongPressTimeout);
      await tester.pump(const Duration(seconds: 1));
      await gesture.up();
      await tester.pump(const Duration(seconds: 2));

      expect(currentValue, 2);
    });

    testWidgets('cancelling the long press (pointer cancel) stops the repeat', (
      tester,
    ) async {
      int currentValue = 0;

      await tester.pumpWidget(
        buildTestWidget(
          value: currentValue,
          onChanged: (v) => currentValue = v,
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.add)),
      );
      await tester.pump(kLongPressTimeout);
      await tester.pump(const Duration(seconds: 1));
      // Simulate a platform-level pointer cancel (app backgrounded mid-hold,
      // or the gesture arena reassigns the pointer) instead of a clean
      // release. onLongPressUp never fires in this case.
      await gesture.cancel();
      await tester.pump(const Duration(seconds: 2));

      expect(currentValue, 2);
    });

    testWidgets('a hold stops when the card leaves the screen', (tester) async {
      final values = <int>[];
      await tester.pumpWidget(buildTestWidget(value: 0, onChanged: values.add));

      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.add)),
      );
      await tester.pump(kLongPressTimeout);
      expect(values, [1]);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
      expect(values, [1]);
      await gesture.up();
    });

    testWidgets(
      'a repeat timer left running from before the button disabled does '
      'not fire again after release',
      (tester) async {
        int currentValue = 0;

        await tester.pumpWidget(
          buildTestWidget(
            value: currentValue,
            onChanged: (v) => currentValue = v,
            maxValue: 2,
          ),
        );

        final gesture = await tester.startGesture(
          tester.getCenter(find.byIcon(Icons.add)),
        );
        await tester.pump(kLongPressTimeout);
        // Tick 1: 0 -> 1.
        await tester.pump(const Duration(seconds: 1));
        // Tick 2: 1 -> 2, hits maxValue. The "+" button disables
        // (onPressed becomes null) on the rebuild this tick triggers.
        await tester.pump(const Duration(seconds: 1));
        // Tick 3: onPressed is now null, so this tick is a no-op, but the
        // repeat timer is still running underneath while the finger is
        // still down.
        await tester.pump(const Duration(seconds: 1));
        expect(currentValue, 2);

        // Release while the button is disabled. A correct implementation
        // must still cancel the repeat timer here. In the buggy version,
        // onLongPressUp itself was gated on `isEnabled`, so a release
        // while disabled never reached `_stopRepeating`, leaving the
        // timer running.
        await gesture.up();
        await tester.pump();

        // Re-enable the "+" button by decrementing once, with a plain
        // tap on "-", so no hold gesture is on the "+" button at all.
        await tester.tap(find.byIcon(Icons.remove));
        await tester.pump();
        expect(currentValue, 1);

        // If the earlier repeat timer leaked past release, its next tick
        // reads `widget.onPressed` fresh — which is now enabled again —
        // and would increment with no user interaction at all. Pumping
        // through several more seconds with nothing held must show no
        // further change.
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));

        expect(currentValue, 1);
      },
    );

    // A slow phone can take two taps before it draws one frame.
    group('before the next redraw', () {
      testWidgets('two taps count twice, in both directions', (tester) async {
        final values = <int>[];
        await tester.pumpWidget(
          buildTestWidget(value: 5, onChanged: values.add),
        );
        await tester.tap(find.byIcon(Icons.add));
        await tester.tap(find.byIcon(Icons.add));
        await tester.pump();
        expect(find.text('7'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.remove));
        await tester.tap(find.byIcon(Icons.remove));
        await tester.tap(find.byIcon(Icons.remove));
        await tester.pump();
        expect(find.text('4'), findsOneWidget);
        expect(values, [6, 7, 6, 5, 4]);
      });

      testWidgets('every repeat of a hold counts', (tester) async {
        final values = <int>[];
        await tester.pumpWidget(
          buildTestWidget(value: 0, onChanged: values.add),
        );
        final gesture = await tester.startGesture(
          tester.getCenter(find.byIcon(Icons.add)),
        );
        await tester.pump(kLongPressTimeout);
        // One pump draws one frame, after all three repeats.
        await tester.pump(const Duration(seconds: 3));
        await gesture.up();

        expect(values, [1, 2, 3, 4]);
      });

      testWidgets('taps past a limit do nothing', (tester) async {
        final values = <int>[];
        await tester.pumpWidget(
          buildTestWidget(value: 6, onChanged: values.add, maxValue: 7),
        );
        await tester.tap(find.byIcon(Icons.add));
        await tester.tap(find.byIcon(Icons.add));
        await tester.pump();

        expect(values, [7]);
      });

      testWidgets('two taps on the step control count twice', (tester) async {
        final steps = <int>[];
        await tester.pumpWidget(
          buildTestWidget(
            value: 0,
            onChanged: (_) {},
            stepSize: 8,
            onStepChanged: steps.add,
          ),
        );
        await tester.tap(find.bySemanticsLabel('Increase step size'));
        await tester.tap(find.bySemanticsLabel('Increase step size'));
        await tester.tap(find.bySemanticsLabel('Increase step size'));

        expect(steps, [9, 10]);
      });

      // The form stores the step on disk before it gives it back.
      testWidgets('a slow parent does not lose a tap on the step control', (
        tester,
      ) async {
        final steps = <int>[];
        final disk = Completer<void>();
        await tester.pumpWidget(
          buildTestWidget(
            value: 0,
            onChanged: (_) {},
            onStepChanged: (step) {
              steps.add(step);
              return disk.future;
            },
          ),
        );
        await tester.tap(find.bySemanticsLabel('Increase step size'));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(find.bySemanticsLabel('Increase step size'));

        expect(steps, [2, 3]);
      });
    });

    group('the parent decides the value', () {
      Future<void> pumpWithParent(
        WidgetTester tester, {
        required int value,
        required void Function(int, void Function(int)) onChanged,
      }) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => CounterCard(
                label: 'Test Counter',
                value: value,
                onChanged: (v) =>
                    onChanged(v, (stored) => setState(() => value = stored)),
              ),
            ),
          ),
        ),
      );

      testWidgets('a refused tap does not count', (tester) async {
        final asked = <int>[];
        await pumpWithParent(
          tester,
          value: 5,
          onChanged: (v, _) => asked.add(v),
        );
        for (var i = 0; i < 2; i++) {
          await tester.tap(find.byIcon(Icons.add));
          await tester.pump();
        }

        expect(find.text('5'), findsOneWidget);
        expect(asked, [6, 6]);
      });

      testWidgets('the next tap starts at the value that the parent stored', (
        tester,
      ) async {
        final asked = <int>[];
        await pumpWithParent(
          tester,
          value: 5,
          onChanged: (v, store) {
            asked.add(v);
            store(v == 6 ? 20 : v);
          },
        );
        for (var i = 0; i < 2; i++) {
          await tester.tap(find.byIcon(Icons.add));
          await tester.pump();
        }

        expect(find.text('21'), findsOneWidget);
        expect(asked, [6, 21]);
      });
    });

    group('step size', () {
      testWidgets('a tap changes the value by the step', (tester) async {
        final values = <int>[];
        await tester.pumpWidget(
          buildTestWidget(value: 10, onChanged: values.add, stepSize: 4),
        );
        await tester.tap(find.byIcon(Icons.add));
        await tester.pump();
        await tester.tap(find.byIcon(Icons.remove));
        await tester.pump();

        expect(values, [14, 10]);
      });

      testWidgets('a step past a limit stops at the limit', (tester) async {
        final values = <int>[];
        await tester.pumpWidget(
          buildTestWidget(
            value: 3,
            onChanged: values.add,
            stepSize: 5,
            maxValue: 7,
          ),
        );
        await tester.tap(find.byIcon(Icons.remove));
        await tester.pump();
        await tester.tap(find.byIcon(Icons.add));
        await tester.pump();
        await tester.tap(find.byIcon(Icons.add));
        await tester.pump();

        expect(values, [0, 5, 7]);
      });

      for (final (step, down, up) in [
        (1, <int>[], [2]),
        (5, [4], [6]),
        (10, [9], <int>[]),
      ]) {
        testWidgets('the step control stays in 1-10 from $step', (
          tester,
        ) async {
          final steps = <int>[];
          await tester.pumpWidget(
            buildTestWidget(
              value: 0,
              onChanged: (_) {},
              stepSize: step,
              onStepChanged: steps.add,
            ),
          );
          await tester.tap(find.bySemanticsLabel('Decrease step size'));
          expect(steps, down);

          // This parent refuses every step, so a redraw brings the old one
          // back.
          await tester.pump();
          steps.clear();
          await tester.tap(find.bySemanticsLabel('Increase step size'));
          expect(steps, up);
        });
      }
    });
  });
}
