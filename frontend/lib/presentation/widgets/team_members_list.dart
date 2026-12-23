import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/auth/auth_exceptions.dart';
import '../../data/models/team.dart';
import '../providers/auth_provider.dart';
import '../theme/app_theme.dart';

/// The people in [teamId], with buttons to remove a member or make them an
/// admin. Admin-only: the server refuses these calls for anyone else.
class TeamMembersList extends ConsumerStatefulWidget {
  final String teamId;

  const TeamMembersList({super.key, required this.teamId});

  @override
  ConsumerState<TeamMembersList> createState() => _TeamMembersListState();
}

class _TeamMembersListState extends ConsumerState<TeamMembersList> {
  String? _busyId;
  String? _error;

  Future<void> _remove(TeamMember member) => _confirmThen(
    member,
    title: 'remove ${member.label}?',
    message:
        'They lose access to this team. Reports they already uploaded stay, '
        'but any still waiting on their device will not upload.\n\n'
        'The invite code also changes. Send the new code to anyone who has '
        'not joined yet.',
    action: 'remove',
    call: ref.read(teamRepositoryProvider).removeMember,
  );

  Future<void> _promote(TeamMember member) => _confirmThen(
    member,
    title: 'make ${member.label} an admin?',
    message:
        "You can't undo this in the app, and nobody can remove an admin.\n\n"
        'An admin can remove members, make other admins, change the invite '
        "code, and connect the team's Google Sheet.\n\n"
        'If their app is open, they must close it and open it again to see '
        'the admin tools.',
    action: 'make admin',
    call: ref.read(teamRepositoryProvider).promoteMember,
  );

  Future<void> _confirmThen(
    TeamMember member, {
    required String title,
    required String message,
    required String action,
    required Future<void> Function({
      required String teamId,
      required String userId,
    })
    call,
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
            child: Text(action),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _busyId = member.userId;
      _error = null;
    });
    try {
      await call(teamId: widget.teamId, userId: member.userId);
    } catch (e) {
      if (mounted) {
        setState(() => _error = e is AuthException ? e.message : e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _busyId = null);
        // Reload after a failure too: another admin may have changed them.
        ref.invalidate(teamMembersProvider(widget.teamId));
        // A removal changes the invite code and the member count.
        ref.invalidate(userTeamsProvider);
      }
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
              data: (members) => [for (final m in members) _memberTile(m)],
            ),
        if (_error != null) Text(_error!, style: errorStyle),
      ],
    );
  }

  Widget _memberTile(TeamMember member) {
    // Two scouts can share a name, so show the address under it.
    final showEmail = member.email.isNotEmpty && member.label != member.email;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(member.label),
      subtitle: Text(
        '${member.isAdmin ? 'Admin' : 'Member'}'
        '${showEmail ? ' · ${member.email}' : ''}',
      ),
      trailing: member.isAdmin
          ? null
          : _busyId == member.userId
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: 'Make ${member.label} an admin',
                  icon: const Icon(Icons.add_moderator),
                  onPressed: _busyId == null ? () => _promote(member) : null,
                ),
                IconButton(
                  tooltip: 'Remove ${member.label}',
                  icon: const Icon(Icons.person_remove),
                  onPressed: _busyId == null ? () => _remove(member) : null,
                ),
              ],
            ),
    );
  }
}
