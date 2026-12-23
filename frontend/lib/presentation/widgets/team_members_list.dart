import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/auth/auth_exceptions.dart';
import '../../data/models/team.dart';
import '../../data/repositories/team_repository.dart';
import '../providers/auth_provider.dart';
import '../theme/app_theme.dart';

/// The people in [teamId], each with a menu of what the user can do to them.
/// An admin can remove a member. Only the owner can choose the admins, remove
/// an admin, and transfer the team. The server enforces the same rules.
class TeamMembersList extends ConsumerStatefulWidget {
  final String teamId;
  final String ownerId;

  const TeamMembersList({
    super.key,
    required this.teamId,
    required this.ownerId,
  });

  @override
  ConsumerState<TeamMembersList> createState() => _TeamMembersListState();
}

class _TeamMembersListState extends ConsumerState<TeamMembersList> {
  static const _reopen =
      'If their app is open, they must close it and open it again to see the '
      'admin tools.';

  String? _busyId;
  String? _error;

  /// Menu entries for [member], as (label, action). Empty if the user cannot
  /// change this person.
  List<(String, VoidCallback)> _actionsFor(TeamMember member) {
    final isOwner = ref.watch(currentUserIdProvider) == widget.ownerId;
    if (member.userId == widget.ownerId || (member.isAdmin && !isOwner)) {
      return const [];
    }
    return [
      if (isOwner && !member.isAdmin) ('make admin', () => _promote(member)),
      if (isOwner && member.isAdmin)
        ('make regular member', () => _demote(member)),
      if (isOwner) ('transfer ownership', () => _transfer(member)),
      ('remove from team', () => _remove(member)),
    ];
  }

  Future<void> _promote(TeamMember member) => _confirmThen(
    member,
    title: 'make ${member.label} an admin?',
    message:
        'Admins can remove members, change the invite code, and connect the '
        "team's Google Sheet. You can make them a regular member again at any "
        'time.\n\n$_reopen',
    confirm: 'make admin',
    call: (repo) => repo.setMemberRole(
      teamId: widget.teamId,
      userId: member.userId,
      role: 'admin',
    ),
  );

  Future<void> _demote(TeamMember member) => _confirmThen(
    member,
    title: 'make ${member.label} a regular member?',
    message:
        'They stay in the team and can still scout. They can no longer remove '
        'members, change the invite code, or connect the Google Sheet.',
    confirm: 'make member',
    call: (repo) => repo.setMemberRole(
      teamId: widget.teamId,
      userId: member.userId,
      role: 'member',
    ),
  );

  Future<void> _transfer(TeamMember member) => _confirmThen(
    member,
    title: 'make ${member.label} the owner?',
    message:
        'Only the owner can choose the admins, remove an admin, and transfer '
        'the team.\n\n'
        'You stay an admin, but only the new owner can give the team back to '
        'you.${member.isAdmin ? '' : '\n\n$_reopen'}',
    confirm: 'transfer',
    call: (repo) =>
        repo.transferOwnership(teamId: widget.teamId, userId: member.userId),
  );

  Future<void> _remove(TeamMember member) => _confirmThen(
    member,
    title: 'remove ${member.label}?',
    message:
        'They lose access to this team. Reports they already uploaded stay, '
        'but any still waiting on their device will not upload.\n\n'
        'The invite code also changes. Send the new code to anyone who has '
        'not joined yet.',
    confirm: 'remove',
    call: (repo) =>
        repo.removeMember(teamId: widget.teamId, userId: member.userId),
  );

  Future<void> _confirmThen(
    TeamMember member, {
    required String title,
    required String message,
    required String confirm,
    required Future<void> Function(TeamRepository repo) call,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(confirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    // The user can collapse the list during the call, which disposes this
    // widget and its `ref`. The invite code above it must still reload.
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() {
      _busyId = member.userId;
      _error = null;
    });
    try {
      await call(container.read(teamRepositoryProvider));
    } catch (e) {
      if (mounted) {
        setState(() => _error = e is AuthException ? e.message : e.toString());
      }
    } finally {
      if (mounted) setState(() => _busyId = null);
      // Reload after a failure too: another person may have changed the team.
      container.invalidate(teamMembersProvider(widget.teamId));
      // This holds the owner, the invite code and the member count.
      container.invalidate(userTeamsProvider);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errorStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.error,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ...ref
            .watch(teamMembersProvider(widget.teamId))
            .when(
              loading: () => const [
                Padding(
                  padding: EdgeInsets.all(AppTheme.spacingMd),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ],
              error: (_, _) => [
                Row(
                  children: [
                    Expanded(
                      child: Text("Couldn't load members", style: errorStyle),
                    ),
                    TextButton(
                      onPressed: () =>
                          ref.invalidate(teamMembersProvider(widget.teamId)),
                      child: const Text('retry'),
                    ),
                  ],
                ),
              ],
              data: (members) => [
                // The server sorts the admins first. Put the owner above them.
                for (final m in members)
                  if (m.userId == widget.ownerId) _memberTile(m),
                for (final m in members)
                  if (m.userId != widget.ownerId) _memberTile(m),
              ],
            ),
        if (_error != null) Text(_error!, style: errorStyle),
      ],
    );
  }

  Widget _memberTile(TeamMember member) {
    final role = member.userId == widget.ownerId
        ? 'Owner'
        : member.isAdmin
        ? 'Admin'
        : 'Member';
    // Two scouts can share a name, so show the address under it.
    final showEmail = member.email.isNotEmpty && member.label != member.email;
    final actions = _actionsFor(member);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(member.label),
      subtitle: Text('$role${showEmail ? ' · ${member.email}' : ''}'),
      trailing: actions.isEmpty
          ? null
          : _busyId == member.userId
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : PopupMenuButton<VoidCallback>(
              tooltip: 'Manage ${member.label}',
              enabled: _busyId == null,
              onSelected: (action) => action(),
              itemBuilder: (_) => [
                for (final (label, action) in actions)
                  PopupMenuItem(value: action, child: Text(label)),
              ],
            ),
    );
  }
}
