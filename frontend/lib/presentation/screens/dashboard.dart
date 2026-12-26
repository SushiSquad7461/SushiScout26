import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/animations.dart';
import '../../core/errors/error_mapper.dart';
import '../../data/local/preferences.dart';
import '../../data/repositories/firestore_repository.dart';
import '../../data/repositories/providers.dart';
import '../../data/repositories/rejected_writes.dart';
import '../../data/models/match_report.dart';
import '../../data/models/event.dart';
import 'game_form.dart';
import 'match_details.dart';
import 'trash_screen.dart';
import '../theme/app_theme.dart';
import '../theme/team_brand.dart';
import '../widgets/connection_status.dart';
import '../widgets/color_bar.dart';
import '../widgets/brand_mascot.dart';
import 'settings_screen.dart';

import '../widgets/match_search_delegate.dart';
import '../widgets/undo_snack_bar.dart';

import '../../data/services/export_service.dart';
import '../providers/auth_provider.dart';
import '../providers/event_providers.dart';
import 'dart:async';

class DashboardScreen extends ConsumerStatefulWidget {
  const DashboardScreen({super.key});

  @override
  ConsumerState<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreen> {
  void _openSettings(BuildContext context) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const SettingsScreen()));
  }

  Future<void> _confirmAndSignOut(BuildContext context, WidgetRef ref) async {
    // On a shared tablet the next scout inherits the rejected-write banner and
    // can discard the only copy of these reports.
    final rejected = ref.read(rejectedWritesProvider).length;
    final (lost, them) = rejected == 1
        ? ('1 change was', 'it')
        : ('$rejected changes were', 'them');
    // Firestore keeps its offline write queue per user, so these reports do
    // not upload until this scout signs in on this device again. The count
    // covers the current event only (see connectionStatusProvider).
    final pending = ref.read(connectionStatusProvider).pendingCount;
    final (waiting, theyStay) = pending == 1
        ? ('1 report is', 'it stays')
        : ('$pending reports are', 'they stay');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        // '?' has no glyph in Sushi Sans and the dialog title
        // is the display face, so it would render as a gap.
        title: const Text('sign out'),
        // Both warnings at once can be taller than a small phone.
        scrollable: true,
        content: Text(
          [
            if (rejected > 0)
              '$lost not saved. If you sign out, the next scout on this device '
                  'can discard $them. Cancel and tap "Try again" first, or '
                  'tell your scouting lead.',
            if (pending > 0)
              '$waiting still waiting to upload. If you sign out now, '
                  '$theyStay on this device until you sign in here again. '
                  'Wait for the upload first, or sign back in on this device '
                  'later.',
            'You will need to sign in again to access your team data.',
          ].join('\n\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('sign out'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(authProvider.notifier).signOut();
    }
  }

  /// The loaded reports of the current event, for export and search. Tells the
  /// scout, and returns null, if the match list did not load.
  ///
  /// While a list loads, and after it failed, [matchesViewProvider] still holds
  /// the reports of the event before.
  List<MatchReport>? _currentMatches() {
    final view = ref.read(matchesViewProvider);
    final eventId = ref.read(currentEventIdProvider);
    final matches = [
      for (final match in view.value?.matches ?? const <MatchReport>[])
        if (match.eventId == eventId) match,
    ];
    if (matches.isNotEmpty || !(view.isLoading || view.hasError)) {
      return matches;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'The match list did not load. Pull down on the list to try again.',
        ),
      ),
    );
    return null;
  }

  void _showExportOptions(BuildContext context) {
    final matches = _currentMatches();
    if (matches == null) return;

    if (matches.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text("No matches to export.")));
      return;
    }

    showModalBottomSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.table_chart),
              title: const Text("export as csv"),
              onTap: () {
                Navigator.pop(context);
                _exportCsv(matches);
              },
            ),
            ListTile(
              leading: const Icon(Icons.grid_on),
              title: const Text("export as excel"),
              onTap: () {
                Navigator.pop(context);
                _exportExcel(matches);
              },
            ),
            ListTile(
              leading: const Icon(Icons.picture_as_pdf),
              title: const Text("export as pdf"),
              onTap: () {
                Navigator.pop(context);
                _exportPdf(matches);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _exportCsv(List<MatchReport> matches) async {
    // Built by ExportService rather than string-interpolated here: the old
    // inline version quoted `comments` without doubling embedded quotes (so a
    // comment could break out of its field and inject columns) and escaped no
    // formula triggers, letting a scout's comment run as a formula in whoever
    // opened the export.
    try {
      await ExportService.exportToCsv(matches, ref.read(gameCatalogProvider));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("CSV export failed: ${ErrorMapper.toUserMessage(e)}"),
          ),
        );
      }
    }
  }

  Future<void> _exportExcel(List<MatchReport> matches) async {
    try {
      await ExportService.exportToExcel(matches, ref.read(gameCatalogProvider));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "Excel export failed: ${ErrorMapper.toUserMessage(e)}",
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Future<void> _exportPdf(List<MatchReport> matches) async {
    try {
      await ExportService.exportToPdf(matches, ref.read(gameCatalogProvider));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("PDF export failed: ${ErrorMapper.toUserMessage(e)}"),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Future<void> _onRefresh() async {
    AppHaptics.medium();
    // Wait for the re-subscribed stream's first answer so the RefreshIndicator
    // spinner stays up until fresh data actually arrives, rather than
    // collapsing the instant invalidate() returns.
    ref.invalidate(matchesViewProvider);
    ref.read(matchesViewProvider); // subscribes, so the listener sees the rest
    // Not the provider's `future`: that waits about 40 s for Riverpod's retries
    // of a failed stream, and then throws.
    final answered = Completer<void>();
    final subscription = ref.listenManual(matchesViewProvider, (_, view) {
      final hasAnswer = view.hasError || !view.isLoading;
      if (hasAnswer && !answered.isCompleted) answered.complete();
    });
    // If a list that already failed fails in the same way, its state does not
    // change, and the listener does not run.
    await answered.future.timeout(const Duration(seconds: 5), onTimeout: () {});
    subscription.close();
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    // Keeps the published games loaded, also while the match list is empty.
    ref.watch(gameCatalogProvider);
    final eventCode = settings[PrefKeys.eventCode] ?? "Unknown Event";
    final brand = BrandScope.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final matchesAsync = ref.watch(matchesViewProvider);

    return Scaffold(
      body: Column(
        children: [
          const ConnectionStatusBar(),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _onRefresh,
              color: colorScheme.primary,
              backgroundColor: colorScheme.surface,
              displacement: 80,
              child: CustomScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  // Slim ink bar: mascot + wordmark, then only the two
                  // actions the design carries — the status circle and the
                  // menu. Search and export moved into the menu rather than
                  // being dropped.
                  SliverAppBar(
                    pinned: true,
                    backgroundColor: AppTheme.chrome(brand),
                    foregroundColor: AppTheme.onChrome(brand),
                    titleSpacing: 0,
                    leading: Center(
                      child: BrandMascot(
                        name: Mascots.nori,
                        size: 30,
                        color: AppTheme.onChrome(brand),
                      ),
                    ),
                    title: const Text("sushiscout"),
                    actions: [
                      // No status chip here: EventSyncRow below the band now
                      // carries the synced/pending count persistently, and the
                      // chip rendered nothing at all on the happy path.
                      // More options menu
                      PopupMenuButton<String>(
                        icon: const Icon(Icons.menu),
                        onSelected: (value) async {
                          switch (value) {
                            case 'search':
                              final matches = _currentMatches();
                              if (matches == null) return;
                              showSearch(
                                context: context,
                                delegate: MatchSearchDelegate(matches),
                              );
                              break;
                            case 'export':
                              _showExportOptions(context);
                              break;
                            case 'trash':
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => const TrashScreen(),
                                ),
                              );
                              break;
                            case 'settings':
                              _openSettings(context);
                              break;
                            case 'sign_out':
                              await _confirmAndSignOut(context, ref);
                              break;
                          }
                        },
                        itemBuilder: (context) => [
                          const PopupMenuItem(
                            value: 'search',
                            child: ListTile(
                              leading: Icon(Icons.search),
                              title: Text("search matches"),
                              contentPadding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                          const PopupMenuItem(
                            value: 'export',
                            child: ListTile(
                              leading: Icon(Icons.download_rounded),
                              title: Text("export"),
                              contentPadding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                          const PopupMenuDivider(),
                          const PopupMenuItem(
                            value: 'trash',
                            child: ListTile(
                              leading: Icon(Icons.auto_delete_outlined),
                              title: Text("trash"),
                              contentPadding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                          const PopupMenuItem(
                            value: 'settings',
                            child: ListTile(
                              leading: Icon(Icons.settings_outlined),
                              title: Text("settings"),
                              contentPadding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                          const PopupMenuDivider(),
                          const PopupMenuItem(
                            value: 'sign_out',
                            child: ListTile(
                              leading: Icon(Icons.logout),
                              title: Text("sign out"),
                              contentPadding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                        ],
                      ),
                    ],
                    // Band immediately under the ink bar; the event row sits
                    // BELOW it on paper, not above it on chrome.
                    bottom: PreferredSize(
                      preferredSize: const Size.fromHeight(
                        AppTheme.colorBarThickness,
                      ),
                      child: ColorBar(brand: brand),
                    ),
                  ),

                  SliverToBoxAdapter(
                    child: EventSyncRow(brand: brand, eventCode: eventCode),
                  ),

                  // Match list. Riverpod retries a failed stream for about
                  // 40 s. The state is then "loading" with an error inside,
                  // and `when` alone showed a spinner for all that time.
                  if (matchesAsync.hasError)
                    _buildLoadError(context, matchesAsync.error!)
                  else
                    matchesAsync.when(
                      data: (view) => _buildMatchList(context, view.matches),
                      loading: () => const SliverFillRemaining(
                        child: Center(child: CircularProgressIndicator()),
                      ),
                      error: (error, _) => _buildLoadError(context, error),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: BrandActionBar(
        brand: BrandScope.of(context),
        label: 'start scouting',
        onPressed: _startScouting,
      ),
    );
  }

  bool _openingForm = false;

  /// The event read can take 5 s. A second tap in that time opened a second,
  /// empty form over the one that the scout already filled in.
  Future<void> _startScouting() async {
    if (_openingForm) return;
    _openingForm = true;
    AppHaptics.medium();
    try {
      await _openForm();
    } finally {
      _openingForm = false;
    }
  }

  Future<void> _openForm() async {
    try {
      // Settings can close while a new event code is still being saved.
      await ref.read(eventCodeSaverProvider).pending;
      if (!mounted) return;
      final eventId = ref.read(currentEventIdProvider);
      final eventCode = ref.read(currentEventCodeProvider);
      final programType =
          ref.read(settingsProvider)[PrefKeys.programType] ?? "FRC";

      // This read only picks the form, so no failure of it may stop a
      // scout. Offline, Firestore throws when the event is not cached.
      Event? event;
      var readFailed = false;
      try {
        event = await ref
            .read(firestoreRepositoryProvider)
            .getEvent(eventId)
            .timeout(const Duration(seconds: 5));
      } catch (e) {
        debugPrint('Event read failed: $e');
        readFailed = true;
      }

      if (!mounted) return;

      // A slow team switch ended during the read. The report must belong to
      // the team that the dashboard shows now.
      if (ref.read(currentEventIdProvider) != eventId) return await _openForm();

      if (event == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              readFailed
                  ? "Couldn't load event $eventCode. Using the "
                        '$programType form. You can keep scouting.'
                  : "Event $eventCode isn't set up yet. The next match "
                        'you save sets it up as $programType.',
            ),
          ),
        );
        final dummyEvent = Event(
          id: eventId, // composite: events/matches
          name: eventCode,
          programType: programType,
          tbaKey: eventCode, // raw code: schedule/TBA
          startDate: DateTime.now(),
          teamId: ref.read(currentTeamIdProvider) ?? '',
          gameId: ref.read(gameCatalogProvider).current(programType).id,
        );

        _pushForm(dummyEvent);
        return;
      }

      // Firestore-wins: sync local preference to match event
      if (event.programType != programType) {
        ref.read(settingsProvider.notifier).setProgramType(event.programType);
      }

      _pushForm(event);
    } catch (e, stackTrace) {
      debugPrint('Scout Match error: $e\n$stackTrace');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "Failed to open scouting form. "
              "${ErrorMapper.toUserMessage(e)}",
            ),
          ),
        );
      }
    }
  }

  void _pushForm(Event event) {
    final game = ref.read(gameCatalogProvider).ofEvent(event);
    if (game == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'This device does not have the form of this event yet. Connect to '
            'the internet, then try again.',
          ),
        ),
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => GameForm(event: event, game: game),
      ),
    );
  }

  Widget _buildLoadError(BuildContext context, Object error) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return SliverFillRemaining(
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.error_outline, size: 64, color: colorScheme.error),
            const SizedBox(height: AppTheme.spacingMd),
            Text("Error loading matches", style: theme.textTheme.titleMedium),
            const SizedBox(height: AppTheme.spacingSm),
            Text(
              ErrorMapper.toUserMessage(error),
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMatchList(BuildContext context, List<MatchReport> matches) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final brand = BrandScope.of(context);

    if (matches.isEmpty) {
      return SliverFillRemaining(
        // Scroll instead of overflow when a banner takes part of the screen.
        hasScrollBody: false,
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              MascotPlate(
                brand: brand,
                name: Mascots.daimler,
                width: double.infinity,
                height: 260,
              ),
              // The 15° cut. An empty state is a splash-like page, which is
              // where the Initiative puts the motif — not on the match list
              // itself, which is a dense data surface.
              BrandSkewField(
                brand: brand,
                height: 56,
                background: colorScheme.surface,
              ),
              const SizedBox(height: AppTheme.spacingLg),
              Text(
                "no matches yet",
                style: theme.textTheme.titleLarge?.copyWith(
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: AppTheme.spacingSm),
              Text(
                "scout your first match and it lands here, synced to the team.",
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return SliverPadding(
      padding: const EdgeInsets.all(AppTheme.spacingMd),
      sliver: SliverList(
        delegate: SliverChildBuilderDelegate(
          (context, index) => TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.0, end: 1.0),
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut,
            child: Padding(
              padding: const EdgeInsets.only(bottom: AppTheme.spacingSm),
              child: _MatchCard(match: matches[index]),
            ),
            builder: (context, value, child) {
              return Opacity(
                opacity: value,
                child: Transform.translate(
                  offset: Offset(0, (1 - value) * 20),
                  child: child,
                ),
              );
            },
          ),
          childCount: matches.length,
        ),
      ),
    );
  }
}

/// Material 3 styled match card with alliance color strip and sync indicator
class _MatchCard extends ConsumerWidget {
  final MatchReport match;
  const _MatchCard({required this.match});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final brand = BrandScope.of(context);

    // Build summary from game data
    final summary = ref
        .watch(gameCatalogProvider)
        .ofReport(match)
        .summaryOf(match.gameData);

    final allianceColor = AppTheme.allianceColor(match.alliance);

    return Card(
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      // Carry the 2.5px rule explicitly — a bare RoundedRectangleBorder here
      // overrode the theme's side and left the card with no visible edge.
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.cardRadius),
        side: BorderSide(color: colorScheme.outline, width: AppTheme.ruleWidth),
      ),
      child: InkWell(
        onTap: () {
          AppHaptics.selection();
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (context) => MatchDetailsScreen(match: match),
            ),
          );
        },
        onLongPress: () {
          AppHaptics.medium();
          _showContextMenu(context, ref);
        },
        borderRadius: BorderRadius.circular(AppTheme.cardRadius),
        child: IntrinsicHeight(
          child: Row(
            children: [
              // Colored left border strip showing alliance color
              Container(width: 4, color: allianceColor),

              // Main card content
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(AppTheme.spacingMd),
                  child: Row(
                    children: [
                      // Match number badge
                      Container(
                        width: 48,
                        height: 48,
                        // An ink plate with paper digits in BOTH brightnesses.
                        // colorScheme.onSurface inverted this to a white slab
                        // on dark; the design keeps it black either way, so in
                        // dark it reads as a bare numeral on the card.
                        decoration: BoxDecoration(
                          color: AppTheme.chrome(brand),
                          borderRadius: BorderRadius.circular(
                            AppTheme.buttonRadius,
                          ),
                        ),
                        child: Center(
                          child: Text(
                            "${match.matchNumber}",
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: AppTheme.onChrome(brand),
                            ),
                          ),
                        ),
                      ),

                      const SizedBox(width: AppTheme.spacingMd),

                      // Match info
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            // Alliance is carried by the coloured left rail
                            // alone \u2014 the design has no separate chip here.
                            Text(
                              "q${match.matchNumber} \u2022 team ${match.teamNumber}",
                              style: theme.textTheme.titleMedium,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              summary,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (match.scouterName.isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(
                                "scouted by ${match.scouterName}",
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colorScheme.onSurfaceVariant
                                      .withValues(alpha: 0.7),
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ],
                        ),
                      ),

                      const SizedBox(width: AppTheme.spacingSm),

                      // Sync status square
                      SyncSquare(brand: brand, synced: match.isSynced),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showContextMenu(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    // The list can drop this card while the menu is open, for example when a
    // teammate trashes a report. `context` and `ref` then stop working, so take
    // what the menu items need now.
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final repo = ref.read(firestoreRepositoryProvider);
    final eventId = ref.read(currentEventIdProvider);

    showModalBottomSheet(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Header showing which match this menu is for
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppTheme.spacingMd,
                vertical: AppTheme.spacingSm,
              ),
              child: Row(
                children: [
                  Text(
                    "Q${match.matchNumber} \u2022 Team ${match.teamNumber}",
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: Icon(Icons.info_outline, color: colorScheme.primary),
              title: const Text("view details"),
              onTap: () {
                AppHaptics.selection();
                Navigator.pop(sheetContext);
                navigator.push(
                  MaterialPageRoute(
                    builder: (context) => MatchDetailsScreen(match: match),
                  ),
                );
              },
            ),
            ListTile(
              leading: Icon(Icons.delete_outline, color: colorScheme.error),
              title: Text(
                "Move to Trash",
                style: TextStyle(color: colorScheme.error),
              ),
              onTap: () {
                AppHaptics.heavy();
                Navigator.pop(sheetContext);
                _moveToTrash(repo, eventId, messenger, colorScheme.error);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _moveToTrash(
    FirestoreRepository repo,
    String eventId,
    ScaffoldMessengerState messenger,
    Color errorColor,
  ) async {
    if (eventId.isEmpty) return;

    try {
      await repo.trashMatch(eventId, match.id);

      if (messenger.mounted) {
        showUndoSnackBar(
          messenger,
          message: "Match moved to trash",
          undo: (onRejected) =>
              repo.restoreMatch(eventId, match.id, onRejected: onRejected),
        );
      }
    } catch (e) {
      if (messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              "Failed to trash match. ${ErrorMapper.toUserMessage(e)}",
            ),
            backgroundColor: errorColor,
          ),
        );
      }
    }
  }
}
