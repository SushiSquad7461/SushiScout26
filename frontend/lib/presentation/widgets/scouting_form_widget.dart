import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../data/games/game.dart';
import '../../data/models/event.dart';
import '../../data/models/match_report.dart';
import '../../data/repositories/firestore_repository.dart';
import '../../data/repositories/providers.dart';
import '../theme/app_theme.dart';
import '../theme/team_brand.dart';
import 'color_bar.dart';
import 'connection_status.dart';
import 'match_timer.dart';

/// Fixed width for both sides of the wizard's bottom bar. The form wraps its
/// back-button slot and its [ScoutingWizardNextButton] in a [ScoutingWizardBottomSlot] of this
/// width, so [ScoutingWizardPageIndicator] sits at the true center of the
/// bar. Before this constant existed, the back slot was a bare
/// `SizedBox(width: 100)` while the next/submit button sized itself to its
/// label ("next" vs. "submit"/"save") plus an optional spinner — unequal
/// widths pushed the indicator off center.
const double kWizardBottomBarSlotWidth = 112;

/// Wraps [child] in a fixed-width slot, scaling it down rather than letting
/// it overflow if it's ever wider than the slot. See
/// [kWizardBottomBarSlotWidth].
class ScoutingWizardBottomSlot extends StatelessWidget {
  final Widget child;

  const ScoutingWizardBottomSlot({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: kWizardBottomBarSlotWidth,
      child: FittedBox(fit: BoxFit.scaleDown, child: child),
    );
  }
}

/// Drives [PhaseFlashOverlay]: call [flash] with a phase's color to trigger
/// a brief edge glow. Owned by the form screen, with the same lifecycle as
/// [MatchTimerController].
class PhaseFlashController extends ChangeNotifier {
  Color? _color;
  Color? get color => _color;

  void flash(Color color) {
    _color = color;
    notifyListeners();
  }
}

/// Wraps [child] with a brief colored edge glow whenever
/// [controller.flash] fires — the visual cue for a match-phase change. The
/// glow ignores pointer events, so it never blocks the form underneath.
class PhaseFlashOverlay extends StatefulWidget {
  final PhaseFlashController controller;
  final Widget child;

  const PhaseFlashOverlay({
    super.key,
    required this.controller,
    required this.child,
  });

  @override
  State<PhaseFlashOverlay> createState() => _PhaseFlashOverlayState();
}

class _PhaseFlashOverlayState extends State<PhaseFlashOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation;
  Color? _flashColor;

  @override
  void initState() {
    super.initState();
    // Created eagerly here, rather than as a `late final` field initializer,
    // so vsync's ancestor lookup runs while the element tree is still
    // active. A lazy initializer would defer creation to whichever access
    // comes first — which, if `flash` is never called, is `dispose()`,
    // after the element has already deactivated.
    _animation = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    widget.controller.addListener(_handleFlash);
  }

  void _handleFlash() {
    setState(() => _flashColor = widget.controller.color);
    _animation.forward(from: 0);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleFlash);
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        widget.child,
        if (_flashColor != null)
          // Positioned.fill, because a Stack's non-positioned children get
          // loose constraints — without this, the childless DecoratedBox
          // below sizes to Size.zero and its border paints nothing.
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _animation,
                builder: (context, _) => Opacity(
                  opacity: 1.0 - _animation.value,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: _flashColor!, width: 6),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// The "mark now"/edit control and reason field shown under the Robot
/// Died toggle on both forms' teleop page. Shared so the two copies can't
/// drift.
class RobotDiedTimeAndReason extends StatelessWidget {
  final int? diedAtSeconds;

  /// The running match clock. Null in an edit, where no match runs: the scout
  /// then types the time.
  final ValueListenable<int>? liveSecondsRemaining;

  /// Limits the time that the scout can type.
  final MatchTiming timing;
  final ValueChanged<int> onDiedAtSecondsChanged;
  final TextEditingController reasonController;

  const RobotDiedTimeAndReason({
    super.key,
    required this.diedAtSeconds,
    required this.liveSecondsRemaining,
    required this.timing,
    required this.onDiedAtSecondsChanged,
    required this.reasonController,
  });

  static String formatMmSs(int seconds) {
    final minutes = seconds ~/ 60;
    final secs = (seconds % 60).toString().padLeft(2, '0');
    return '$minutes:$secs';
  }

  Future<void> _editTime(BuildContext context) async {
    final result = await showDialog<int>(
      context: context,
      builder: (_) => _DiedTimeDialog(
        initialSeconds: diedAtSeconds ?? liveSecondsRemaining?.value,
        maxSeconds: timing.clockStartSeconds,
      ),
    );
    if (result != null) onDiedAtSecondsChanged(result);
  }

  @override
  Widget build(BuildContext context) {
    final clock = liveSecondsRemaining;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (diedAtSeconds == null)
          OutlinedButton.icon(
            icon: const Icon(Icons.timer_outlined),
            label: Text(clock == null ? 'set time' : 'mark now'),
            onPressed: () => clock == null
                ? _editTime(context)
                : onDiedAtSecondsChanged(clock.value),
          )
        else
          InkWell(
            onTap: () => _editTime(context),
            child: Chip(
              avatar: const Icon(Icons.timer_outlined, size: 18),
              label: Text('died at ${formatMmSs(diedAtSeconds!)}'),
            ),
          ),
        const SizedBox(height: AppTheme.spacingSm),
        TextField(
          controller: reasonController,
          maxLines: 2,
          decoration: const InputDecoration(
            labelText: 'Reason (optional)',
            border: OutlineInputBorder(),
          ),
        ),
      ],
    );
  }
}

/// Closes with the time in seconds, or with null on cancel or with no time.
///
/// Owns its controllers, because the fields still use them while the dialog
/// fades out.
class _DiedTimeDialog extends StatefulWidget {
  final int? initialSeconds;
  final int maxSeconds;

  const _DiedTimeDialog({
    required this.initialSeconds,
    required this.maxSeconds,
  });

  @override
  State<_DiedTimeDialog> createState() => _DiedTimeDialogState();
}

class _DiedTimeDialogState extends State<_DiedTimeDialog> {
  late final _minutesCtrl = _controllerFor((seconds) => seconds ~/ 60);
  late final _secondsCtrl = _controllerFor((seconds) => seconds % 60);

  TextEditingController _controllerFor(int Function(int seconds) part) {
    final initial = widget.initialSeconds;
    return TextEditingController(
      text: initial == null ? '' : '${part(initial)}',
    );
  }

  bool _showErrors = false;

  /// The number in a field: 0 if it is empty, null if it holds other text.
  static int? _number(TextEditingController field) {
    final text = field.text.trim();
    return text.isEmpty ? 0 : int.tryParse(text);
  }

  InputDecoration _decoration(String label, TextEditingController field) =>
      InputDecoration(
        labelText: label,
        errorText: _showErrors && _number(field) == null
            ? 'numbers only'
            : null,
      );

  @override
  void dispose() {
    _minutesCtrl.dispose();
    _secondsCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('set died/disabled time'),
      content: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _minutesCtrl,
              keyboardType: TextInputType.number,
              decoration: _decoration('min', _minutesCtrl),
            ),
          ),
          const SizedBox(width: AppTheme.spacingMd),
          Expanded(
            child: TextField(
              controller: _secondsCtrl,
              keyboardType: TextInputType.number,
              decoration: _decoration('sec', _secondsCtrl),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('cancel'),
        ),
        FilledButton(
          onPressed: () {
            if (_minutesCtrl.text.isEmpty && _secondsCtrl.text.isEmpty) {
              Navigator.pop(context);
              return;
            }
            final minutes = _number(_minutesCtrl);
            final seconds = _number(_secondsCtrl);
            // "1:30" in one field once stored 0:00.
            if (minutes == null || seconds == null) {
              setState(() => _showErrors = true);
              return;
            }
            final total = (minutes * 60 + seconds).clamp(0, widget.maxSeconds);
            Navigator.pop(context, total);
          },
          child: const Text('set'),
        ),
      ],
    );
  }
}

/// The "cause of defense" label plus segmented control shown under a
/// Defense Rating slider on both forms, once the rating is above 0 — a
/// cause is meaningless at 0. Shared so the two copies can't drift.
class DefenseCauseSelector extends StatelessWidget {
  final String? cause;
  final ValueChanged<String?> onChanged;

  const DefenseCauseSelector({
    super.key,
    required this.cause,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: AppTheme.spacingSm),
        Text(
          "cause of defense",
          style: theme.textTheme.labelLarge?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppTheme.spacingSm),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'broke', label: Text('robot broke')),
            ButtonSegment(value: 'strategic', label: Text('strategic')),
          ],
          selected: cause == null ? const {} : {cause!},
          emptySelectionAllowed: true,
          onSelectionChanged: (val) =>
              onChanged(val.isEmpty ? null : val.first),
        ),
        const SizedBox(height: AppTheme.spacingMd),
      ],
    );
  }
}

/// The `matchId` stored in a report, for example `teamA_2026casj_qm7`.
String matchIdFor(String eventId, int matchNumber) =>
    '${eventId}_qm$matchNumber';

/// The Firestore document id of a new report.
///
/// Takes numbers, not the typed text. "07" and "7" are the same match, and
/// the Sheets export finds a row by this same number format.
String reportIdFor(String eventId, int matchNumber, int teamNumber) =>
    '${matchIdFor(eventId, matchNumber)}_$teamNumber';

abstract class ScoutingFormWidget extends ConsumerStatefulWidget {
  final String eventId;
  final Event event;

  /// When non-null, the wizard edits this match in place instead of
  /// submitting a new one: the setup page (scouter/match/team/alliance) is
  /// skipped so those identifying fields can't be changed, and the wizard
  /// writes back via `updateMatch` using this match's original document id.
  final MatchReport? existingMatch;

  const ScoutingFormWidget({
    super.key,
    required this.eventId,
    required this.event,
    this.existingMatch,
  });
}

/// Mixin that dismisses the keyboard when the user taps outside of a text field.
/// Apply to ConsumerState subclasses of [ScoutingFormWidget].
mixin KeyboardDismissMixin<T extends ScoutingFormWidget> on ConsumerState<T> {
  /// Wrap your Scaffold body with this to dismiss the keyboard on tap outside.
  Widget dismissKeyboardOnTap({required Widget child}) {
    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      behavior: HitTestBehavior.translucent,
      child: child,
    );
  }
}

/// Runs one step of the wizard at a time: a page change, a question or a save.
///
/// The page number changes halfway through the page animation. Without this,
/// the second tap of a slow double tap on "next" skips a page. On the last
/// page before the review, it submits the report.
mixin WizardStepMixin<T extends ScoutingFormWidget> on ConsumerState<T> {
  bool _stepRunning = false;

  /// True while a step runs. Next, back and submit then do nothing.
  bool get stepRunning => _stepRunning;

  /// Runs [step], unless another one still runs. The future of a page
  /// animation also ends when the animation stops early, so the wizard cannot
  /// stay locked.
  Future<void> runStep(Future<void> Function() step) async {
    if (_stepRunning) return;
    setState(() => _stepRunning = true);
    try {
      await step();
    } finally {
      if (mounted) setState(() => _stepRunning = false);
    }
  }
}

/// Takes the focus from a text field. Call this before a dialog: when it closes,
/// Flutter gives the focus back, and the keyboard opens over the "next" button.
void _hideKeyboard() => FocusManager.instance.primaryFocus?.unfocus();

/// Asks before the scout leaves the form and loses what they entered.
mixin UnsavedInputMixin<T extends ScoutingFormWidget> on WizardStepMixin<T> {
  late final List<Object?> _inputAtStart;

  /// Every value that the scout can change, always in the same order.
  List<Object?> get currentInput;

  /// The text fields. They change without a rebuild of the form.
  List<TextEditingController> get textFields;

  /// Call this at the end of `initState`. What the form fills in by itself,
  /// such as the scouter name from the settings, is then not input.
  void rememberInput() => _inputAtStart = currentInput;

  bool get _inputChanged => !listEquals(_inputAtStart, currentInput);

  /// Handles the back button of the phone and the arrow in the app bar.
  Widget handleBack({
    required bool isFirstPage,
    required VoidCallback onPreviousPage,
    required Widget child,
  }) {
    return ListenableBuilder(
      listenable: Listenable.merge(textFields),
      builder: (context, child) => PopScope(
        canPop: isFirstPage && !stepRunning && !_inputChanged,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) return;
          isFirstPage ? _leave() : onPreviousPage();
        },
        child: child!,
      ),
      child: child,
    );
  }

  Future<void> _leave() => runStep(() async {
    if (_inputChanged) {
      _hideKeyboard();
      final discard = await showDialog<bool>(
        context: context,
        builder: (_) => _DiscardDialog(isEdit: widget.existingMatch != null),
      );
      if (discard != true) return;
    }
    if (mounted) Navigator.pop(context);
  });
}

class _DiscardDialog extends StatelessWidget {
  final bool isEdit;

  const _DiscardDialog({required this.isEdit});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(isEdit ? 'discard your changes?' : 'discard this report?'),
      content: Text(
        isEdit
            ? 'Your changes are not saved yet.'
            : 'This report is not saved yet.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('discard'),
        ),
        // The filled button is the safe one.
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('keep editing'),
        ),
      ],
    );
  }
}

/// Asks the scout before a new report replaces one the team already has.
///
/// A report's document id is its event, match and team. A second report for
/// the same match and team therefore overwrites the first one.
///
/// Known bound: two scouts who are both offline cannot see each other's
/// report. Neither gets a warning, and the report that uploads last stays.
mixin DuplicateReportMixin<T extends ScoutingFormWidget> on ConsumerState<T> {
  final _agreedToReplace = <String>{};

  /// The repository of the team that the form was opened for. A slow team switch
  /// can end while the form is open. A save for the new team, with an event of
  /// the old one, is refused by the server, and the report is lost.
  late final FirestoreRepository repository;

  @override
  void initState() {
    super.initState();
    repository = ref.read(firestoreRepositoryProvider);
    if (widget.existingMatch == null) {
      // Riverpod pauses the dashboard's subscription while this form covers
      // it. Without this one, a report that arrives meanwhile stays unseen.
      ref.listenManual(matchesViewProvider, (_, _) {});
      // The same for a game that is published meanwhile.
      ref.listenManual(gameCatalogProvider, (_, _) {});
    }
  }

  /// Which version of a report the scout agreed to replace.
  static String _versionOf(MatchReport report) =>
      '${report.id}|${report.scouterName}|'
      '${report.createdAt.microsecondsSinceEpoch}';

  /// Live reports in this event for the same match and team.
  ///
  /// Reads the open matches stream, not the document. The rules deny a `get`
  /// on a report that does not exist. With no list yet (loading or failed),
  /// this is empty, so a save is never blocked.
  List<MatchReport> _duplicatesOf(int matchNumber, int teamNumber) => [
    for (final match
        in ref.read(matchesViewProvider).value?.matches ??
            const <MatchReport>[])
      if (!match.isDeleted &&
          match.eventId == widget.eventId &&
          match.matchNumber == matchNumber &&
          match.teamNumber == teamNumber)
        match,
  ];

  /// Whether a new report for this match and team can go ahead. Asks once
  /// for each report it would replace. Always true for an edit.
  Future<bool> confirmReplacingDuplicate({
    required int matchNumber,
    required int teamNumber,
  }) async {
    if (widget.existingMatch != null) return true;
    while (true) {
      final unasked = _duplicatesOf(
        matchNumber,
        teamNumber,
      ).where((match) => !_agreedToReplace.contains(_versionOf(match)));
      if (unasked.isEmpty) return true;

      final duplicate = unasked.first;
      _hideKeyboard();
      final replace = await showDialog<bool>(
        context: context,
        builder: (_) => _DuplicateReportDialog(existing: duplicate),
      );
      if (replace != true || !mounted) return false;
      _agreedToReplace.add(_versionOf(duplicate));
    }
  }

  /// Saves a new report over the ones the scout agreed to replace.
  Future<void> createReplacingDuplicates(MatchReport report) async {
    // An older build put the typed text ("07") into the id. This report does
    // not overwrite that document, so move it to the trash.
    final oldIds = [
      for (final match in _duplicatesOf(report.matchNumber, report.teamNumber))
        if (match.id != report.id &&
            _agreedToReplace.contains(_versionOf(match)))
          match.id,
    ];
    await repository.createMatch(
      widget.eventId,
      report,
      newEventGameId: ref
          .read(gameCatalogProvider)
          .current(report.programType)
          .id,
    );
    for (final id in oldIds) {
      await repository.trashMatch(widget.eventId, id);
    }
  }
}

class _DuplicateReportDialog extends StatelessWidget {
  final MatchReport existing;

  const _DuplicateReportDialog({required this.existing});

  @override
  Widget build(BuildContext context) {
    final name = existing.scouterName.trim();
    return AlertDialog(
      title: const Text('already scouted'),
      scrollable: true,
      content: Text(
        '${name.isEmpty ? 'Another scout' : name} already saved a report for '
        'match ${existing.matchNumber}, team ${existing.teamNumber}. If you '
        'continue, your report replaces it.\n\n'
        'Check the match and team numbers first.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('replace report'),
        ),
        // The filled button is the safe one.
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('fix the numbers'),
        ),
      ],
    );
  }
}

/// The brand band shown as an [AppBar.bottom] on every scouting form: the
/// team's colour bar plus the running match timer. Shared by FRC and FTC
/// forms so a future restyle only has to change one widget, and height is
/// derived from [MatchTimer.preferredSize] instead of a hand-copied literal.
class ScoutingFormBrandBand extends StatelessWidget
    implements PreferredSizeWidget {
  final MatchTimerController timerController;
  final ValueChanged<Color>? onPhaseChanged;

  /// The phase lengths the timer runs.
  final MatchTiming timing;

  const ScoutingFormBrandBand({
    super.key,
    required this.timerController,
    this.onPhaseChanged,
    required this.timing,
  });

  @override
  Size get preferredSize => Size.fromHeight(
    MatchTimer(
          controller: timerController,
          timing: timing,
        ).preferredSize.height +
        AppTheme.colorBarThickness,
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ColorBar(brand: BrandScope.of(context)),
        MatchTimer(
          controller: timerController,
          onPhaseChanged: onPhaseChanged,
          timing: timing,
        ),
      ],
    );
  }
}

/// Read-only strip shown at the top of the wizard in edit mode, since the
/// setup page (where this info is normally entered/changed) is skipped — a
/// scout correcting game data shouldn't also be able to reassign the match
/// to a different team or alliance. Shared by FRC and FTC forms so the two
/// copies can't drift.
class ScoutingLockedMatchBanner extends StatelessWidget {
  final String teamNumber;
  final String matchNumber;
  final String alliance;

  const ScoutingLockedMatchBanner({
    super.key,
    required this.teamNumber,
    required this.matchNumber,
    required this.alliance,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: AppTheme.spacingMd,
        vertical: AppTheme.spacingSm,
      ),
      color: colorScheme.surfaceContainerHighest,
      child: Row(
        children: [
          Icon(
            Icons.lock_outline,
            size: 16,
            color: colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: AppTheme.spacingSm),
          Expanded(
            child: Text(
              "Team $teamNumber • Q$matchNumber • $alliance Alliance",
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The wizard page-step dots shown in a scouting form's bottom bar. Square,
/// per the design's geometry; the "upcoming" dot uses [ColorScheme.outline]
/// rather than `surfaceContainerHighest`, which is ~(64,64,64) and reads at
/// only 1.5:1 against the near-black bottom bar.
class ScoutingWizardPageIndicator extends StatelessWidget {
  final ColorScheme colorScheme;
  final int currentPage;
  final int pageCount;

  const ScoutingWizardPageIndicator({
    super.key,
    required this.colorScheme,
    required this.currentPage,
    required this.pageCount,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: List.generate(pageCount, (index) {
        final isActive = currentPage == index;
        final isPast = index < currentPage;

        return AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          margin: const EdgeInsets.symmetric(horizontal: 3),
          width: isActive ? 24 : 8,
          height: 8,
          decoration: BoxDecoration(
            color: isActive
                ? colorScheme.primary
                : isPast
                ? colorScheme.primary.withValues(alpha: 0.5)
                : colorScheme.outline,
          ),
        );
      }),
    );
  }
}

/// The wizard's Next/Submit action. Label then chevron, per the design's
/// "next ›" — `FilledButton.icon` puts the icon first, which read as
/// "← next", so this hand-builds the row instead.
class ScoutingWizardNextButton extends StatelessWidget {
  final bool isLastPage;
  final bool submitting;
  final VoidCallback? onPressed;
  final String finishLabel;

  const ScoutingWizardNextButton({
    super.key,
    required this.isLastPage,
    required this.submitting,
    required this.onPressed,
    this.finishLabel = "submit",
  });

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: submitting ? null : onPressed,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(isLastPage ? (submitting ? "saving…" : finishLabel) : "next"),
          const SizedBox(width: AppTheme.spacingSm),
          if (submitting)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            Icon(
              isLastPage ? Icons.check_rounded : Icons.arrow_forward_rounded,
            ),
        ],
      ),
    );
  }
}
