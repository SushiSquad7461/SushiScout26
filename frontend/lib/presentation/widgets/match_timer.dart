import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import '../../core/animations.dart';
import '../theme/app_theme.dart';
import '../theme/team_brand.dart';

/// The phase lengths of one program's match. [MatchTimer] takes one of these
/// so the FRC and FTC forms can share the widget and still follow their own
/// field clock.
class MatchTiming {
  final int autoSeconds;

  /// The field-disabled pause between auto and teleop. The match clock holds
  /// through it.
  final int transitionSeconds;

  /// Teleop length, including the endgame window.
  final int teleopSeconds;

  /// How many seconds before the end the ENDGAME phase starts.
  final int endgameSeconds;

  const MatchTiming({
    required this.autoSeconds,
    required this.transitionSeconds,
    required this.teleopSeconds,
    required this.endgameSeconds,
  });

  /// FRC: 15s auto, 3s transition, 2:15 teleop, last 30s is endgame.
  static const MatchTiming frc = MatchTiming(
    autoSeconds: 15,
    transitionSeconds: 3,
    teleopSeconds: 135,
    endgameSeconds: 30,
  );

  /// FTC 2026-27 BIOBUZZ: 30s auto, 8s transition, 2:00 teleop. The endgame
  /// signal sounds with 20s left.
  static const MatchTiming ftc = MatchTiming(
    autoSeconds: 30,
    transitionSeconds: 8,
    teleopSeconds: 120,
    endgameSeconds: 20,
  );

  /// The internal tick count that drives phases and progress. This is NOT
  /// the clock the scout sees — see [clockSeconds].
  int get totalSeconds => autoSeconds + transitionSeconds + teleopSeconds;

  /// What the match clock reads before the match starts.
  int get clockStartSeconds => autoSeconds + teleopSeconds;

  /// The match clock reading for [remaining] internal ticks. Auto counts
  /// down from [clockStartSeconds]. The clock then holds at the teleop
  /// length through the transition, as on a real field, and teleop counts
  /// down to 0:00. Teleop and endgame readings equal the internal count.
  int clockSeconds(int remaining) {
    if (remaining > totalSeconds - autoSeconds) {
      return remaining - transitionSeconds;
    }
    if (remaining > teleopSeconds) return teleopSeconds;
    return remaining;
  }
}

/// Match timer.
///
/// **This widget is mounted as `AppBar(bottom: MatchTimer(...))` by both
/// scouting forms, so it sits INSIDE the app bar.** The app bar is "chrome" —
/// ink in both brightnesses (see [AppTheme.chrome]) — so every colour in here
/// must be read from the chrome pair, never from `colorScheme.surface` /
/// `onSurface`.
///
/// Painting it from the surface pair is what broke light mode: `surface` is
/// white in light mode, so the timer rendered as a white slab wedged inside the
/// black app bar, and the phase chip (fill `onSurface` = black, label hardcoded
/// `brand.ink` = black) came out as an empty black box.
///
/// All timer behaviour below — durations, phase thresholds, haptics, the
/// controller, `onMatchFinished` — is unchanged.
class MatchTimerController extends ChangeNotifier {
  /// The timer's live countdown, updated every tick. Lets an owning form
  /// read "how much time is left" on demand — for example to timestamp the
  /// moment a robot died — without polling MatchTimer's private state.
  ///
  /// This is the match CLOCK reading (see [MatchTimer.clockSeconds]), so a
  /// "died at" time recorded from it matches what the scout was looking at.
  final ValueNotifier<int> secondsRemaining = ValueNotifier<int>(
    MatchTimer.clockStartSeconds,
  );

  void start() {
    notifyListeners();
  }

  @override
  void dispose() {
    secondsRemaining.dispose();
    super.dispose();
  }
}

class MatchTimer extends StatefulWidget implements PreferredSizeWidget {
  final VoidCallback? onMatchFinished;
  final MatchTimerController? controller;

  /// Fires once per phase change, after the match has started, with the
  /// saturated flash color for the new phase (see `_phaseFlashColor`, which
  /// is deliberately not the chip's fill — some chips are grey or white and
  /// would flash invisibly). The owning form uses this to drive a brief
  /// screen-edge flash. Does not fire for the initial
  /// PRE-MATCH -> AUTO transition (starting the match already has its own
  /// UI cue); does fire for every other transition, including a reset back
  /// to PRE-MATCH.
  final ValueChanged<Color>? onPhaseChanged;

  /// The phase lengths this timer runs. Defaults to FRC; the FTC form passes
  /// [MatchTiming.ftc].
  final MatchTiming timing;

  const MatchTimer({
    super.key,
    this.onMatchFinished,
    this.controller,
    this.onPhaseChanged,
    this.timing = MatchTiming.frc,
  });

  /// FRC total match length: 15s auto + 3s field-disabled transition + 2:15
  /// teleop (including the 30s endgame window). This is the internal tick
  /// count that drives phases and progress, NOT the clock the scout sees —
  /// see [clockSeconds]. The FRC values stay here as constants; a timer
  /// with another [timing] reads its own lengths from that object.
  static const int totalDurationSeconds = 153;

  static const int autoSeconds = 15;
  static const int transitionSeconds = 3;

  /// What the match clock reads before the match starts: 2:30, as on a real
  /// field timer. FRC (15s + 2:15) and FTC (30s + 2:00) both start at 2:30.
  static const int clockStartSeconds = 150;

  /// The FRC match clock reading for [remaining] internal ticks. Auto counts
  /// 2:30 down to 2:15. The clock then holds at 2:15 through the 3s
  /// field-disabled transition, as on a real field, and teleop counts 2:15
  /// down to 0:00. Teleop and endgame readings equal the internal count, so
  /// the 30s endgame window still lines up with 0:30 on the clock.
  static int clockSeconds(int remaining) =>
      MatchTiming.frc.clockSeconds(remaining);

  @override
  State<MatchTimer> createState() => _MatchTimerState();

  @override
  Size get preferredSize => const Size.fromHeight(64);
}

class _MatchTimerState extends State<MatchTimer> {
  Timer? _timer;
  late final AppLifecycleListener _lifecycle;
  late int _secondsRemaining = widget.timing.totalSeconds;

  /// How long the match ran up to [_readAt]. A pause does not count.
  Duration _elapsed = Duration.zero;

  /// When the running timer last read the wall clock.
  DateTime _readAt = clock.now();

  bool _isRunning = false;
  MatchTiming get _timing => widget.timing;
  int get _totalDuration => _timing.totalSeconds;
  String? _lastNotifiedPhase;

  String get _currentPhase {
    if (!_isRunning && _secondsRemaining == _totalDuration) return "PRE-MATCH";
    if (_secondsRemaining > _totalDuration - _timing.autoSeconds) {
      return "AUTO";
    }
    if (_secondsRemaining <= 0) return "FINISHED";
    if (_secondsRemaining > _timing.teleopSeconds) {
      return "TRANSITION"; // field-disabled pause before teleop
    }
    if (_secondsRemaining <= _timing.endgameSeconds) return "ENDGAME";
    return "TELEOP";
  }

  /// Whether the timer has been started at least once (not at initial state).
  bool get _hasStarted => _isRunning || _secondsRemaining != _totalDuration;

  /// The chip fill for the current phase. Every value here is chosen to sit on
  /// ink chrome, and the chip's label colour is derived from it by luminance —
  /// so ENDGAME's dark red gets a white label rather than a black one.
  Color _phaseFill(TeamBrand brand, ColorScheme colorScheme) {
    switch (_currentPhase) {
      case "AUTO":
        return brand.accentHighlight; // french
      case "TRANSITION":
        return colorScheme.outline;
      case "TELEOP":
        return AppTheme.onChrome(brand); // paper, in both brightnesses
      case "ENDGAME":
        return colorScheme.error;
      case "FINISHED":
        return colorScheme.error;
      default:
        return AppTheme.mutedOnChrome(brand);
    }
  }

  /// Whichever of black and white reads better on [fill]. This is always
  /// 4.5:1 or more. [AppTheme.onFill] prefers white, and the brand uses it in
  /// many places, but white on the pink AUTO chip is only 2.6:1.
  static Color _labelOn(TeamBrand brand, Color fill) {
    final light = fill.computeLuminance() + 0.05;
    final onInk = light / (brand.ink.computeLuminance() + 0.05);
    final onPaper = (brand.paper.computeLuminance() + 0.05) / light;
    return onInk > onPaper ? brand.ink : brand.paper;
  }

  /// The screen-edge flash color for [phase]. Kept apart from [_phaseFill]
  /// on purpose: chip fills sit on ink chrome and include grey (TRANSITION)
  /// and paper (TELEOP), which barely show as a border flash. These are
  /// saturated, mutually distinct, and identical in light and dark themes.
  static Color _phaseFlashColor(String phase) {
    switch (phase) {
      case "AUTO":
        return const Color(0xFF00B8D4); // teal (never flashes today)
      case "TRANSITION":
        return const Color(0xFFFFC107); // amber: field disabled, pause
      case "TELEOP":
        return const Color(0xFF00C853); // green: go
      case "ENDGAME":
        return const Color(0xFFFF6D00); // orange: hurry
      case "FINISHED":
        return const Color(0xFFD50000); // red: match over
      default:
        return const Color(0xFF448AFF); // blue: PRE-MATCH (reset)
    }
  }

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _catchUp);
    widget.controller?.addListener(_handleControllerStart);
    _lastNotifiedPhase = _currentPhase;
    widget.controller?.secondsRemaining.value = _timing.clockSeconds(
      _secondsRemaining,
    );
  }

  /// Keeps [MatchTimerController.secondsRemaining] in sync and fires
  /// [MatchTimer.onPhaseChanged] when the phase actually changed since the
  /// last tick. Suppresses the notification when the *previous* phase was
  /// PRE-MATCH: that covers both the very first AUTO transition (no real
  /// change to announce yet) and every subsequent "start" after a reset,
  /// which get their own UI cue from pressing play. A reset landing back on
  /// PRE-MATCH from any other phase still notifies, matching every other
  /// phase change.
  void _syncControllerAndNotifyPhase() {
    widget.controller?.secondsRemaining.value = _timing.clockSeconds(
      _secondsRemaining,
    );
    final newPhase = _currentPhase;
    if (_lastNotifiedPhase != null &&
        _lastNotifiedPhase != newPhase &&
        _lastNotifiedPhase != "PRE-MATCH") {
      widget.onPhaseChanged?.call(_phaseFlashColor(newPhase));
    }
    _lastNotifiedPhase = newPhase;
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_handleControllerStart);
    _lifecycle.dispose();
    _timer?.cancel();
    super.dispose();
  }

  void _handleControllerStart() {
    if (!_isRunning && _secondsRemaining == _totalDuration) {
      _startTimer();
    }
  }

  void _toggleTimer() {
    if (_isRunning) {
      _readClock();
      _stopTimer();
      AppHaptics.light();
    } else {
      if (_secondsRemaining <= 0) _resetTimer();
      _startTimer();
      AppHaptics.medium();
    }
  }

  void _startTimer() {
    _elapsed = Duration(seconds: _totalDuration - _secondsRemaining);
    _readAt = clock.now();
    setState(() => _isRunning = true);
    _scheduleTick();
  }

  /// Ticks when the next whole second of the match is over.
  void _scheduleTick() {
    final wait = Duration(seconds: _elapsed.inSeconds + 1) - _elapsed;
    _timer = Timer(wait, () {
      if (!mounted) return;
      if (_secondsRemaining > 0) {
        _readClock(atLeast: wait);
        _scheduleTick();
      } else {
        _stopTimer();
        AppHaptics.heavy();
        widget.onMatchFinished?.call();
      }
    });
  }

  /// Sets the time from the wall clock. To count ticks is not enough: none
  /// come while the phone suspends the app, and a slow app skips some.
  ///
  /// The device clock can jump back. The time then moves on by [atLeast].
  void _readClock({Duration atLeast = Duration.zero}) {
    final now = clock.now();
    final passed = now.difference(_readAt);
    _readAt = now;
    _elapsed += passed > atLeast ? passed : atLeast;
    setState(
      () => _secondsRemaining = max(0, _totalDuration - _elapsed.inSeconds),
    );
    _syncControllerAndNotifyPhase();
  }

  /// Shows the right time as soon as the app is back.
  void _catchUp() {
    if (!_isRunning) return;
    _timer?.cancel();
    _readClock();
    _scheduleTick();
  }

  void _stopTimer() {
    _timer?.cancel();
    if (mounted) setState(() => _isRunning = false);
  }

  void _resetTimer() {
    _stopTimer();
    AppHaptics.error();
    if (mounted) {
      setState(() => _secondsRemaining = _totalDuration);
      _syncControllerAndNotifyPhase();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final brand = BrandScope.of(context);

    // Chrome, not surface — this widget lives inside the app bar.
    final chrome = AppTheme.chrome(brand);
    final onChrome = AppTheme.onChrome(brand);

    final phaseFill = _phaseFill(brand, colorScheme);
    // A thin progress line or a 28dp icon in #c10000 on black is 2.2:1, so the
    // line and the icon step up to paper when the fill is too dark to read;
    // the chip keeps the true phase colour.
    final phaseAccent = AppTheme.legibleOn(chrome, phaseFill, onChrome);

    final clock = _timing.clockSeconds(_secondsRemaining);
    final minutes = clock ~/ 60;
    final seconds = (clock % 60).toString().padLeft(2, '0');
    final progress = 1.0 - (_secondsRemaining / _totalDuration);

    return Container(
      height: 64,
      decoration: BoxDecoration(
        color: chrome,
        border: Border(
          bottom: BorderSide(color: onChrome, width: AppTheme.ruleWidth),
        ),
      ),
      child: Column(
        children: [
          // Progress indicator
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: progress),
            duration: const Duration(milliseconds: 300),
            builder: (context, value, _) {
              return LinearProgressIndicator(
                value: value,
                backgroundColor: Colors.transparent,
                valueColor: AlwaysStoppedAnimation<Color>(phaseAccent),
                minHeight: 4,
              );
            },
          ),

          // Controls row
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppTheme.spacingMd,
              ),
              child: Row(
                children: [
                  // Play/Pause button (48dp minimum)
                  Semantics(
                    label: _isRunning
                        ? 'Pause match timer'
                        : _secondsRemaining <= 0
                        ? 'Restart match timer'
                        : 'Start match timer',
                    button: true,
                    child: IconButton(
                      onPressed: _toggleTimer,
                      icon: Icon(
                        _isRunning
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
                      iconSize: 28,
                      style: IconButton.styleFrom(
                        foregroundColor: phaseAccent,
                        minimumSize: const Size(48, 48),
                      ),
                      tooltip: _isRunning ? "Pause" : "Start",
                    ),
                  ),

                  // Reset button — visible when timer has been used
                  if (_hasStarted)
                    Semantics(
                      label: 'Reset match timer to 2 minutes 30 seconds',
                      button: true,
                      child: IconButton(
                        onPressed: _resetTimer,
                        icon: const Icon(Icons.replay_rounded),
                        iconSize: 22,
                        style: IconButton.styleFrom(
                          foregroundColor: AppTheme.mutedOnChrome(brand),
                          minimumSize: const Size(48, 48),
                        ),
                        tooltip: "Reset",
                      ),
                    ),

                  const SizedBox(width: AppTheme.spacingSm),

                  // Phase label
                  Semantics(
                    label:
                        'Current match phase: ${_currentPhase.toLowerCase()}',
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppTheme.spacingSm,
                        vertical: AppTheme.spacingXs,
                      ),
                      decoration: BoxDecoration(color: phaseFill),
                      child: Text(
                        // Lowercased at render only — the raw value is a
                        // switch key for _phaseFill and the phase tests.
                        _currentPhase.toLowerCase(),
                        style: theme.textTheme.labelMedium?.copyWith(
                          // Derived from the fill, so it can never come out
                          // black-on-black or black-on-dark-red.
                          color: _labelOn(brand, phaseFill),
                          letterSpacing: 1.2,
                        ),
                      ),
                    ),
                  ),

                  const Spacer(),

                  // Timer display
                  Semantics(
                    label:
                        '$minutes minutes and ${clock % 60} seconds remaining',
                    liveRegion: true,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppTheme.spacingMd,
                        vertical: AppTheme.spacingSm,
                      ),
                      child: Text(
                        '$minutes:$seconds',
                        style: AppTheme.display(
                          brand,
                          size: 24,
                          letterSpacing: 0.02,
                          color: onChrome,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
