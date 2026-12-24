import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../data/models/event.dart';
import '../../data/models/match_report.dart';
import '../../data/repositories/providers.dart';
import '../factories/scouting_form_factory.dart';
import '../theme/app_theme.dart';
import '../theme/team_brand.dart';
import '../widgets/color_bar.dart';
import '../widgets/brand_mascot.dart';
import '../widgets/scouting_form_widget.dart' show RobotDiedTimeAndReason;

/// Material 3 styled match details screen with comprehensive data display.
class MatchDetailsScreen extends ConsumerStatefulWidget {
  final MatchReport match;

  const MatchDetailsScreen({super.key, required this.match});

  @override
  ConsumerState<MatchDetailsScreen> createState() => _MatchDetailsScreenState();
}

class _MatchDetailsScreenState extends ConsumerState<MatchDetailsScreen> {
  MatchReport get match => widget.match;

  bool _openingForm = false;

  /// Fetches the owning event (falling back to a dummy built from the match
  /// itself, mirroring dashboard.dart's "start scouting" fallback) and pushes
  /// the scouting wizard pre-loaded with this match. On a successful save,
  /// pops this screen too — it holds a frozen snapshot of `match`, so
  /// leaving it up would show stale data until the matches list catches up.
  ///
  /// The event read can take 5 s. A second tap in that time opened a second
  /// form over the first one. The guard belongs to this screen, so that a slow
  /// read for one report does not block the next report.
  Future<void> _openEditForm() async {
    if (_openingForm) return;
    _openingForm = true;
    try {
      await _readEventAndOpenForm();
    } finally {
      _openingForm = false;
    }
  }

  Future<void> _readEventAndOpenForm() async {
    // A pre-migration match can carry an empty eventId (see CLAUDE.md's
    // composite-id note). Both the event read below and updateMatch's own
    // read would target the invalid doc id `events/`, so fail loudly here
    // instead of opening a wizard that can never save.
    if (match.eventId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            "Can't edit this match — it's missing event data from before "
            "the app tracked events per match.",
          ),
        ),
      );
      return;
    }

    final repo = ref.read(firestoreRepositoryProvider);
    Event? event;
    try {
      event = await repo
          .getEvent(match.eventId)
          .timeout(const Duration(seconds: 5), onTimeout: () => null);
    } catch (_) {
      event = null;
    }
    if (event == null) {
      // Event.id is the composite `{teamId}_{eventCode}` doc id, but
      // name/tbaKey must be the raw code (tbaKey feeds TBA/schedule lookups
      // elsewhere) — shares Event.rawCodeFromComposite with the repository's
      // own auto-create path (see FirestoreRepository._getOrCreateEvent) so
      // the two can't drift out of sync.
      final rawCode = Event.rawCodeFromComposite(match.eventId, match.teamId);
      event = Event(
        id: match.eventId,
        name: rawCode,
        programType: match.programType,
        tbaKey: rawCode,
        startDate: match.createdAt,
        teamId: match.teamId,
      );
    }

    // This screen stays mounted while it slides away, so check the route too.
    if (!mounted || ModalRoute.isCurrentOf(context) == false) return;
    // A slow team switch can end while this screen is open. The server refuses
    // an edit that another team sends.
    final teamId = ref.read(firestoreRepositoryProvider).teamId;
    if (teamId != null && match.teamId.isNotEmpty && teamId != match.teamId) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'This report belongs to another team. Switch to that team to edit '
            'it.',
          ),
        ),
      );
      return;
    }
    final updated = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (context) =>
            ScoutingFormFactory.create(event!, existingMatch: match),
      ),
    );

    if (updated == true && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final brand = BrandScope.of(context);
    final allianceColor = AppTheme.allianceColor(match.alliance);

    // Program type: the top-level field first, then FTC gameData keys
    // (BIOBUZZ, or a legacy DECODE report).
    final isFtc = match.isFtc;

    return Scaffold(
      body: CustomScrollView(
        slivers: [
          // Large app bar with team info
          SliverAppBar.large(
            expandedHeight: 200,
            backgroundColor: AppTheme.chrome(brand),
            foregroundColor: AppTheme.onChrome(brand),
            actions: [
              IconButton(
                icon: const Icon(Icons.edit_outlined),
                tooltip: "edit match",
                onPressed: _openEditForm,
              ),
            ],
            flexibleSpace: FlexibleSpaceBar(
              title: Text(
                "team ${match.teamNumber}",
                // A bare TextStyle inherits no family — this was rendering in
                // the default face rather than Sushi Sans.
                style: AppTheme.display(
                  brand,
                  size: 24,
                  color: AppTheme.onChrome(brand),
                ),
              ),
              background: SafeArea(
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(AppTheme.spacingMd),
                        decoration: BoxDecoration(color: allianceColor),
                        child: Text(
                          "M${match.matchNumber}",
                          style: theme.textTheme.headlineLarge?.copyWith(
                            color: brand.paper,
                          ),
                        ),
                      ),
                      const SizedBox(height: AppTheme.spacingSm),
                      // Alliance pill. Paper fill with ink text, per the
                      // design — an alliance-coloured outline around
                      // alliance-coloured text was unreadable on the chrome.
                      // The M-badge above already carries the alliance colour.
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppTheme.spacingSm,
                          vertical: AppTheme.spacingXs,
                        ),
                        decoration: BoxDecoration(
                          color: brand.paper,
                          border: Border.all(
                            color: brand.ink,
                            width: AppTheme.ruleWidth,
                          ),
                        ),
                        child: Text(
                          "${match.alliance.toLowerCase()} alliance",
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: AppTheme.onFill(brand, brand.paper),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),

          // The brand band divides the alliance header from the report body,
          // as it does on every other screen.
          SliverToBoxAdapter(child: ColorBar(brand: brand)),

          // Scouter info and status chips
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppTheme.spacingMd,
                AppTheme.spacingMd,
                AppTheme.spacingMd,
                AppTheme.spacingSm,
              ),
              child: Row(
                children: [
                  // The mascot mark is the scout avatar in the design, not a
                  // generic person glyph.
                  BrandMascot(
                    name: Mascots.nori,
                    size: 20,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: AppTheme.spacingXs),
                  Text(
                    "scouted by ${match.scouterName}",
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const Spacer(),
                  // Program type chip — square and outlined from the chip
                  // theme; an accent tint on a surface is what the Initiative
                  // rules out, so no container fill here. No avatar: the
                  // design's FRC chip is the bare word in a box.
                  Chip(
                    label: Text(isFtc ? "FTC" : "FRC"),
                    padding: EdgeInsets.zero,
                    labelPadding: const EdgeInsets.symmetric(
                      horizontal: AppTheme.spacingSm,
                    ),
                  ),
                  const SizedBox(width: AppTheme.spacingXs),
                  // Synced chip: the arita fill IS the state in the design —
                  // a solid mint chip, not an outlined one carrying a square.
                  // Label colour is derived from the fill (not the chip
                  // theme's default onSurface) so "synced" doesn't render as
                  // white-on-mint in dark mode.
                  Chip(
                    backgroundColor: match.isSynced
                        ? brand.accentSuccess
                        : null,
                    label: Text(
                      match.isSynced ? "synced" : "local",
                      style: match.isSynced
                          ? AppTheme.label(
                              brand,
                              color: AppTheme.onFill(
                                brand,
                                brand.accentSuccess,
                              ),
                            )
                          : null,
                    ),
                    padding: EdgeInsets.zero,
                    labelPadding: const EdgeInsets.symmetric(
                      horizontal: AppTheme.spacingSm,
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Content sections
          SliverPadding(
            padding: const EdgeInsets.all(AppTheme.spacingMd),
            sliver: SliverList(
              delegate: SliverChildListDelegate([
                if (isFtc)
                  ..._buildFtcSections(context, allianceColor)
                else
                  ..._buildFrcSections(context, allianceColor),

                // Comments section
                if (match.comments.isNotEmpty) ...[
                  const SizedBox(height: AppTheme.spacingMd),
                  _SectionCard(
                    title: "comments",
                    accentColor: allianceColor,
                    children: [
                      Text(match.comments, style: theme.textTheme.bodyMedium),
                    ],
                  ),
                ],

                // Robot died warning
                if (match.robotDied) ...[
                  const SizedBox(height: AppTheme.spacingMd),
                  Card(
                    color: colorScheme.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppTheme.cardRadius),
                      side: BorderSide(
                        color: colorScheme.error,
                        width: AppTheme.ruleWidth,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(AppTheme.spacingMd),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.warning_rounded,
                                color: colorScheme.error,
                              ),
                              const SizedBox(width: AppTheme.spacingSm),
                              Expanded(
                                child: Text(
                                  "Robot Died / Disabled During Match",
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    color: colorScheme.error,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (match.diedAtSeconds case final seconds?)
                            _DataRow(
                              label: "Died At",
                              value: RobotDiedTimeAndReason.formatMmSs(seconds),
                            ),
                          if (match.diedReason.trim().isNotEmpty)
                            _DataRow(
                              label: "Reason",
                              value: match.diedReason.trim(),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],

                const SizedBox(height: AppTheme.spacingXxl),
              ]),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildFrcSections(BuildContext context, Color allianceColor) {
    return [
      _SectionCard(
        title: "autonomous",
        accentColor: allianceColor,
        children: [
          _DataRow(label: "Fuel Scored", value: "${match.autoFuel}"),
          _DataRow(label: "L1 Hang", value: match.autoTowerL1 ? "Yes" : "No"),
        ],
      ),
      const SizedBox(height: AppTheme.spacingMd),
      _SectionCard(
        title: "teleop",
        accentColor: allianceColor,
        children: [
          _DataRow(label: "Fuel Scored", value: "${match.teleopFuel}"),
          _DataRow(
            label: "Climb Level",
            value: "Level ${match.teleopTowerLevel}",
          ),
        ],
      ),
      const SizedBox(height: AppTheme.spacingMd),
      _SectionCard(
        title: "traversal",
        accentColor: allianceColor,
        children: [
          _DataRow(
            label: "Trench Traverse",
            value: match.trenchTraverse ? "Yes" : "No",
          ),
          _DataRow(
            label: "Bump Traverse",
            value: match.bumpTraverse ? "Yes" : "No",
          ),
        ],
      ),
      const SizedBox(height: AppTheme.spacingMd),
      _SectionCard(
        title: "shooting range",
        accentColor: allianceColor,
        children: [
          _DataRow(
            label: "Close Range",
            value: match.shootingRangeClose ? "Yes" : "No",
          ),
          _DataRow(
            label: "Mid Range",
            value: match.shootingRangeMid ? "Yes" : "No",
          ),
          _DataRow(
            label: "Far Range",
            value: match.shootingRangeFar ? "Yes" : "No",
          ),
        ],
      ),
      ..._buildPerformance(
        allianceColor,
        driverLabel: "Driver Skill",
        driverKey: 'driver_skill',
      ),
    ];
  }

  /// The ratings, in the order of the form. Both programs record the same
  /// ones, except for the driver. An older report can lack some: skip those,
  /// because an empty rating looks like a zero that a scout gave.
  List<Widget> _buildPerformance(
    Color allianceColor, {
    required String driverLabel,
    required String driverKey,
  }) {
    final data = match.gameData;
    // Same wording as the review page of the forms.
    final cause = switch (match.defenseCause) {
      'broke' => "Robot Broke",
      'strategic' => "Strategic",
      _ => null,
    };
    final rows = [
      for (final (label, key) in [
        ("Defense Rating", 'defense_rating'),
        (driverLabel, driverKey),
        ("Drivetrain Speed", 'drivetrain_speed'),
        ("Intake Speed", 'intake_speed'),
        ("Shooter Speed", 'shooter_speed'),
      ]) ...[
        if (data[key] case final num rating)
          _RatingRow(label: label, value: rating.toInt()),
        if (key == 'defense_rating' && cause != null)
          _DataRow(label: "Defense Cause", value: cause),
      ],
    ];
    if (rows.isEmpty) return const [];

    return [
      const SizedBox(height: AppTheme.spacingMd),
      _SectionCard(
        title: "performance",
        accentColor: allianceColor,
        children: rows,
      ),
    ];
  }

  List<Widget> _buildFtcSections(BuildContext context, Color allianceColor) {
    String yesNo(bool v) => v ? "Yes" : "No";

    return [
      _SectionCard(
        title: "autonomous",
        accentColor: allianceColor,
        children: [
          _DataRow(label: "Leave", value: yesNo(match.leave)),
          _DataRow(label: "Hive Tips", value: "${match.hiveTipsAuto}"),
        ],
      ),
      const SizedBox(height: AppTheme.spacingMd),
      _SectionCard(
        title: "teleop",
        accentColor: allianceColor,
        children: [
          _DataRow(label: "Hive Tips", value: "${match.hiveTipsTeleop}"),
        ],
      ),
      const SizedBox(height: AppTheme.spacingMd),
      _SectionCard(
        title: "capabilities",
        accentColor: allianceColor,
        children: [
          _DataRow(label: "Can Score Flowers", value: yesNo(match.flowerScore)),
          _DataRow(
            label: "Can Descore Flowers",
            value: yesNo(match.flowerDescore),
          ),
          _DataRow(label: "Pollen Shooter", value: yesNo(match.pollenShooter)),
          _DataRow(label: "Nectar Shooter", value: yesNo(match.nectarShooter)),
        ],
      ),
      const SizedBox(height: AppTheme.spacingMd),
      _SectionCard(
        title: "endgame",
        accentColor: allianceColor,
        children: [_DataRow(label: "Park", value: yesNo(match.park))],
      ),
      ..._buildPerformance(
        allianceColor,
        driverLabel: "Driver Quality",
        driverKey: 'driver_quality',
      ),
    ];
  }
}

/// Section card with title and alliance-coloured accent strip.
///
/// No heading icon: the design's section cards are a lowercase word over a
/// rule, nothing else.
class _SectionCard extends StatelessWidget {
  final String title;
  final Color accentColor;
  final List<Widget> children;

  const _SectionCard({
    required this.title,
    required this.accentColor,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Card(
      elevation: 0,
      // Square, per the Initiative's geometry — a 12dp radius here was
      // overriding the theme's square cardTheme.
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.cardRadius),
        side: BorderSide(color: colorScheme.outline, width: AppTheme.ruleWidth),
      ),
      clipBehavior: Clip.antiAlias,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Alliance-colored accent strip
            Container(width: 4, color: accentColor),
            // Card content
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(AppTheme.spacingMd),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: colorScheme.primary,
                      ),
                    ),
                    const Divider(height: AppTheme.spacingLg),
                    ...children,
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Data row for label/value pairs
class _DataRow extends StatelessWidget {
  final String label;
  final String value;

  const _DataRow({required this.label, required this.value});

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
          // The label/value distinction comes from colour — the label is
          // onSurfaceVariant, the value inherits onSurface — so no weight.
          const SizedBox(width: AppTheme.spacingMd),
          Flexible(
            child: Text(
              value,
              style: theme.textTheme.bodyMedium,
              textAlign: TextAlign.end,
            ),
          ),
        ],
      ),
    );
  }
}

/// Rating row with visual indicator
class _RatingRow extends StatelessWidget {
  final String label;
  final int value;

  const _RatingRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppTheme.spacingXs),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          Row(
            children: List.generate(5, (index) {
              final isFilled = index < value;
              return Padding(
                padding: const EdgeInsets.only(left: 2),
                child: SizedBox(
                  width: 14,
                  height: 14,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: isFilled
                          ? colorScheme.onSurface
                          : Colors.transparent,
                      border: isFilled
                          ? null
                          : Border.all(
                              color: colorScheme.outline,
                              width: AppTheme.ruleWidth,
                            ),
                    ),
                  ),
                ),
              );
            }),
          ),
        ],
      ),
    );
  }
}
