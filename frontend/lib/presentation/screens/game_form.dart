import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/app_error.dart';
import '../../core/errors/error_mapper.dart';
import '../../core/validation/form_validators.dart';
import '../../data/games/game.dart';
import '../../data/models/match_report.dart';
import '../widgets/scouting_form_widget.dart';
import '../widgets/match_timer.dart';
import '../widgets/counter_card.dart';
import '../../data/local/preferences.dart';
import '../theme/app_theme.dart';
import '../../core/animations.dart';

/// The scouting form of every game. Its pages and controls come from [game], so a
/// new game needs no change here (docs/NEW_GAME.md).
class GameForm extends ScoutingFormWidget {
  /// The form keeps this game while it is open, also if a new one is published.
  final GameDefinition game;

  GameForm({
    super.key,
    required super.event,
    required this.game,
    super.existingMatch,
  }) : super(eventId: event.id);

  @override
  ConsumerState<GameForm> createState() => _GameFormState();
}

class _GameFormState extends ConsumerState<GameForm>
    with
        KeyboardDismissMixin,
        DuplicateReportMixin,
        WizardStepMixin,
        UnsavedInputMixin {
  final PageController _pageController = PageController();
  final MatchTimerController _timerController = MatchTimerController();
  final PhaseFlashController _phaseFlashController = PhaseFlashController();
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();

  int _currentPage = 0;
  bool _submitting = false;

  // Form Data
  final _matchNumberCtrl = TextEditingController();
  final _teamNumberCtrl = TextEditingController();
  String _alliance = 'Red';
  final _scouterNameCtrl = TextEditingController();

  /// The value of each field of the game, by its key.
  final _values = <String, Object>{};

  // Recorded in every game
  String? _defenseCause;
  bool _died = false;
  int? _diedAtSeconds;
  final _diedReasonCtrl = TextEditingController();
  final _commentsCtrl = TextEditingController();

  GameDefinition get _game => widget.game;
  bool get _isEditing => widget.existingMatch != null;

  int get _matchNumber => int.tryParse(_matchNumberCtrl.text) ?? 0;
  int get _teamNumber => int.tryParse(_teamNumberCtrl.text) ?? 0;

  @override
  void initState() {
    super.initState();
    final existing = widget.existingMatch;
    for (final field in _game.fields) {
      _values[field.key] = field.read(existing?.gameData ?? const {});
    }
    if (existing != null) {
      _scouterNameCtrl.text = existing.scouterName;
      _matchNumberCtrl.text = '${existing.matchNumber}';
      _teamNumberCtrl.text = '${existing.teamNumber}';
      _alliance = existing.alliance;
      _defenseCause = existing.defenseCause;
      _died = existing.robotDied;
      _diedAtSeconds = existing.diedAtSeconds;
      _diedReasonCtrl.text = existing.diedReason;
      _commentsCtrl.text = existing.comments;
    } else {
      final settings = ref.read(settingsProvider);
      _scouterNameCtrl.text = settings[PrefKeys.scouterName] ?? '';
    }
    rememberInput();
  }

  /// The report data as Firestore stores it.
  Map<String, dynamic> get _gameData => {
    ..._values,
    'defense_cause': _defenseCause,
    'robot_died': _died,
    'died_at_seconds': _diedAtSeconds,
    'died_reason': _diedReasonCtrl.text,
  };

  @override
  List<Object?> get currentInput => [
    for (final field in textFields) field.text,
    _alliance,
    ..._gameData.values,
  ];

  @override
  List<TextEditingController> get textFields => [
    _scouterNameCtrl,
    _matchNumberCtrl,
    _teamNumberCtrl,
    _diedReasonCtrl,
    _commentsCtrl,
  ];

  @override
  void dispose() {
    _pageController.dispose();
    _timerController.dispose();
    _phaseFlashController.dispose();
    _matchNumberCtrl.dispose();
    _teamNumberCtrl.dispose();
    _scouterNameCtrl.dispose();
    _diedReasonCtrl.dispose();
    _commentsCtrl.dispose();
    super.dispose();
  }

  int get _pageCount => _isEditing ? 4 : 5;

  Future<void> _nextPage() => runStep(() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    if (_currentPage == 0 && !_isEditing) {
      final canContinue = await _confirmNumbers();
      if (!mounted || !canContinue) return;
      _timerController.start();
    }

    if (_currentPage < _pageCount - 1) {
      await _pageController.nextPage(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    } else {
      await _submit();
    }
  });

  Future<bool> _confirmNumbers() => confirmReplacingDuplicate(
    matchNumber: _matchNumber,
    teamNumber: _teamNumber,
  );

  Future<void> _prevPage() => runStep(() async {
    if (_currentPage > 0) {
      await _pageController.previousPage(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return handleBack(
      isFirstPage: _currentPage == 0,
      onPreviousPage: _prevPage,
      child: dismissKeyboardOnTap(
        child: PhaseFlashOverlay(
          controller: _phaseFlashController,
          child: Scaffold(
            appBar: AppBar(
              title: Text(
                _isEditing ? "edit • ${widget.event.name}" : widget.event.name,
              ),
              // Brand band sits between the app bar and the timer, as in the
              // design — the scout screen was the one screen missing it.
              bottom: ScoutingFormBrandBand(
                timerController: _timerController,
                timing: _game.timing,
                onPhaseChanged: _phaseFlashController.flash,
              ),
            ),
            body: SafeArea(
              child: Column(
                children: [
                  if (_isEditing)
                    ScoutingLockedMatchBanner(
                      teamNumber: _teamNumberCtrl.text,
                      matchNumber: _matchNumberCtrl.text,
                      alliance: _alliance,
                    ),
                  Expanded(
                    child: Form(
                      key: _formKey,
                      child: PageView(
                        controller: _pageController,
                        physics: const NeverScrollableScrollPhysics(),
                        onPageChanged: (idx) =>
                            setState(() => _currentPage = idx),
                        children: [
                          if (!_isEditing)
                            _buildPage("setup", _buildSetup(context)),
                          for (final page in GamePage.values)
                            _buildPage(page.title, _buildFields(page)),
                          _buildPage("review & submit", _buildReview(context)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            bottomNavigationBar: _buildBottomBar(context, colorScheme),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context, ColorScheme colorScheme) {
    return Container(
      padding: EdgeInsets.only(
        left: AppTheme.spacingMd,
        right: AppTheme.spacingMd,
        top: AppTheme.spacingSm,
        bottom: MediaQuery.of(context).viewPadding.bottom + AppTheme.spacingSm,
      ),
      decoration: BoxDecoration(
        color: colorScheme.surface,
        border: Border(top: BorderSide(color: colorScheme.outlineVariant)),
      ),
      child: Row(
        children: [
          ScoutingWizardBottomSlot(
            child: _currentPage > 0
                ? TextButton.icon(
                    onPressed: _submitting ? null : _prevPage,
                    icon: const Icon(Icons.arrow_back_rounded),
                    label: const Text("back"),
                  )
                : const SizedBox.shrink(),
          ),

          const Spacer(),

          // Page indicator
          _buildPageIndicator(colorScheme),

          const Spacer(),

          ScoutingWizardBottomSlot(
            child: ScoutingWizardNextButton(
              isLastPage: _currentPage == _pageCount - 1,
              submitting: _submitting,
              onPressed: _nextPage,
              finishLabel: _isEditing ? "save" : "submit",
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPageIndicator(ColorScheme colorScheme) {
    return ScoutingWizardPageIndicator(
      colorScheme: colorScheme,
      currentPage: _currentPage,
      pageCount: _pageCount,
    );
  }

  Widget _buildPage(String title, Widget content) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.all(AppTheme.spacingMd),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: theme.textTheme.headlineSmall),
          const SizedBox(height: AppTheme.spacingSm),
          const Divider(height: 1),
          const SizedBox(height: AppTheme.spacingMd),
          Expanded(
            child: SingleChildScrollView(
              // Room for an outlined field's floating label, which sits
              // half above the field and clips at the scroll area's edge.
              padding: const EdgeInsets.only(top: AppTheme.spacingSm),
              child: content,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSetup(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextFormField(
          controller: _scouterNameCtrl,
          decoration: const InputDecoration(
            labelText: "scouter name",
            prefixIcon: Icon(Icons.person_outline),
            border: OutlineInputBorder(),
          ),
          textInputAction: TextInputAction.next,
          validator: (v) => FormValidators.required(v, "Scouter Name"),
          autovalidateMode: AutovalidateMode.onUserInteraction,
        ),
        const SizedBox(height: AppTheme.spacingMd),

        Row(
          children: [
            Expanded(
              child: TextFormField(
                controller: _matchNumberCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: "match #",
                  prefixIcon: Icon(Icons.tag),
                  border: OutlineInputBorder(),
                  errorMaxLines: 3,
                ),
                textInputAction: TextInputAction.next,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(3),
                ],
                validator: FormValidators.matchNumber,
                autovalidateMode: AutovalidateMode.onUserInteraction,
              ),
            ),
            const SizedBox(width: AppTheme.spacingMd),
            Expanded(
              child: TextFormField(
                controller: _teamNumberCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: "team #",
                  prefixIcon: Icon(Icons.groups_outlined),
                  border: OutlineInputBorder(),
                  errorMaxLines: 3,
                ),
                textInputAction: TextInputAction.done,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(5),
                ],
                validator: FormValidators.teamNumber,
                autovalidateMode: AutovalidateMode.onUserInteraction,
              ),
            ),
          ],
        ),

        const SizedBox(height: AppTheme.spacingLg),

        Text(
          "alliance",
          style: Theme.of(
            context,
          ).textTheme.labelLarge?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: AppTheme.spacingSm),

        SegmentedButton<String>(
          segments: const [
            ButtonSegment(
              value: 'Red',
              label: Text('red alliance'),
              icon: Icon(Icons.shield, color: AppTheme.allianceRed),
            ),
            ButtonSegment(
              value: 'Blue',
              label: Text('blue alliance'),
              icon: Icon(Icons.shield, color: AppTheme.allianceBlue),
            ),
          ],
          selected: {_alliance},
          onSelectionChanged: (val) {
            AppHaptics.selection();
            setState(() => _alliance = val.first);
          },
          showSelectedIcon: false,
          style: ButtonStyle(
            backgroundColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.selected)) {
                final color = _alliance == 'Red'
                    ? AppTheme.allianceRed
                    : AppTheme.allianceBlue;
                return color.withValues(alpha: 0.2);
              }
              return null;
            }),
            foregroundColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.selected)) {
                return _alliance == 'Red'
                    ? AppTheme.allianceRed
                    : AppTheme.allianceBlue;
              }
              return null;
            }),
            side: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.selected)) {
                final color = _alliance == 'Red'
                    ? AppTheme.allianceRed
                    : AppTheme.allianceBlue;
                return BorderSide(color: color, width: 2);
              }
              return null;
            }),
          ),
        ),
      ],
    );
  }

  static const _gap = SizedBox(height: AppTheme.spacingMd);

  /// The controls of one page. "Robot died" is in teleop, below the fields that
  /// have no group, because a scout needs those all the time.
  Widget _buildFields(GamePage page) {
    final titles = Theme.of(context).textTheme.titleMedium;
    final groups = _game.groupsOf(page);
    final diedAfter = groups.isNotEmpty && groups.first.$1 == null ? 1 : 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, (title, fields)) in groups.indexed) ...[
          if (page == GamePage.teleop && i == diedAfter) ...[
            _buildDied(),
            _gap,
          ],
          if (title != null) ...[
            Text(title, style: titles),
            const SizedBox(height: AppTheme.spacingSm),
          ],
          ..._buildGroup(fields),
          _gap,
        ],
        if (page == GamePage.teleop && groups.length <= diedAfter) _buildDied(),
        if (page == GamePage.endgame)
          TextFormField(
            controller: _commentsCtrl,
            maxLength: 500,
            decoration: const InputDecoration(
              labelText: "Comments",
              alignLabelWithHint: true,
              prefixIcon: Icon(Icons.comment_outlined),
              border: OutlineInputBorder(),
            ),
            maxLines: 3,
          ),
      ],
    );
  }

  /// Checkboxes that follow each other share a card.
  List<Widget> _buildGroup(List<GameField> fields) {
    final widgets = <Widget>[];
    var checkboxes = <Widget>[];
    void closeCard() {
      if (checkboxes.isEmpty) return;
      widgets.add(Card(child: Column(children: checkboxes)));
      checkboxes = [];
    }

    for (final field in fields) {
      if (field.type == FieldType.bool) {
        if (checkboxes.isNotEmpty) checkboxes.add(const Divider(height: 1));
        checkboxes.add(_buildCheckbox(field));
      } else {
        closeCard();
        widgets.add(_buildField(field));
      }
    }
    closeCard();
    return [
      for (final (i, widget) in widgets.indexed) ...[if (i > 0) _gap, widget],
    ];
  }

  void _set(GameField field, Object value) => setState(() {
    _values[field.key] = value;
    if (field.key == defenseRatingKey && value == 0) _defenseCause = null;
  });

  Widget _buildCheckbox(GameField field) => CheckboxListTile(
    title: Text(field.label),
    subtitle: field.help == null ? null : Text(field.help!),
    value: _values[field.key]! as bool,
    onChanged: (v) => _set(field, v!),
    controlAffinity: ListTileControlAffinity.leading,
  );

  Widget _buildField(GameField field) => switch (field.type) {
    FieldType.counter => _buildCounter(field),
    FieldType.select => _buildSelect(field),
    FieldType.rating => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildSlider(
          context,
          label: field.label,
          value: _values[field.key]! as num,
          onChanged: (v) => _set(field, v),
        ),
        if (field.key == defenseRatingKey && (_values[field.key]! as num) > 0)
          DefenseCauseSelector(
            cause: _defenseCause,
            onChanged: (v) => setState(() => _defenseCause = v),
          ),
      ],
    ),
    FieldType.bool => _buildCheckbox(field),
    // GameDefinition.isKnown keeps these out of the form.
    FieldType.unknown => const SizedBox.shrink(),
  };

  Widget _buildCounter(GameField field) {
    final step = field.steps
        ? int.tryParse(
                ref.watch(settingsProvider)[PrefKeys.fuelIncrement] ?? '1',
              ) ??
              1
        : 1;
    return CounterCard(
      label: field.label,
      helperText: field.help,
      value: _values[field.key]! as int,
      onChanged: (v) => _set(field, v),
      stepSize: step,
      showStepControl: field.steps,
      onStepChanged: field.steps
          ? (step) => ref
                .read(settingsProvider.notifier)
                .setFuelIncrement(step.toString())
          : null,
      accentColor: field.page == GamePage.auto
          ? Theme.of(context).colorScheme.tertiary
          : null,
    );
  }

  Widget _buildSelect(GameField field) {
    final value = _values[field.key]! as int;
    return DropdownButtonFormField<int>(
      initialValue: value,
      decoration: InputDecoration(
        labelText: field.label,
        helperText: field.help,
        border: const OutlineInputBorder(),
      ),
      items: [
        for (final option in field.options)
          DropdownMenuItem(value: option.value, child: Text(option.label)),
        // The dropdown throws if its value is not in the list.
        if (!field.options.any((option) => option.value == value))
          DropdownMenuItem(value: value, child: Text('$value')),
      ],
      onChanged: (v) => _set(field, v!),
    );
  }

  Widget _buildDied() {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      color: _died ? colorScheme.errorContainer.withValues(alpha: 0.5) : null,
      child: Column(
        children: [
          CheckboxListTile(
            title: Text(
              "Robot Died / Disabled",
              style: TextStyle(color: _died ? colorScheme.error : null),
            ),
            subtitle: const Text("Robot was inactive during match"),
            value: _died,
            onChanged: (v) => setState(() {
              _died = v!;
              if (!_died) {
                _diedAtSeconds = null;
                _diedReasonCtrl.clear();
              }
            }),
            controlAffinity: ListTileControlAffinity.leading,
          ),
          if (_died)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppTheme.spacingMd,
                0,
                AppTheme.spacingMd,
                AppTheme.spacingMd,
              ),
              child: RobotDiedTimeAndReason(
                diedAtSeconds: _diedAtSeconds,
                liveSecondsRemaining: _isEditing
                    ? null
                    : _timerController.secondsRemaining,
                timing: _game.timing,
                onDiedAtSecondsChanged: (s) =>
                    setState(() => _diedAtSeconds = s),
                reasonController: _diedReasonCtrl,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSlider(
    BuildContext context, {
    required String label,
    required num value,
    required Function(int) onChanged,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(AppTheme.spacingMd),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(label, style: theme.textTheme.titleSmall),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppTheme.spacingSm,
                    vertical: AppTheme.spacingXs,
                  ),
                  decoration: BoxDecoration(
                    color: colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(AppTheme.spacingSm),
                  ),
                  child: Text(
                    "$value/5",
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: colorScheme.onPrimaryContainer,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            Slider(
              value: value.toDouble().clamp(0, 5),
              min: 0,
              max: 5,
              divisions: 5,
              onChanged: (v) => onChanged(v.toInt()),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReview(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final allianceColor = AppTheme.allianceColor(_alliance);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Header card
        Card(
          color: allianceColor.withValues(alpha: 0.1),
          child: Padding(
            padding: const EdgeInsets.all(AppTheme.spacingMd),
            child: Column(
              children: [
                Text(
                  "Team $_teamNumber",
                  style: theme.textTheme.headlineMedium?.copyWith(
                    color: allianceColor,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  "Match $_matchNumber • $_alliance Alliance",
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),

        const SizedBox(height: AppTheme.spacingMd),

        // Data summary
        Card(
          child: Padding(
            padding: const EdgeInsets.all(AppTheme.spacingMd),
            child: Column(
              children: [
                for (final page in GamePage.values) ...[
                  if (page != GamePage.auto)
                    const Divider(height: AppTheme.spacingLg),
                  for (final field in _game.fields)
                    if (field.page == page) ...[
                      _ReviewRow(
                        label: field.label,
                        value: field.text(_values),
                      ),
                      if (field.key == defenseRatingKey &&
                          _defenseCause != null)
                        _ReviewRow(
                          label: "Defense Cause",
                          value: defenseCauseLabels[_defenseCause] ?? '',
                        ),
                    ],
                ],
                if (_died) ...[
                  const SizedBox(height: AppTheme.spacingSm),
                  Container(
                    padding: const EdgeInsets.all(AppTheme.spacingSm),
                    decoration: BoxDecoration(
                      color: colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(AppTheme.spacingSm),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.warning,
                          color: colorScheme.onErrorContainer,
                          size: 20,
                        ),
                        const SizedBox(width: AppTheme.spacingSm),
                        Text(
                          "Robot Died",
                          style: TextStyle(
                            color: colorScheme.onErrorContainer,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_diedAtSeconds != null)
                    _ReviewRow(
                      label: "Died At",
                      value: RobotDiedTimeAndReason.formatMmSs(_diedAtSeconds!),
                    ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _submit() async {
    // Again, because a teammate's report can arrive during the match.
    final canSave = await _confirmNumbers();
    if (!mounted) return;
    if (!canSave) {
      await _pageController.animateToPage(
        0,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
      return;
    }

    setState(() => _submitting = true);
    final gameData = _gameData;

    final existing = widget.existingMatch;
    final report = existing != null
        ? existing.copyWith(
            matchNumber: _matchNumber,
            teamNumber: _teamNumber,
            alliance: _alliance,
            scouterName: _scouterNameCtrl.text,
            // Merge onto the existing map rather than replacing it outright,
            // so any key this form version doesn't know about (a legacy
            // field from an older schema) survives an edit instead of being
            // silently dropped.
            gameData: {...existing.gameData, ...gameData},
            comments: _commentsCtrl.text,
            // An older build can have stored this report as FRC.
            programType: _game.program,
          )
        : MatchReport(
            id: reportIdFor(widget.eventId, _matchNumber, _teamNumber),
            matchId: matchIdFor(widget.eventId, _matchNumber),
            matchNumber: _matchNumber,
            teamNumber: _teamNumber,
            alliance: _alliance,
            scouterName: _scouterNameCtrl.text,
            gameData: gameData,
            comments: _commentsCtrl.text,
            createdAt: DateTime.now(),
            isSynced: false,
            // The repository copies these two into a new event.
            programType: _game.program,
            gameId: _game.id,
          );

    try {
      if (existing != null) {
        await repository.updateMatch(widget.eventId, report);
      } else {
        await createReplacingDuplicates(report);
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(existing != null ? "Match Updated!" : "Match Saved!"),
          ),
        );
        // `true` means "a save happened" — not "this was an edit". Both
        // branches above only reach this point after a successful write.
        Navigator.pop(context, true);
      }
    } on AppError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.message),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(ErrorMapper.toUserMessage(e)),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }
}

class _ReviewRow extends StatelessWidget {
  final String label;
  final String value;

  const _ReviewRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppTheme.spacingXs),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          Text(
            value,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
