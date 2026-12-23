import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/auth/auth_exceptions.dart';
import '../../data/models/team.dart';
import '../providers/auth_provider.dart';
import '../theme/app_theme.dart';

/// The people in [teamId], each with a button to remove them. Admin-only: the
/// server refuses both calls for anyone else.
class TeamMembersList extends ConsumerStatefulWidget {
  final String teamId;

  const TeamMembersList({super.key, required this.teamId});

  @override
  ConsumerState<TeamMembersList> createState() => _TeamMembersListState();
}

class _TeamMembersListState extends ConsumerState<TeamMembersList> {
  String? _removingId;
  String? _error;

  Future<void> _remove(TeamMember member) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('remove ${member.label}?'),
        content: const Text(
          'They lose access to this team. Reports they already uploaded stay, '
          'but any still waiting on their device will not upload.\n\n'
          'The invite code also changes. Send the new code to anyone who has '
          'not joined yet.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    // The admin can collapse the list during the call, which disposes this
    // widget and its `ref`. The invite code above it must still reload.
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() {
      _removingId = member.userId;
      _error = null;
    });
    try {
      await ref
          .read(teamRepositoryProvider)
          .removeMember(teamId: widget.teamId, userId: member.userId);
    } catch (e) {
      if (mounted) {
        setState(() => _error = e is AuthException ? e.message : e.toString());
      }
    } finally {
      if (mounted) setState(() => _removingId = null);
      // Reload after a failure too: another admin may have removed them.
      container.invalidate(teamMembersProvider(widget.teamId));
      // The invite code and the member count changed.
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
          : _removingId == member.userId
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : IconButton(
              tooltip: 'Remove ${member.label}',
              icon: const Icon(Icons.person_remove),
              onPressed: _removingId == null ? () => _remove(member) : null,
            ),
    );
  }
}
