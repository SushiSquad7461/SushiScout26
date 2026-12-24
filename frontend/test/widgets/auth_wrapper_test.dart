import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/update_required_provider.dart';
import 'package:frontend/presentation/screens/auth/login_screen.dart';
import 'package:frontend/presentation/screens/auth/team_select_screen.dart';
import 'package:frontend/presentation/screens/dashboard.dart';
import 'package:frontend/presentation/widgets/auth_wrapper.dart';
import 'package:frontend/presentation/widgets/connection_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FixedAuth extends AuthNotifier {
  _FixedAuth(this._state);
  final AuthState _state;
  @override
  AuthState build() => _state;
}

void main() {
  for (final (name, state, screen) in <(String, AuthState, Type)>[
    (
      'nobody is signed in',
      const AuthState(status: AuthStatus.unauthenticated),
      LoginScreen,
    ),
    (
      'the sign-in failed',
      const AuthState(status: AuthStatus.error),
      LoginScreen,
    ),
    (
      'the person has no team',
      const AuthState(status: AuthStatus.needsTeamSelection, userId: 'alice'),
      TeamSelectScreen,
    ),
    // A person who is signed in must not see the login screen.
    (
      'joining a first team failed',
      const AuthState(status: AuthStatus.error, userId: 'alice'),
      TeamSelectScreen,
    ),
    (
      'the person has a team',
      const AuthState(
        status: AuthStatus.authenticated,
        userId: 'alice',
        currentTeamId: 'teamA',
      ),
      DashboardScreen,
    ),
    (
      'something failed for a person with a team',
      const AuthState(
        status: AuthStatus.error,
        userId: 'alice',
        currentTeamId: 'teamA',
      ),
      DashboardScreen,
    ),
  ]) {
    testWidgets('shows the $screen if $name', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(() => _FixedAuth(state)),
            appConfigProvider.overrideWith((ref) => Stream.value(null)),
            sharedPreferencesProvider.overrideWithValue(prefs),
            firestoreRepositoryProvider.overrideWithValue(
              FirestoreRepository(FakeFirebaseFirestore(), teamId: 'teamA'),
            ),
            matchesViewProvider.overrideWith(
              (ref) => Stream.value(
                const MatchesView(matches: [], isFromCache: false),
              ),
            ),
          ],
          child: const MaterialApp(home: AuthWrapper()),
        ),
      );
      await tester.pump();

      for (final type in [LoginScreen, TeamSelectScreen, DashboardScreen]) {
        expect(
          find.byType(type),
          type == screen ? findsOneWidget : findsNothing,
        );
      }
    });
  }
}
