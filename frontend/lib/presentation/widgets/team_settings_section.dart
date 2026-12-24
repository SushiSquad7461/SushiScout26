import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/auth/auth_exceptions.dart';
import '../../data/models/team.dart';
import '../../data/repositories/rejected_writes.dart';
import '../../core/validation/form_validators.dart';
import '../providers/auth_provider.dart';
import '../theme/app_theme.dart';
import 'team_members_list.dart';

String _memberCount(Team team) =>
    team.memberCount == 1 ? '1 member' : '${team.memberCount} members';

/// "Team" section of the settings sheet: shows the active team + invite code,
/// lists all teams the user belongs to (tap to switch), and lets the user join
/// or create another team inline. Join/create keep their loading + error state
/// local so the surrounding modal is never torn down (see joinTeamInApp).
class TeamSettingsSection extends ConsumerStatefulWidget {
  const TeamSettingsSection({super.key});

  @override
  ConsumerState<TeamSettingsSection> createState() =>
      _TeamSettingsSectionState();
}

class _TeamSettingsSectionState extends ConsumerState<TeamSettingsSection> {
  final _joinCtrl = TextEditingController();
  final _createCtrl = TextEditingController();
  bool _joining = false;
  bool _creating = false;
  bool _regenerating = false;
  bool _closing = false; // a leave or a delete runs
  String? _error;

  @override
  void dispose() {
    _joinCtrl.dispose();
    _createCtrl.dispose();
    super.dispose();
  }

  Future<void> _switch(String teamId) async {
    setState(() => _error = null);
    try {
      await ref.read(authProvider.notifier).switchTeam(teamId);
    } catch (e) {
      if (mounted) setState(() => _error = userMessageFor(e));
    }
  }

  Future<void> _join() async {
    final code = _joinCtrl.text.trim();
    if (code.isEmpty) return;
    setState(() {
      _joining = true;
      _error = null;
    });
    try {
      await ref.read(authProvider.notifier).joinTeamInApp(code);
      if (!mounted) return;
      _joinCtrl.clear();
      ref.invalidate(userTeamsProvider);
    } catch (e) {
      if (mounted) setState(() => _error = userMessageFor(e));
    } finally {
      if (mounted) setState(() => _joining = false);
    }
  }

  Future<void> _create() async {
    final name = _createCtrl.text.trim();
    final validationError = FormValidators.teamName(name);
    if (validationError != null) {
      setState(() => _error = validationError);
      return;
    }
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      await ref.read(authProvider.notifier).createTeamInApp(name);
      if (!mounted) return;
      _createCtrl.clear();
      ref.invalidate(userTeamsProvider);
    } catch (e) {
      if (mounted) setState(() => _error = userMessageFor(e));
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _leave(Team team) async {
    final rejected = ref.read(rejectedWritesProvider).length;
    final lost = rejected == 1 ? '1 report was' : '$rejected reports were';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('leave ${team.name}?'),
        // Both paragraphs can be taller than a small phone.
        scrollable: true,
        content: Text(
          [
            if (rejected > 0)
              '$lost not saved. If you leave, you cannot save '
                  '${rejected == 1 ? 'it' : 'them'} any more. Cancel and tap '
                  '"Try again" on the dashboard first.',
            'The reports you uploaded stay with the team. To come back, you '
                'need the invite code.',
          ].join('\n\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('leave'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _closeTeam(
      team,
      () => ref.read(authProvider.notifier).leaveTeam(team.id),
    );
  }

  Future<void> _delete(Team team) async {
    final typed = await showDialog<String>(
      context: context,
      builder: (_) => _DeleteTeamDialog(name: team.name),
    );
    if (typed == null) return;
    await _closeTeam(
      team,
      () => ref
          .read(authProvider.notifier)
          .deleteTeam(team.id, typedNumber: typed),
    );
  }

  /// Runs a leave or a delete, and leaves this screen if no team is left.
  Future<void> _closeTeam(Team team, Future<void> Function() close) async {
    // As in _regenerate: the team can change while the dialog is open.
    if (!mounted || ref.read(currentTeamIdProvider) != team.id) return;

    setState(() {
      _closing = true;
      _error = null;
    });
    // Covers the app until the server answers. The scout could otherwise start
    // a report for the team that they are leaving, and the server refuses it.
    final navigator = Navigator.of(context);
    final progress = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _ProgressDialog(),
    );
    unawaited(navigator.push(progress));
    try {
      await close();
      if (!mounted) return;
      ref.invalidate(userTeamsProvider);
      if (ref.read(currentTeamIdProvider) == null) {
        // The team screen is now below the settings.
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    } catch (e) {
      if (mounted) setState(() => _error = userMessageFor(e));
    } finally {
      if (progress.isActive) navigator.removeRoute(progress);
      if (mounted) setState(() => _closing = false);
    }
  }

  Future<void> _regenerate(String teamId) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('regenerate invite code?'),
        content: const Text(
          'The current code stops working immediately. Anyone with the old '
          'code will no longer be able to join.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('regenerate'),
          ),
        ],
      ),
    );
    // A slow switch can end while the dialog is open. The admin then sees
    // another team, and the old code would stop working at once.
    if (confirmed != true || !mounted) return;
    if (ref.read(currentTeamIdProvider) != teamId) return;

    final userId = ref.read(authProvider).userId;
    if (userId == null) return;
    setState(() {
      _regenerating = true;
      _error = null;
    });
    try {
      await ref
          .read(teamRepositoryProvider)
          .regenerateInviteCode(teamId: teamId, requestingUserId: userId);
      if (!mounted) return;
      ref.invalidate(userTeamsProvider);
    } catch (e) {
      if (mounted && ref.read(currentTeamIdProvider) == teamId) {
        setState(() => _error = userMessageFor(e));
      }
    } finally {
      // After a team switch, _regenerating belongs to the new team.
      if (mounted && ref.read(currentTeamIdProvider) == teamId) {
        setState(() => _regenerating = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final teamsAsync = ref.watch(userTeamsProvider);
    final currentTeamId = ref.watch(currentTeamIdProvider);
    final isAdmin = ref.watch(isTeamAdminProvider);
    final userId = ref.watch(currentUserIdProvider);

    // The error and the busy button belong to the previous team.
    ref.listen<String?>(currentTeamIdProvider, (previous, next) {
      if (previous == next) return;
      setState(() {
        _error = null;
        _regenerating = false;
      });
    });

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'team',
          style: theme.textTheme.titleSmall?.copyWith(
            color: colorScheme.primary,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: AppTheme.spacingSm),
        teamsAsync.when(
          loading: () => const Padding(
            padding: EdgeInsets.all(AppTheme.spacingMd),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (e, _) => Text(
            "Couldn't load your teams",
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.error,
            ),
          ),
          data: (teams) => _buildBody(
            context,
            teams,
            currentTeamId,
            userId,
            isAdmin,
            theme,
            colorScheme,
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: AppTheme.spacingSm),
          Text(
            _error!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.error,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildBody(
    BuildContext context,
    List<Team> teams,
    String? currentTeamId,
    String? userId,
    bool isAdmin,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    Team? current;
    for (final t in teams) {
      if (t.id == currentTeamId) current = t;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Current team + invite code.
        if (current != null) ...[
          Text(current.name, style: theme.textTheme.titleMedium),
          Text(
            '${current.ownerId == userId
                ? 'Owner'
                : isAdmin
                ? 'Admin'
                : 'Member'} · ${_memberCount(current)}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: AppTheme.spacingXs),
          // Regenerate belongs beside the code it acts on, right-aligned.
          // A Row with a Spacer overflowed by ~157px at phone width, so this
          // is a Wrap: same line when it fits, reflowed when it doesn't.
          // Full width so spaceBetween can actually push regenerate to the
          // trailing edge — a bare Wrap in a Column sizes to its content.
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: AppTheme.spacingXs,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('invite code: ', style: theme.textTheme.bodyMedium),
                    SelectableText(
                      current.inviteCode,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: colorScheme.primary,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Copy invite code',
                      icon: const Icon(Icons.copy, size: 18),
                      onPressed: () {
                        Clipboard.setData(
                          ClipboardData(text: current!.inviteCode),
                        );
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('invite code copied')),
                        );
                      },
                    ),
                  ],
                ),
                if (isAdmin)
                  TextButton(
                    onPressed: _regenerating
                        ? null
                        : () => _regenerate(current!.id),
                    child: Text(_regenerating ? 'regenerating…' : 'regenerate'),
                  ),
              ],
            ),
          ),
          // Collapsed by default: a full team is a long list, and the tile
          // loads the names only when the admin opens it.
          if (isAdmin)
            ExpansionTile(
              key: ValueKey('members-${current.id}'),
              tilePadding: EdgeInsets.zero,
              title: const Text('manage members'),
              children: [
                TeamMembersList(teamId: current.id, ownerId: current.ownerId),
              ],
            ),
          // The server refuses the owner, so that a team always has one.
          if (current.ownerId == userId) ...[
            Text(
              'You own this team. To leave it, transfer it to another member '
              'first.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            TextButton(
              onPressed: _closing ? null : () => _delete(current!),
              style: TextButton.styleFrom(foregroundColor: colorScheme.error),
              child: Text(_closing ? 'deleting…' : 'delete team'),
            ),
          ] else
            TextButton(
              onPressed: _closing ? null : () => _leave(current!),
              style: TextButton.styleFrom(foregroundColor: colorScheme.error),
              child: Text(_closing ? 'leaving…' : 'leave team'),
            ),
          const SizedBox(height: AppTheme.spacingMd),
        ],

        // Team list.
        Text(
          'your teams',
          style: theme.textTheme.labelLarge?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppTheme.spacingXs),
        ...teams.map((t) {
          final active = t.id == currentTeamId;
          // `onTap: null` already makes the active row inert. `enabled: false`
          // on top of that greyed it out, so the SELECTED team was the one
          // that looked unavailable — exactly backwards.
          return ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              active ? Icons.check_box : Icons.check_box_outline_blank,
            ),
            title: Text(t.name),
            subtitle: Text(_memberCount(t)),
            onTap: active ? null : () => _switch(t.id),
          );
        }),

        const SizedBox(height: AppTheme.spacingMd),

        // Add a team (join / create).
        Text(
          'add a team',
          style: theme.textTheme.labelLarge?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppTheme.spacingXs),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _joinCtrl,
                textCapitalization: TextCapitalization.characters,
                inputFormatters: [
                  FilteringTextInputFormatter.deny(RegExp(r'\s')),
                ],
                decoration: const InputDecoration(
                  labelText: 'invite code',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: AppTheme.spacingSm),
            FilledButton(
              onPressed: _joining || _closing ? null : _join,
              child: _joining
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('join'),
            ),
          ],
        ),
        const SizedBox(height: AppTheme.spacingSm),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _createCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'new team number',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: AppTheme.spacingSm),
            OutlinedButton(
              onPressed: _creating || _closing ? null : _create,
              child: _creating
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('create'),
            ),
          ],
        ),
      ],
    );
  }
}

/// Has no button, and the back button does nothing: the server is at work.
class _ProgressDialog extends StatefulWidget {
  const _ProgressDialog();

  @override
  State<_ProgressDialog> createState() => _ProgressDialogState();
}

class _ProgressDialogState extends State<_ProgressDialog> {
  bool _slow = false;
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    // On a captive portal, the answer can take minutes.
    _timer = Timer(
      const Duration(seconds: 30),
      () => setState(() => _slow = true),
    );
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: AppTheme.spacingMd),
            Expanded(
              child: Text(
                _slow
                    ? 'The network is slow. You can close the app, and look '
                          'again later.'
                    : 'This can take a moment…',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Closes with the typed number, or with null on cancel.
class _DeleteTeamDialog extends StatefulWidget {
  final String name;

  const _DeleteTeamDialog({required this.name});

  @override
  State<_DeleteTeamDialog> createState() => _DeleteTeamDialogState();
}

class _DeleteTeamDialogState extends State<_DeleteTeamDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  bool get _matches =>
      widget.name.trim().isNotEmpty && _ctrl.text.trim() == widget.name.trim();

  void _confirm() => Navigator.pop(context, widget.name);

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text('delete ${widget.name}?'),
      // With the keyboard open, a small phone has little room.
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'This deletes the team and all its reports and events, for every '
            'member. You cannot undo it. Rows that are already in your Google '
            'Sheet stay there.',
          ),
          const SizedBox(height: AppTheme.spacingMd),
          Text('Type ${widget.name} to confirm.'),
          const SizedBox(height: AppTheme.spacingSm),
          TextField(
            controller: _ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'team number'),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) {
              if (_matches) _confirm();
            },
            // The keyboard stays open if the number is wrong.
            onEditingComplete: () {},
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('cancel'),
        ),
        FilledButton(
          onPressed: _matches ? _confirm : null,
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          child: const Text('delete forever'),
        ),
      ],
    );
  }
}
