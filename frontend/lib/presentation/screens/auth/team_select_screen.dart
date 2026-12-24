import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/auth/auth_state.dart';
import '../../../core/validation/form_validators.dart';
import '../../providers/auth_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/team_brand.dart';

class TeamSelectScreen extends ConsumerStatefulWidget {
  const TeamSelectScreen({super.key});

  @override
  ConsumerState<TeamSelectScreen> createState() => _TeamSelectScreenState();
}

class _TeamSelectScreenState extends ConsumerState<TeamSelectScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  final _inviteCodeController = TextEditingController();
  final _teamNameController = TextEditingController();
  String? _createError;
  String? _joinError;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _inviteCodeController.dispose();
    _teamNameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final brand = BrandScope.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Join or Create Team'),
        // The only way out for a user who picked the wrong Google account.
        actions: [
          TextButton(
            onPressed: () => ref.read(authProvider.notifier).signOut(),
            style: TextButton.styleFrom(
              foregroundColor: AppTheme.onChrome(brand),
            ),
            child: const Text('Sign Out'),
          ),
        ],
        bottom: TabBar(
          controller: _tabController,
          // The default colors are made for a light surface. On this ink bar
          // the selected label was black on black.
          labelColor: AppTheme.onChrome(brand),
          unselectedLabelColor: brand.neutralOnInk,
          indicatorColor: AppTheme.onChrome(brand),
          tabs: const [
            Tab(text: 'Join Team'),
            Tab(text: 'Create Team'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildJoinTab(authState, colorScheme),
          _buildCreateTab(authState, colorScheme),
        ],
      ),
    );
  }

  void _join() {
    final code = _inviteCodeController.text.trim();
    // New codes have 8 characters. Older teams can still have a 6-character
    // one, so the server decides about 6 and 7.
    if (code.length < 6) {
      setState(
        () => _joinError = code.isEmpty
            ? 'Enter an invite code'
            : 'That code is too short. Invite codes have 8 characters',
      );
      return;
    }
    ref.read(authProvider.notifier).joinTeam(code);
  }

  Widget _buildJoinTab(AuthState authState, ColorScheme colorScheme) {
    return Padding(
      padding: const EdgeInsets.all(AppTheme.spacingLg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Enter an invite code to join a team',
            style: Theme.of(context).textTheme.bodyLarge,
          ),
          const SizedBox(height: AppTheme.spacingLg),
          
          TextField(
            controller: _inviteCodeController,
            decoration: InputDecoration(
              labelText: 'Invite Code',
              hintText: 'Enter 8-character code',
              errorText: _joinError,
              errorMaxLines: 2,
              prefixIcon: const Icon(Icons.group_add),
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) {
              if (_joinError != null) setState(() => _joinError = null);
            },
            textCapitalization: TextCapitalization.characters,
            // Runs before maxLength, so a pasted space costs no character.
            inputFormatters: [FilteringTextInputFormatter.deny(RegExp(r'\s'))],
            maxLength: 8,
          ),
          
          const SizedBox(height: AppTheme.spacingMd),
          
          if (authState.hasError) ...[
            Container(
              padding: const EdgeInsets.all(AppTheme.spacingMd),
              decoration: BoxDecoration(
                color: colorScheme.errorContainer,
                borderRadius: BorderRadius.circular(AppTheme.spacingSm),
              ),
              child: Text(
                authState.errorMessage ?? 'Error',
                style: TextStyle(color: colorScheme.onErrorContainer),
              ),
            ),
            const SizedBox(height: AppTheme.spacingMd),
          ],
          
          FilledButton.icon(
            onPressed: authState.status == AuthStatus.loading ? null : _join,
            icon: authState.status == AuthStatus.loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.login),
            label: const Text('Join Team'),
          ),
        ],
      ),
    );
  }

  Widget _buildCreateTab(AuthState authState, ColorScheme colorScheme) {
    return Padding(
      padding: const EdgeInsets.all(AppTheme.spacingLg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Create a new team',
            style: Theme.of(context).textTheme.bodyLarge,
          ),
          const SizedBox(height: AppTheme.spacingLg),
          
          TextField(
            controller: _teamNameController,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(5),
            ],
            decoration: const InputDecoration(
              labelText: 'Team Number',
              hintText: 'e.g., 254',
              prefixIcon: Icon(Icons.group),
              border: OutlineInputBorder(),
            ),
          ),
          
          const SizedBox(height: AppTheme.spacingMd),

          if (_createError != null) ...[
            Container(
              padding: const EdgeInsets.all(AppTheme.spacingMd),
              decoration: BoxDecoration(
                color: colorScheme.errorContainer,
                borderRadius: BorderRadius.circular(AppTheme.spacingSm),
              ),
              child: Text(
                _createError!,
                style: TextStyle(color: colorScheme.onErrorContainer),
              ),
            ),
            const SizedBox(height: AppTheme.spacingMd),
          ],

          if (authState.hasError) ...[
            Container(
              padding: const EdgeInsets.all(AppTheme.spacingMd),
              decoration: BoxDecoration(
                color: colorScheme.errorContainer,
                borderRadius: BorderRadius.circular(AppTheme.spacingSm),
              ),
              child: Text(
                authState.errorMessage ?? 'Error',
                style: TextStyle(color: colorScheme.onErrorContainer),
              ),
            ),
            const SizedBox(height: AppTheme.spacingMd),
          ],

          FilledButton.icon(
            onPressed: authState.status == AuthStatus.loading
                ? null
                : () {
                    final name = _teamNameController.text.trim();
                    final error = FormValidators.teamName(name);
                    if (error != null) {
                      setState(() => _createError = error);
                      return;
                    }
                    setState(() => _createError = null);
                    ref.read(authProvider.notifier).createTeam(name);
                  },
            icon: authState.status == AuthStatus.loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.add),
            label: const Text('Create Team'),
          ),
        ],
      ),
    );
  }
}
