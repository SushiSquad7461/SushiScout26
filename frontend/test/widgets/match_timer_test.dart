import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/games/game.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';
import 'package:frontend/presentation/widgets/match_timer.dart';

import '../support/games.dart';

void main() {
  Future<void> pumpTimer(
    WidgetTester tester, {
    MatchTimerController? controller,
    ValueChanged<Color>? onPhaseChanged,
    MatchTiming? timing,
    ThemeData? theme,
  }) => tester.pumpWidget(
    MaterialApp(
      theme: theme,
      home: Scaffold(
        appBar: AppBar(
          title: const Text('Test'),
          bottom: MatchTimer(
            controller: controller,
            onPhaseChanged: onPhaseChanged,
            timing: timing ?? frcGame.timing,
          ),
        ),
      ),
    ),
  );

  Future<void> tapPlay(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
  }

  Future<void> tapPause(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.pause_rounded));
    await tester.pump();
  }

  Future<void> tapReset(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.replay_rounded));
    await tester.pump();
  }

  void expectTimer(String clock, String phase) {
    expect(find.text(clock), findsOneWidget);
    expect(find.text(phase), findsOneWidget);
  }

  group('MatchTimer', () {
    testWidgets('waits at 2:40 until the match starts', (tester) async {
      await pumpTimer(tester);
      expectTimer('2:40', 'pre-match');

      await tester.pump(const Duration(seconds: 5));
      expectTimer('2:40', 'pre-match');
    });

    testWidgets('play starts auto and counts down', (tester) async {
      await pumpTimer(tester);
      await tapPlay(tester);
      expectTimer('2:40', 'auto');

      await tester.pump(const Duration(seconds: 2));
      expectTimer('2:38', 'auto');
    });

    testWidgets('pause holds the clock, and play continues from there', (
      tester,
    ) async {
      final controller = MatchTimerController();
      await pumpTimer(tester, controller: controller);
      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 5));
      await tapPause(tester);
      await tester.pump(const Duration(seconds: 10));
      expectTimer('2:35', 'auto');
      expect(controller.secondsRemaining.value, 155);

      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 1));
      expectTimer('2:34', 'auto');
    });

    // Each pause once lost the part of a second that had already passed.
    testWidgets('five pauses do not make the clock slow', (tester) async {
      await pumpTimer(tester);
      for (var i = 0; i < 5; i++) {
        await tapPlay(tester);
        await tester.pump(const Duration(milliseconds: 1800));
        await tapPause(tester);
      }
      expectTimer('2:31', 'auto'); // 9 s
    });

    testWidgets('a reset also drops the part of a second', (tester) async {
      await pumpTimer(tester);
      await tapPlay(tester);
      await tester.pump(const Duration(milliseconds: 1800));
      await tapReset(tester);
      await tapPlay(tester);
      await tester.pump(const Duration(milliseconds: 900));
      expectTimer('2:40', 'auto');
    });

    testWidgets('stops at 0:00, and play then starts a new match', (
      tester,
    ) async {
      final controller = MatchTimerController();
      await pumpTimer(tester, controller: controller);
      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 170));
      expectTimer('0:00', 'finished');
      expect(controller.secondsRemaining.value, 0);

      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 1));
      expectTimer('2:39', 'auto');
    });

    testWidgets('reset stops the clock and flashes blue', (tester) async {
      Color? flashed;
      await pumpTimer(tester, onPhaseChanged: (color) => flashed = color);
      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 1));
      await tapReset(tester);
      expect(flashed, const Color(0xFF448AFF));

      await tester.pump(const Duration(seconds: 5));
      expectTimer('2:40', 'pre-match');
    });

    // The form calls start() each time the scout leaves the setup page.
    testWidgets('a second start() does not disturb a running clock', (
      tester,
    ) async {
      final controller = MatchTimerController();
      await pumpTimer(tester, controller: controller);
      controller.start();
      await tester.pump(const Duration(seconds: 3));
      expectTimer('2:37', 'auto');

      controller.start();
      await tester.pump(const Duration(seconds: 3));
      expectTimer('2:34', 'auto');

      await tapPause(tester);
      controller.start();
      await tester.pump(const Duration(seconds: 3));
      expectTimer('2:34', 'auto');
    });

    testWidgets('holds 2:20 on the clock for the 3s transition', (
      tester,
    ) async {
      final controller = MatchTimerController();
      await pumpTimer(tester, controller: controller);
      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 20));
      expectTimer('2:20', 'transition');
      await tester.pump(const Duration(seconds: 2));
      expectTimer('2:20', 'transition');
      expect(controller.secondsRemaining.value, 140);
    });

    testWidgets('FTC timing: auto runs 30s, then holds 2:00 for 8s', (
      tester,
    ) async {
      final controller = MatchTimerController();
      await pumpTimer(tester, controller: controller, timing: ftcGame.timing);
      expectTimer('2:30', 'pre-match');

      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 29));
      expectTimer('2:01', 'auto');

      await tester.pump(const Duration(seconds: 1));
      expectTimer('2:00', 'transition');

      // Still held on the last transition second.
      await tester.pump(const Duration(seconds: 7));
      expectTimer('2:00', 'transition');
      expect(controller.secondsRemaining.value, 120);

      await tester.pump(const Duration(seconds: 1));
      expectTimer('2:00', 'teleop');

      await tester.pump(const Duration(seconds: 1));
      expectTimer('1:59', 'teleop');
    });

    testWidgets('FTC timing: endgame starts with 20s left', (tester) async {
      await pumpTimer(tester, timing: ftcGame.timing);
      await tapPlay(tester);
      await tester.pump(const Duration(seconds: 30 + 8 + 99));
      expectTimer('0:21', 'teleop');
      await tester.pump(const Duration(seconds: 1));
      expectTimer('0:20', 'endgame');
    });

    for (final (program, timing) in [
      ('FRC', frcGame.timing),
      ('FTC', ftcGame.timing),
    ]) {
      testWidgets('$program: follows the field clock second by second', (
        tester,
      ) async {
        final controller = MatchTimerController();
        await pumpTimer(tester, controller: controller, timing: timing);
        await tapPlay(tester);
        for (var left = timing.totalSeconds - 1; left >= 0; left--) {
          await tester.pump(const Duration(seconds: 1));
          expect(controller.secondsRemaining.value, timing.clockSeconds(left));
        }
      });
    }

    // A phone can suspend the app, and a busy app can be late. Time then
    // passes with no timer tick, which [skip] simulates.
    group('when ticks are missing', () {
      late Duration skipped;
      late List<Color> flashes;
      late MatchTimerController controller;

      void skip(Duration time) => skipped += time;

      /// Runs [body] 5 seconds into a match.
      Future<void> fiveSecondsIn(
        WidgetTester tester,
        Future<void> Function() body,
      ) {
        skipped = Duration.zero;
        flashes = [];
        controller = MatchTimerController();
        final testClock = clock;
        return withClock(Clock(() => testClock.now().add(skipped)), () async {
          await pumpTimer(
            tester,
            controller: controller,
            onPhaseChanged: flashes.add,
          );
          await tapPlay(tester);
          await tester.pump(const Duration(seconds: 5));
          expectTimer('2:35', 'auto');
          await body();
        });
      }

      void setLifecycle(WidgetTester tester, List<AppLifecycleState> states) =>
          states.forEach(tester.binding.handleAppLifecycleStateChanged);

      void suspend(WidgetTester tester) => setLifecycle(tester, const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]);

      void resume(WidgetTester tester) => setLifecycle(tester, const [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);

      for (final (seconds, time, phase, flash) in [
        (6, '2:28', 'auto', null),
        (16, '2:20', 'transition', Color(0xFFFFC107)),
        (60, '1:37', 'teleop', Color(0xFF00C853)),
        (130, '0:27', 'endgame', Color(0xFFFF6D00)),
        (600, '0:00', 'finished', Color(0xFFD50000)),
      ]) {
        testWidgets('the next tick catches up $seconds s, with one flash at '
            'most', (tester) async {
          await fiveSecondsIn(tester, () async {
            skip(Duration(seconds: seconds));
            await tester.pump(const Duration(seconds: 1));

            expectTimer(time, phase);
            expect(flashes, [?flash]);
          });
        });
      }

      testWidgets('the clock is right as soon as the app is back', (
        tester,
      ) async {
        await fiveSecondsIn(tester, () async {
          suspend(tester);
          skip(const Duration(milliseconds: 60400));
          resume(tester);
          // "mark now" reads this value, also before the next redraw.
          expect(controller.secondsRemaining.value, 98);
          await tester.pump();
          expectTimer('1:38', 'teleop');
          expect(flashes, [const Color(0xFF00C853)]);

          await tester.pump(const Duration(milliseconds: 600));
          expectTimer('1:37', 'teleop');
          await tester.pump(const Duration(seconds: 1));
          expectTimer('1:36', 'teleop');
        });
      });

      testWidgets('a match that ended meanwhile stops, and can start again', (
        tester,
      ) async {
        await fiveSecondsIn(tester, () async {
          suspend(tester);
          skip(const Duration(minutes: 10));
          resume(tester);
          await tester.pump(const Duration(seconds: 1));
          expectTimer('0:00', 'finished');
          expect(flashes, [const Color(0xFFD50000)]);

          await tapPlay(tester);
          await tester.pump(const Duration(seconds: 1));
          expectTimer('2:39', 'auto');
        });
      });

      testWidgets('time during a pause does not count', (tester) async {
        await fiveSecondsIn(tester, () async {
          await tapPause(tester);
          suspend(tester);
          skip(const Duration(seconds: 60));
          resume(tester);
          await tester.pump(const Duration(seconds: 1));
          expectTimer('2:35', 'auto');

          await tapPlay(tester);
          await tester.pump(const Duration(seconds: 1));
          expectTimer('2:34', 'auto');
        });
      });

      testWidgets('a pause stops at the time of the tap', (tester) async {
        await fiveSecondsIn(tester, () async {
          skip(const Duration(seconds: 60));
          await tapPause(tester);
          expectTimer('1:38', 'teleop');
        });
      });

      // The phone can correct its own clock during a match.
      testWidgets('a device clock that jumps back does not stop the match', (
        tester,
      ) async {
        await fiveSecondsIn(tester, () async {
          skip(const Duration(hours: -1));
          await tester.pump(const Duration(seconds: 1));
          expectTimer('2:34', 'auto');
          await tester.pump(const Duration(seconds: 4));
          expectTimer('2:30', 'auto');

          suspend(tester);
          skip(const Duration(hours: -1));
          resume(tester);
          await tester.pump();
          expectTimer('2:30', 'auto');
        });
      });
    });

    testWidgets('the start of a match does not flash', (tester) async {
      Color? flashed;
      await pumpTimer(tester, onPhaseChanged: (color) => flashed = color);
      await tapPlay(tester);
      // A full second, because the first tick is what can flash.
      await tester.pump(const Duration(seconds: 1));

      expect(flashed, isNull);
    });

    testWidgets('flashes a different color for each phase, once', (
      tester,
    ) async {
      final flashes = <Color>[];
      await pumpTimer(tester, onPhaseChanged: flashes.add);
      await tapPlay(tester);

      // 20 s auto, 3 s transition, teleop, then the last 30 s.
      for (final (seconds, phase) in [
        (20, 'transition'),
        (3, 'teleop'),
        (110, 'endgame'),
        (30, 'finished'),
      ]) {
        await tester.pump(Duration(seconds: seconds));
        expect(find.text(phase), findsOneWidget);
      }
      await tapReset(tester);

      expect(flashes, const [
        Color(0xFFFFC107), // transition: amber
        Color(0xFF00C853), // teleop: green
        Color(0xFFFF6D00), // endgame: orange
        Color(0xFFD50000), // finished: red
        Color(0xFF448AFF), // pre-match: blue
      ]);
    });

    // The timer sits in the app bar, which is black in both themes. Light mode
    // once drew it as a white slab with a black label on a black chip.
    for (final brightness in Brightness.values) {
      testWidgets('is visible in every phase in ${brightness.name} mode', (
        tester,
      ) async {
        const brand = TeamBrands.fallback;
        await pumpTimer(
          tester,
          theme: brightness == Brightness.light
              ? AppTheme.light(brand)
              : AppTheme.dark(brand),
        );

        Color fillBehind(Finder text) => tester
            .widgetList<Container>(
              find.ancestor(of: text, matching: find.byType(Container)),
            )
            .map((box) => (box.decoration as BoxDecoration?)?.color)
            .nonNulls
            .first;

        void expectVisible(Finder text) {
          final fill = fillBehind(text).computeLuminance() + 0.05;
          final ink =
              tester.widget<Text>(text).style!.color!.computeLuminance() + 0.05;
          expect(
            fill > ink ? fill / ink : ink / fill,
            greaterThanOrEqualTo(4.5),
            reason: '${tester.widget<Text>(text).data}',
          );
        }

        expectVisible(find.text('pre-match'));
        await tapPlay(tester);
        for (final (seconds, phase) in [
          (0, 'auto'),
          (20, 'transition'),
          (3, 'teleop'),
          (110, 'endgame'),
          (30, 'finished'),
        ]) {
          await tester.pump(Duration(seconds: seconds));
          expectVisible(find.text(phase));
          expectVisible(find.textContaining(':'));
        }
      });
    }
  });

  group('MatchTiming', () {
    // Game manual 6.4: 20 s auto, a 3 s delay, then 2:20 of teleop.
    test('frc: 2:40 to 2:20 in auto, 2:20 in the transition, then teleop', () {
      final frc = frcGame.timing;
      expect(frc.totalSeconds, 163);
      expect(frc.clockSeconds(163), 160); // 2:40 at the start
      expect(frc.clockSeconds(144), 141); // last auto second
      expect(frc.clockSeconds(143), 140); // transition: 2:20
      expect(frc.clockSeconds(141), 140);
      expect(frc.clockSeconds(140), 140); // teleop starts at 2:20
      expect(frc.clockSeconds(139), 139);
      expect(frc.clockSeconds(30), 30); // endgame is 0:30 on the clock
      expect(frc.clockSeconds(0), 0);
    });

    test('ftc: 30s auto, 8s transition, 2:00 teleop', () {
      final ftc = ftcGame.timing;
      expect(ftc.totalSeconds, 158);
      expect(ftc.clockSeconds(158), 150); // 2:30 at the start
      expect(ftc.clockSeconds(129), 121); // last auto second
      expect(ftc.clockSeconds(128), 120); // transition holds 2:00
      expect(ftc.clockSeconds(121), 120);
      expect(ftc.clockSeconds(120), 120); // teleop starts at 2:00
      expect(ftc.clockSeconds(119), 119);
      expect(ftc.clockSeconds(0), 0);
    });
  });
}
