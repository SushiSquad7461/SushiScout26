import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/errors/error_mapper.dart';
import '../../core/validation/form_validators.dart';
import '../../data/local/preferences.dart';
import '../providers/auth_provider.dart';
import '../providers/event_providers.dart';
import '../theme/app_theme.dart';
import '../theme/team_brand.dart';
import '../widgets/color_bar.dart';
import '../widgets/team_settings_section.dart';

/// Settings — the same screen's worth of content that used to live in
/// `SettingsSheet`, now pushed as a route.
///
/// Section order is unchanged: Profile (name, event code, program type),
/// Appearance (theme mode, then the brand picker where the colour-seed chips
/// were), Team, Sheets export behind `isTeamAdminProvider`, Done.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  final _scouterNameCtrl = TextEditingController();
  final _eventCodeCtrl = TextEditingController();
  final _eventCodeFocus = FocusNode();
  final _sheetCtrl = TextEditingController();

  /// Read once, because `dispose` cannot use `ref`.
  late final EventCodeSaver _eventCodeSaver;

  /// The event code text that is already dealt with.
  late String _handledEventCode;

  String? _sheetId;
  String? _sheetError;
  bool _saving = false;
  bool _backfilling = false;
  bool _sheetLoadFailed = false;

  /// Counts the saved sheets. A load that began before a save has old data.
  int _sheetSaves = 0;

  /// The team that the sheet state above belongs to. The Team section on
  /// this same screen can switch the active team, so every async result
  /// checks this id before it writes state. Without the check, a late
  /// result for the old team shows that team's sheet to the new team. An
  /// admin could then save it and attach the old team's spreadsheet.
  String? _sheetTeamId;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    _scouterNameCtrl.text = settings[PrefKeys.scouterName] ?? '';
    _eventCodeCtrl.text = settings[PrefKeys.eventCode] ?? '';
    _handledEventCode = _eventCodeCtrl.text;
    _eventCodeSaver = ref.read(eventCodeSaverProvider);
    _eventCodeFocus.addListener(() {
      if (!_eventCodeFocus.hasFocus) _saveEventCode();
    });
    _loadTeamSheet();
  }

  /// Saves the event code once the scout has finished typing it: on submit, on
  /// a tap elsewhere, and on every way out of this screen. A save on each
  /// keystroke would open a new event for "2026", "2026c" and so on.
  Future<void> _saveEventCode() async {
    final typed = _eventCodeCtrl.text;
    if (typed == _handledEventCode) return;
    _handledEventCode = typed;
    if (FormValidators.eventCode(typed) != null) return;

    await _eventCodeSaver.save(typed);
    // Show the spelling that was stored, unless the scout types again.
    if (!mounted || _eventCodeFocus.hasFocus || _eventCodeCtrl.text != typed) {
      return;
    }
    _handledEventCode = ref.read(currentEventCodeProvider);
    _eventCodeCtrl.text = _handledEventCode;
  }

  void _onLeave() {
    _saveEventCode();
    final typed = _eventCodeCtrl.text;
    final stored = ref.read(currentEventCodeProvider);
    if (typed == stored || FormValidators.eventCode(typed) == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Event code not changed. Still on $stored.')),
    );
  }

  /// Drops every piece of sheet state that belongs to the previous team, then
  /// loads the new team's sheet.
  void _onActiveTeamChanged() {
    setState(() {
      _sheetId = null;
      _sheetError = null;
      _sheetLoadFailed = false;
      _saving = false;
      _backfilling = false;
      _sheetCtrl.clear();
    });
    _loadTeamSheet();
  }

  void _loadTeamSheet() {
    final String teamId;
    try {
      final id = ref.read(currentTeamIdProvider);
      _sheetTeamId = id;
      if (id == null) return;
      teamId = id;
    } catch (_) {
      // Auth/team providers may not be ready yet (e.g. no signed-in user) —
      // leave the export section in its "not configured" state.
      _sheetTeamId = null;
      return;
    }

    final saves = _sheetSaves;
    bool outdated() =>
        !mounted || _sheetTeamId != teamId || _sheetSaves != saves;

    ref
        .read(teamRepositoryProvider)
        .getTeamSettings(teamId)
        .then((settings) {
          if (outdated()) return;
          setState(() {
            _sheetId = settings?.googleSheetId;
            // The admin can type before the load ends. Keep that text.
            if (_sheetCtrl.text.isEmpty) _sheetCtrl.text = _sheetId ?? '';
          });
        })
        .catchError((Object _) {
          // A genuine load failure (permission-denied, network) must not look
          // like "not configured" — that would tell an admin whose sheet IS
          // connected that exports are off.
          if (outdated()) return;
          setState(() => _sheetLoadFailed = true);
        });
  }

  Future<void> _saveSheet() async {
    final teamId = ref.read(currentTeamIdProvider);
    if (teamId == null) return;

    setState(() {
      _saving = true;
      _sheetError = null;
    });

    try {
      final stored = await ref
          .read(teamRepositoryProvider)
          .setTeamSheet(teamId: teamId, sheetId: _sheetCtrl.text);
      if (!mounted || _sheetTeamId != teamId) return;
      setState(() {
        _sheetSaves++;
        _sheetId = stored;
        _sheetLoadFailed = false;
      });
    } catch (e) {
      // The callable's failed-precondition message names the service
      // account to share the sheet with — surface it verbatim, without the
      // technical "[firebase_functions/<code>]" prefix FirebaseFunctionsException
      // adds to toString().
      if (!mounted || _sheetTeamId != teamId) return;
      final message = e is FirebaseFunctionsException
          ? (e.message ?? e.toString())
          : e.toString();
      setState(() => _sheetError = message);
    } finally {
      // After a team switch, _saving belongs to the new team's save, if any.
      if (mounted && _sheetTeamId == teamId) setState(() => _saving = false);
    }
  }

  Future<void> _backfillEvent() async {
    final teamId = _sheetTeamId;
    // Captured now, because a backfill can outlast this screen.
    final messenger = ScaffoldMessenger.of(context);

    setState(() => _backfilling = true);
    // The tap on this button can also be what saves a new event code.
    await _eventCodeSaver.pending;
    if (!mounted || _sheetTeamId != teamId) return;
    // The backfill itself stays on the old team's event, because eventId is
    // captured here. Only its on-screen result is dropped after a switch.
    final eventId = ref.read(currentEventIdProvider);
    try {
      final result = await ref
          .read(teamRepositoryProvider)
          .backfillEventToSheets(eventId: eventId);
      if (!messenger.mounted || _sheetTeamId != teamId) return;
      messenger.showSnackBar(SnackBar(content: Text(_backfillSummary(result))));
    } catch (e) {
      if (!messenger.mounted || _sheetTeamId != teamId) return;
      messenger.showSnackBar(SnackBar(content: Text(_backfillError(e))));
    } finally {
      if (mounted && _sheetTeamId == teamId) {
        setState(() => _backfilling = false);
      }
    }
  }

  static String _backfillSummary(Map<String, dynamic> result) {
    // `num`, because the web build can hand a JSON number over as a double.
    final synced = (result['syncedCount'] as num?)?.toInt() ?? 0;
    final failed = (result['failedCount'] as num?)?.toInt() ?? 0;
    final total = synced + failed;
    if (total == 0) return 'This event has no matches to export.';
    final noun = total == 1 ? 'match' : 'matches';
    if (failed == 0) return 'Backfill complete. Exported $synced $noun.';
    return 'Exported $synced of $total $noun. '
        '$failed ${failed == 1 ? 'was' : 'were'} not exported. Try again.';
  }

  static String _backfillError(Object error) {
    if (error is FirebaseFunctionsException) {
      // The server can still be exporting, so do not suggest a second run yet.
      if (error.code == 'deadline-exceeded') {
        return 'Backfill took too long. Check the sheet in a few minutes, '
            'then try again.';
      }
      // With no server message, the SDK sends the bare code ("INTERNAL").
      final message = error.message ?? '';
      if (error.code != 'unavailable' && message != message.toUpperCase()) {
        return 'Backfill failed: '
            '${message.replaceFirst('Backfill failed: ', '')}';
      }
    }
    return 'Backfill failed: ${ErrorMapper.toUserMessage(error)}';
  }

  @override
  void dispose() {
    // The last resort: a route can be removed without a pop.
    _saveEventCode();
    _scouterNameCtrl.dispose();
    _eventCodeCtrl.dispose();
    _eventCodeFocus.dispose();
    _sheetCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final brand = BrandScope.of(context);

    // The Team section below can switch the active team while this screen
    // stays open. initState loads the sheet only once, so reload it here.
    // On a provider error, still drop the old team's state. _loadTeamSheet
    // then leaves the section "not configured", as initState does.
    ref.listen<String?>(currentTeamIdProvider, (previous, next) {
      if (previous != next) _onActiveTeamChanged();
    }, onError: (_, _) => _onActiveTeamChanged());

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _onLeave();
      },
      child: Scaffold(
        appBar: BrandAppBar(
          brand: brand,
          title: 'settings',
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.pop(context),
            tooltip: 'Back',
          ),
        ),
        bottomNavigationBar: BrandActionBar(
          brand: brand,
          label: 'done',
          onPressed: () => Navigator.pop(context),
        ),
        body: SingleChildScrollView(
          padding: EdgeInsets.only(
            left: AppTheme.spacingLg,
            right: AppTheme.spacingLg,
            top: AppTheme.spacingLg,
            bottom:
                MediaQuery.of(context).viewInsets.bottom + AppTheme.spacingLg,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Profile section
              BrandSectionLabel(brand: brand, text: "profile"),
              const SizedBox(height: AppTheme.spacingMd),

              TextField(
                controller: _scouterNameCtrl,
                decoration: const InputDecoration(labelText: "your name"),
                onChanged: (val) =>
                    ref.read(settingsProvider.notifier).setScouterName(val),
              ),

              const SizedBox(height: AppTheme.spacingMd),

              TextFormField(
                controller: _eventCodeCtrl,
                focusNode: _eventCodeFocus,
                // Mobile keeps the focus on an outside tap by default.
                onTapOutside: (_) => _eventCodeFocus.unfocus(),
                autocorrect: false,
                autovalidateMode: AutovalidateMode.onUserInteraction,
                validator: FormValidators.eventCode,
                decoration: const InputDecoration(
                  labelText: "event code",
                  helperText: "e.g., 2026casj",
                ),
              ),

              const SizedBox(height: AppTheme.spacingMd),

              _buildProgramTypeSelector(context),

              const SizedBox(height: AppTheme.spacingLg),

              // Appearance section
              BrandSectionLabel(brand: brand, text: "appearance"),
              const SizedBox(height: AppTheme.spacingMd),

              _buildThemeSelector(context),

              const SizedBox(height: AppTheme.spacingMd),

              Text(
                "team brand",
                style: AppTheme.label(
                  brand,
                  size: 14,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppTheme.spacingSm),
              _buildBrandSelector(context),

              const SizedBox(height: AppTheme.spacingXl),

              // Team section (current team, invite code, switch/join/create).
              const TeamSettingsSection(),

              if (ref.watch(isTeamAdminProvider)) ...[
                const SizedBox(height: AppTheme.spacingXl),
                BrandSectionLabel(brand: brand, text: "sheets export"),
                const SizedBox(height: AppTheme.spacingSm),
                Row(
                  children: [
                    if (!_sheetLoadFailed &&
                        _sheetId != null &&
                        _sheetId!.isNotEmpty) ...[
                      SyncSquare(brand: brand, synced: true),
                      const SizedBox(width: AppTheme.spacingSm),
                    ],
                    Expanded(
                      child: Text(
                        _sheetLoadFailed
                            ? "Couldn't check export status"
                            : (_sheetId == null || _sheetId!.isEmpty)
                            ? "Not configured — matches aren't being exported."
                            : "Connected",
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
                if (!_sheetLoadFailed &&
                    _sheetId != null &&
                    _sheetId!.isNotEmpty) ...[
                  const SizedBox(height: AppTheme.spacingXs),
                  // Selectable so an admin can copy the link straight to a
                  // new tab — this is the only place that spreadsheet id is
                  // surfaced in the UI.
                  SelectableText(
                    'https://docs.google.com/spreadsheets/d/${_sheetId!}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: brand.accentHighlight,
                    ),
                  ),
                ],
                const SizedBox(height: AppTheme.spacingSm),
                TextField(
                  controller: _sheetCtrl,
                  decoration: const InputDecoration(
                    labelText: "google sheet link or id",
                  ),
                ),
                // Rendered outside the field's InputDecoration on purpose:
                // InputDecorator's errorText ellipsizes past a couple of
                // lines by default, but this message's entire point is the
                // ~110-char service-account address the admin must copy —
                // truncating it defeats the message. SelectableText here
                // also lets them copy it directly instead of retyping.
                if (_sheetError != null) ...[
                  const SizedBox(height: AppTheme.spacingXs),
                  SelectableText(
                    _sheetError!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: AppTheme.spacingSm),
                // Wrap, not Row: "Save" + "Backfill this event" side by side
                // overflowed a phone width by ~139px, which is what made this
                // section render garbled. They now reflow onto a second line.
                Wrap(
                  spacing: AppTheme.spacingSm,
                  runSpacing: AppTheme.spacingSm,
                  children: [
                    FilledButton(
                      onPressed: _saving ? null : _saveSheet,
                      child: Text(_saving ? "saving…" : "save"),
                    ),
                    OutlinedButton(
                      onPressed:
                          (_sheetId == null ||
                              _sheetId!.isEmpty ||
                              _backfilling)
                          ? null
                          : _backfillEvent,
                      child: Text(
                        _backfilling ? "backfilling…" : "backfill this event",
                      ),
                    ),
                  ],
                ),
              ],

              const SizedBox(height: AppTheme.spacingLg),
            ],
          ),
        ),
      ),
    );
  }

  /// Program type: editable only while the event document doesn't exist yet.
  ///
  /// `dashboard.dart` lets the event document win over this preference, so an
  /// always-editable control lies to the scout — pick FTC against an FRC event
  /// and it reverts on the next Scout Match tap, with no feedback. That is the
  /// actual bug behind "FTC support doesn't work".
  ///
  /// While no document exists, the choice is real: the first saved match creates
  /// the event from this value (`FirestoreRepository._getOrCreateEvent`, which
  /// takes the match's `programType` as its fallback). Once the document exists,
  /// this becomes a read-only statement of what the event *is*.
  Widget _buildProgramTypeSelector(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final brand = BrandScope.of(context);

    final scoutValue =
        ref.watch(settingsProvider)[PrefKeys.programType] ?? 'FRC';
    final eventCode = ref.watch(currentEventCodeProvider);

    // valueOrNull, not `.when`: a spinner here would flash on every open, and
    // "still loading" and "no document" want the same treatment — editable.
    final event = ref.watch(currentEventProvider).asData?.value;
    final locked = event != null;
    final value = event?.programType ?? scoutValue;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          "program type",
          style: AppTheme.label(
            brand,
            size: 14,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppTheme.spacingSm),

        if (locked)
          // A solid block, per the brand's geometry — this is a value, not a
          // control, and it should not look tappable.
          Row(
            children: [
              ColoredBox(
                color: colorScheme.onSurface,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppTheme.spacingMd,
                    vertical: AppTheme.spacingSm + 2,
                  ),
                  child: Text(
                    value,
                    style: AppTheme.display(
                      brand,
                      size: 17,
                      letterSpacing: 0.1,
                      color: colorScheme.surface,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: AppTheme.spacingSm),
              Expanded(
                child: Text(
                  'set by event $eventCode',
                  style: AppTheme.helper(
                    brand,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          )
        else
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'FRC', label: Text('FRC')),
              ButtonSegment(value: 'FTC', label: Text('FTC')),
            ],
            selected: {value},
            onSelectionChanged: (selection) {
              ref
                  .read(settingsProvider.notifier)
                  .setProgramType(selection.first);
            },
          ),

        const SizedBox(height: AppTheme.spacingXs),
        Text(
          locked
              ? 'An event is one program. To scout the other, enter a new event code above.'
              : "No matches yet for $eventCode — the first one you save creates it as $value.",
          style: AppTheme.helper(brand, color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _buildThemeSelector(BuildContext context) {
    final currentTheme =
        ref.watch(settingsProvider)[PrefKeys.themeMode] ?? 'system';

    return SegmentedButton<String>(
      // The design's selected segment is a plain ink fill; Material's default
      // check glyph is not in it.
      showSelectedIcon: false,
      segments: const [
        ButtonSegment(value: 'system', label: Text('auto')),
        ButtonSegment(value: 'light', label: Text('light')),
        ButtonSegment(value: 'dark', label: Text('dark')),
      ],
      selected: {currentTheme},
      onSelectionChanged: (selection) {
        ref.read(settingsProvider.notifier).setThemeMode(selection.first);
      },
    );
  }

  /// Replaces `_buildColorSelector`. Same preference key (`PrefKeys.colorSeed`)
  /// and the same `setColorSeed` call — the values are brand ids now rather
  /// than colour names, and `TeamBrands.byId` falls back to Sushi Squad for any
  /// legacy value already on a scout's device ('salmon', 'blue', …).
  Widget _buildBrandSelector(BuildContext context) {
    final currentId =
        ref.watch(settingsProvider)[PrefKeys.colorSeed] ??
        TeamBrands.fallback.id;

    // IntrinsicHeight is required, not decorative: CrossAxisAlignment.stretch
    // inside a SingleChildScrollView forces an infinite height, which threw
    // during layout and left every widget after this Row unlaid-out — they
    // then painted stacked at the top of the screen. IntrinsicHeight bounds
    // the row to its tallest child so the tiles can still stretch to match.
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Gap between tiles rather than after each, so the row leaves no
          // trailing space now that the placeholder is gone.
          for (var i = 0; i < TeamBrands.all.length; i++) ...[
            if (i > 0) const SizedBox(width: AppTheme.spacingSm),
            Expanded(
              child: _BrandTile(
                brand: TeamBrands.all[i],
                selected: TeamBrands.byId(currentId).id == TeamBrands.all[i].id,
                onTap: () => ref
                    .read(settingsProvider.notifier)
                    .setColorSeed(TeamBrands.all[i].id),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// One selectable team identity: its colour bar, its name, and whether it's
/// active. Replaces `_ColorSeedChip`.
class _BrandTile extends StatelessWidget {
  final TeamBrand brand;
  final bool selected;
  final VoidCallback onTap;

  const _BrandTile({
    required this.brand,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(AppTheme.spacingSm + 3),
        decoration: BoxDecoration(
          border: Border.all(
            color: selected ? cs.onSurface : cs.outlineVariant,
            width: selected ? 3 : AppTheme.ruleWidth,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            ColorBar(brand: brand, thickness: 8),
            const SizedBox(height: AppTheme.spacingSm),
            Text(
              brand.name,
              style: AppTheme.display(
                brand,
                size: 15,
                letterSpacing: 0.04,
                height: 1.1,
                color: cs.onSurface,
              ),
            ),
            if (selected) ...[
              const SizedBox(height: AppTheme.spacingSm),
              ColoredBox(
                color: cs.onSurface,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppTheme.spacingSm,
                    vertical: AppTheme.spacingXs,
                  ),
                  child: Text(
                    'active',
                    style: AppTheme.label(brand, size: 12, color: cs.surface),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
