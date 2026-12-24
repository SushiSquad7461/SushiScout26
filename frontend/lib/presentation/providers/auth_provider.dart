import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:google_sign_in/google_sign_in.dart';
import '../../core/auth/auth_service.dart';
import '../../core/auth/auth_state.dart';
import '../../core/auth/auth_exceptions.dart';
import '../../core/auth/claims_refresher.dart';
import '../../core/logger.dart';
import '../../data/models/team.dart';
import '../../data/models/user_profile.dart';
import '../../data/repositories/auth_repository.dart';
import '../../data/repositories/rejected_writes.dart';
import '../../data/repositories/team_repository.dart';
import 'package:firebase_auth/firebase_auth.dart';

final authServiceProvider = Provider<AuthService>((ref) {
  GoogleSignIn? googleSignIn;
  
  if (kIsWeb) {
    // Web must be checked first — on a Windows machine, defaultTargetPlatform
    // is TargetPlatform.windows even when running in Chrome.
    googleSignIn = GoogleSignIn(
      clientId: '80003441956-f6ses5oufoeiatcvvrmrn3malkmts4be.apps.googleusercontent.com',
      scopes: [
        'https://www.googleapis.com/auth/userinfo.email',
        'https://www.googleapis.com/auth/userinfo.profile',
      ],
    );
  } else if (defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux) {
    googleSignIn = null;
  } else {
    googleSignIn = GoogleSignIn(
      scopes: [
        'https://www.googleapis.com/auth/userinfo.email',
        'https://www.googleapis.com/auth/userinfo.profile',
      ],
    );
  }
  
  return AuthService(googleSignIn: googleSignIn);
});

final authRepositoryProvider = Provider<AuthRepository>((ref) {
  return AuthRepository(authService: ref.read(authServiceProvider));
});

final teamRepositoryProvider = Provider<TeamRepository>((ref) {
  return TeamRepository();
});

class AuthNotifier extends Notifier<AuthState> {
  StreamSubscription<User?>? _authSub;

  /// The team of the switch that still waits for its answer.
  String? _switchingTo;

  /// Counts the taps that change the active team: a switch, a join, a create.
  int _teamTaps = 0;

  @override
  AuthState build() {
    _initAuthListener();
    ref.onDispose(() {
      _authSub?.cancel();
      _authSub = null;
    });
    return const AuthState(status: AuthStatus.loading);
  }

  void _initAuthListener() {
    final authRepo = ref.read(authRepositoryProvider);
    // Cancel previous subscription if build runs again (provider invalidation).
    _authSub?.cancel();
    _authSub = authRepo.authStateChanges.listen((User? user) async {
      if (user == null) {
        state = const AuthState(status: AuthStatus.unauthenticated);
      } else {
        await _loadUserProfile();
      }
    });
  }

  /// Reads the profile again after a slow start without a network. The first
  /// read then came from the device, and can be older than the last join.
  Future<void> reloadProfile() async {
    if (ref.read(authRepositoryProvider).currentUser == null) return;
    await _loadUserProfile(inBackground: true);
  }

  /// With [inBackground], the person can use the app during the load. A switch,
  /// join, create, or leave that they do meanwhile wins over this answer.
  Future<void> _loadUserProfile({bool inBackground = false}) async {
    _profileLoads++;
    final authRepo = ref.read(authRepositoryProvider);
    final firebaseUser = authRepo.currentUser;
    final teamBefore = state.currentTeamId;
    // A late answer must not bring back a session that ended.
    bool outdated() =>
        authRepo.currentUser?.uid != firebaseUser?.uid ||
        (inBackground &&
            ((teamBefore != null && state.currentTeamId != teamBefore) ||
                // A join or a create on the team screen. It loads the profile
                // itself at the end.
                (state.status == AuthStatus.loading && state.userId != null)));
    try {
      final profile = await authRepo.getCurrentUserProfile();
      if (outdated()) return;

      if (profile == null) {
        state = AuthState(
          status: AuthStatus.needsTeamSelection,
          userId: firebaseUser?.uid,
          userEmail: firebaseUser?.email,
          displayName: firebaseUser?.displayName,
          photoUrl: firebaseUser?.photoURL,
        );
        return;
      }
      
      // A switch made offline can reach the server after this person was
      // removed from that team. Open another one, as leave_team does.
      final memberships = profile.teamMemberships;
      final stored = profile.currentTeamId;
      final teamId = memberships.containsKey(stored)
          ? stored
          : memberships.keys.firstOrNull;
      if (teamId == null) {
        state = AuthState(
          status: AuthStatus.needsTeamSelection,
          userId: profile.id,
          userEmail: profile.email,
          displayName: profile.displayName,
          photoUrl: profile.photoUrl,
          teamMemberships: profile.teamMemberships,
        );
        return;
      }
      
      final team = await _readTeam(teamId);
      if (outdated()) return;

      state = AuthState(
        status: AuthStatus.authenticated,
        userId: profile.id,
        userEmail: profile.email,
        displayName: profile.displayName,
        photoUrl: profile.photoUrl,
        currentTeamId: teamId,
        teamMemberships: profile.teamMemberships,
        isMasterTeamMember: team?.isMasterTeam ?? false,
      );
      // Not awaited: this uses the network, and the app must open without it.
      unawaited(_refreshStaleClaims(profile.teamMemberships));
    } catch (e) {
      // The app already works, so keep it open.
      if (outdated() || (inBackground && state.isAuthenticated)) return;
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: userMessageFor(e),
      );
    }
  }

  /// The team, or null if the server does not answer. The app must open and
  /// switch teams without a network. Throws if the server refuses the read.
  Future<Team?> _readTeam(String teamId, {bool tokenIsNew = false}) async {
    try {
      // On a captive portal, this read can wait forever.
      return await ref
          .read(teamRepositoryProvider)
          .getTeam(teamId)
          .timeout(const Duration(seconds: 5));
    } on TimeoutException {
      Loggers.auth.w('Team read timed out');
    } on FirebaseException catch (e) {
      if (e.code == 'permission-denied' && !tokenIsNew) {
        // The token can be older than the membership: the refresh after a join
        // failed, or the person joined on another device.
        await ref.read(authServiceProvider).forceRefreshClaims();
        return _readTeam(teamId, tokenIsNew: true);
      }
      if (e.code != 'unavailable') rethrow;
      Loggers.auth.w('Offline, and the team is not on the device', error: e);
    }
    return null;
  }

  Future<void> _refreshStaleClaims(Map<String, String> memberships) async {
    try {
      await ref.read(authServiceProvider).refreshStaleClaims(memberships);
    } catch (e) {
      // Offline, for example. The token still renews by itself within an hour.
      Loggers.api.w('Could not refresh the sign-in token', error: e);
    }
  }

  /// Counts the starts of [_loadUserProfile].
  int _profileLoads = 0;

  /// Firebase sends no event if the same person signs in again. That happens
  /// when the first sign-in worked but the profile could not load. The app then
  /// showed the loading screen for ever.
  ///
  /// Not a check of the status: after the event, the person can already create
  /// a team, and that shows "loading" too.
  Future<void> _loadIfNoAuthEvent(int loadsBefore) async {
    if (_profileLoads == loadsBefore) await _loadUserProfile();
  }

  Future<void> signInWithGoogle() async {
    final loadsBefore = _profileLoads;
    state = state.copyWith(status: AuthStatus.loading);
    
    try {
      final authRepo = ref.read(authRepositoryProvider);
      await authRepo.signInWithGoogle();
      await _loadIfNoAuthEvent(loadsBefore);
    } on AuthException catch (e) {
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: userMessageFor(e),
      );
    } catch (e) {
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: 'Sign in failed: ${userMessageFor(e)}',
      );
    }
  }

  Future<void> signInWithEmailAndPassword(String email, String password) async {
    final loadsBefore = _profileLoads;
    // Not "loading" yet: that replaces the form, and a wrong password then
    // empties it. The form shows its own spinner. This also clears the last
    // error.
    state = const AuthState(status: AuthStatus.unauthenticated);

    try {
      final authService = ref.read(authServiceProvider);
      await authService.signInWithEmailAndPassword(
        email: email,
        password: password,
      );
      if (state.status == AuthStatus.unauthenticated) {
        state = state.copyWith(status: AuthStatus.loading);
      }
      await _loadIfNoAuthEvent(loadsBefore);
    } on AuthException catch (e) {
      // The late answer to an earlier try can sign the person in during this
      // one. Keep the app open then.
      if (state.userId != null) return;
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: userMessageFor(e),
      );
    } catch (e) {
      if (state.userId != null) return;
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: 'Sign in failed: ${userMessageFor(e)}',
      );
    }
  }

  /// Throws on failure so the login screen can show it. Does not change
  /// [state]: a reset does not sign anybody in or out.
  Future<void> sendPasswordResetEmail(String email) async {
    await ref.read(authServiceProvider).sendPasswordResetEmail(email);
  }

  Future<void> signOut() async {
    try {
      final authRepo = ref.read(authRepositoryProvider);
      await authRepo.signOut();
      state = const AuthState(status: AuthStatus.unauthenticated);
    } catch (e) {
      // Preserve identity — the user is still signed in if signOut threw.
      state = state.copyWith(
        status: AuthStatus.error,
        errorMessage: 'Sign out failed: ${userMessageFor(e)}',
      );
    }
  }

  Future<void> createTeam(String name, {bool isMasterTeam = false}) async {
    state = state.copyWith(status: AuthStatus.loading);
    
    try {
      final userId = state.userId;
      if (userId == null) {
        throw const AuthException('Not signed in');
      }
      
      final teamRepo = ref.read(teamRepositoryProvider);
      final team = await teamRepo.createTeam(
        name: name,
        createdBy: userId,
        isMasterTeam: isMasterTeam,
      );

      await _waitForClaim(team.id);

      await _loadUserProfile();
    } on AuthException catch (e) {
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: userMessageFor(e),
        userId: state.userId,
        userEmail: state.userEmail,
        displayName: state.displayName,
        photoUrl: state.photoUrl,
        teamMemberships: state.teamMemberships,
      );
    } catch (e) {
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: 'Failed to create team: ${userMessageFor(e)}',
        userId: state.userId,
        userEmail: state.userEmail,
        displayName: state.displayName,
        photoUrl: state.photoUrl,
        teamMemberships: state.teamMemberships,
      );
    }
  }

  Future<void> joinTeam(String inviteCode) async {
    state = state.copyWith(status: AuthStatus.loading);
    
    try {
      final userId = state.userId;
      if (userId == null) {
        throw const AuthException('Not signed in');
      }
      
      final teamRepo = ref.read(teamRepositoryProvider);
      final team = await teamRepo.joinTeamByCode(
        inviteCode: inviteCode,
        userId: userId,
      );

      if (team != null) {
          await _waitForClaim(team.id);
      }

      await _loadUserProfile();
    } on AuthExceptionAlreadyInTeam {
      // The answer to an earlier try was lost. That try worked.
      await _loadUserProfile();
    } on AuthException catch (e) {
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: userMessageFor(e),
        userId: state.userId,
        userEmail: state.userEmail,
        displayName: state.displayName,
        photoUrl: state.photoUrl,
        teamMemberships: state.teamMemberships,
      );
    } catch (e) {
      state = AuthState(
        status: AuthStatus.error,
        errorMessage: 'Failed to join team: ${userMessageFor(e)}',
        userId: state.userId,
        userEmail: state.userEmail,
        displayName: state.displayName,
        photoUrl: state.photoUrl,
        teamMemberships: state.teamMemberships,
      );
    }
  }

  /// Leaves a team from the settings sheet. See [joinTeamInApp] for why this
  /// never sets a loading or error status: it throws, and then nothing changed.
  Future<void> leaveTeam(String teamId) => _closeTeam(teamId, (userId) async {
    final teamRepo = ref.read(teamRepositoryProvider);
    final refused = ref.read(rejectedWritesProvider).length;
    await teamRepo.waitForUploads();
    if (ref.read(rejectedWritesProvider).length > refused) {
      throw const AuthException(
        'A report was not saved. Tap "Try again" on the dashboard before you '
        'leave the team.',
      );
    }
    await teamRepo.leaveTeam(teamId: teamId, userId: userId);
  });

  /// Deletes a team that this person owns. Works like [leaveTeam] after that.
  /// The server compares [typedNumber] with the team number again.
  Future<void> deleteTeam(String teamId, {required String typedNumber}) =>
      _closeTeam(
        teamId,
        (_) => ref
            .read(teamRepositoryProvider)
            .deleteTeam(teamId: teamId, typedNumber: typedNumber),
      );

  /// Runs [close], which takes this person out of a team on the server. Then
  /// opens another of their teams, or asks for one if there is none.
  Future<void> _closeTeam(
    String teamId,
    Future<void> Function(String userId) close,
  ) async {
    final userId = state.userId;
    if (userId == null) return;

    (Object, StackTrace)? failure;
    try {
      await close(userId);
    } catch (e, stackTrace) {
      failure = (e, stackTrace);
    }
    final profile = await _readProfile();
    if (state.userId != userId) return;

    // The answer of the server can get lost after it did the work. The profile
    // then shows that this person is out.
    final stored = profile?.teamMemberships;
    if (failure != null && (stored == null || stored.containsKey(teamId))) {
      Error.throwWithStackTrace(failure.$1, failure.$2);
    }

    final remaining = {...stored ?? state.teamMemberships}..remove(teamId);
    // A join or a new role from another device. Firestore's connection does not
    // know it yet.
    final known = state.teamMemberships;
    final gained = remaining.entries.any((e) => known[e.key] != e.value);
    if (state.currentTeamId != teamId) {
      state = state.copyWith(teamMemberships: remaining);
    } else {
      // The server chose the next team. Without an answer, choose one here.
      final chosen = profile?.currentTeamId;
      final next = remaining.containsKey(chosen)
          ? chosen
          : remaining.keys.firstOrNull;
      state = state.copyWith(
        status: next == null ? AuthStatus.needsTeamSelection : null,
        currentTeamId: next,
        teamMemberships: remaining,
        isMasterTeamMember: false,
      );
      if (next != null && next != chosen) _storeActiveTeam(next);
    }
    // Not awaited: the old token names the team for up to an hour, but the
    // server refuses it, and a bad network must not keep the screen busy.
    unawaited(_dropOldClaims(reconnect: gained));
  }

  /// The profile on the server, or null if it does not answer in time.
  Future<UserProfile?> _readProfile() async {
    try {
      return await ref
          .read(authRepositoryProvider)
          .getCurrentUserProfile(fromServer: true)
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      Loggers.auth.w('Could not read the profile', error: e);
      return null;
    }
  }

  Future<void> _dropOldClaims({required bool reconnect}) async {
    try {
      await ref
          .read(authServiceProvider)
          .forceRefreshClaims(reconnect: reconnect);
    } catch (e) {
      Loggers.auth.w('Token refresh without the team failed', error: e);
    }
  }

  /// Switches the active team, also without a network. Persists the new
  /// `currentTeamId` to Firestore so it survives restarts. NOTE: this
  /// deliberately does NOT catch a refused read into a global
  /// `AuthStatus.error` — its only callers are the in-app team flows
  /// (`joinTeamInApp`/`createTeamInApp` and the settings section), which
  /// surface errors inline and must not tear the settings modal down via a
  /// global status flip. On failure the exception propagates and state is left
  /// unchanged (identity + previous active team preserved).
  ///
  /// The last tap wins: a later switch or a sign-out drops this one.
  Future<void> switchTeam(String teamId) async {
    final userId = state.userId;
    if (userId == null) return;
    _teamTaps++;
    _switchingTo = teamId;
    bool dropped() => _switchingTo != teamId || state.userId != userId;

    final Team? team;
    try {
      team = await _readTeam(teamId);
    } catch (_) {
      if (dropped()) return;
      rethrow;
    }
    if (dropped()) return;
    _switchingTo = null;

    state = state.copyWith(
      // A leave of the last team can end while a join runs, and the status is
      // then "needs a team".
      status: AuthStatus.authenticated,
      currentTeamId: teamId,
      isMasterTeamMember: team?.isMasterTeam ?? false,
    );
    _storeActiveTeam(teamId);
  }

  /// Not awaited: offline, the write completes only when the network returns.
  /// Firestore keeps it on the device, so a restart still opens this team.
  void _storeActiveTeam(String teamId) {
    unawaited(
      ref
          .read(authRepositoryProvider)
          .updateCurrentTeamId(teamId)
          .catchError(
            (Object e) =>
                Loggers.auth.e('Could not store the active team', error: e),
          ),
    );
  }

  /// Joins a team from inside the authenticated app. Same work as [joinTeam]
  /// (callable -> wait for claim -> reload memberships) but deliberately never
  /// sets `status = loading`/`error`: the caller is the settings sheet, a
  /// modal over the dashboard, and AuthWrapper swaps the whole screen to a
  /// spinner whenever status is loading — which would tear the sheet down.
  /// Reports failure by throwing so the section can show it inline. Auto-
  /// switches the active team to the joined one on success.
  Future<void> joinTeamInApp(String inviteCode) async {
    final userId = state.userId;
    if (userId == null) throw const AuthException('Not signed in');
    final tap = ++_teamTaps;

    final teamRepo = ref.read(teamRepositoryProvider);
    final team = await teamRepo.joinTeamByCode(
      inviteCode: inviteCode,
      userId: userId,
    );
    if (team == null) throw const AuthException('Could not join team');

    await _openNewTeam(team.id, role: 'member', userId: userId, tap: tap);
  }

  /// Creates a team from inside the authenticated app. See [joinTeamInApp]
  /// for why this avoids the global loading/error status. Auto-switches to
  /// the new team on success.
  Future<void> createTeamInApp(String name) async {
    final userId = state.userId;
    if (userId == null) throw const AuthException('Not signed in');
    final tap = ++_teamTaps;

    final teamRepo = ref.read(teamRepositoryProvider);
    final team = await teamRepo.createTeam(name: name, createdBy: userId);

    await _openNewTeam(team.id, role: 'admin', userId: userId, tap: tap);
  }

  /// Gets a token that names a team which the server just added this person to.
  ///
  /// A failure is not an error of the join or the create: that worked, and a
  /// second create would make a second team. [_readTeam] tries again.
  Future<void> _waitForClaim(String teamId) async {
    try {
      await waitForTeamClaim(
        fetchClaims: ref.read(authServiceProvider).forceRefreshClaims,
        expectedTeamId: teamId,
      );
    } catch (e) {
      Loggers.auth.w('Token refresh after a join failed', error: e);
    }
  }

  /// Switches to a team that the server just added [userId] to as [role].
  Future<void> _openNewTeam(
    String teamId, {
    required String role,
    required String userId,
    required int tap,
  }) async {
    await _waitForClaim(teamId);

    // Not _loadUserProfile: it also changes the active team, and it sets an
    // error status if the read fails.
    Map<String, String>? memberships;
    try {
      final profile = await ref
          .read(authRepositoryProvider)
          .getCurrentUserProfile();
      memberships = profile?.teamMemberships;
    } catch (e) {
      Loggers.auth.w('Could not reload the team memberships', error: e);
    }
    if (state.userId != userId) return;
    state = state.copyWith(
      teamMemberships: {teamId: role, ...memberships ?? state.teamMemberships},
    );

    final current = state.currentTeamId;
    if (tap != _teamTaps && current != null) {
      // A later tap wins. The server made the new team the active one, so
      // store the choice again.
      _storeActiveTeam(current);
      return;
    }
    await switchTeam(teamId);
  }

  void clearError() {
    if (state.userId != null) {
      if (state.currentTeamId != null) {
        state = state.copyWith(status: AuthStatus.authenticated, errorMessage: null);
      } else {
        state = state.copyWith(status: AuthStatus.needsTeamSelection, errorMessage: null);
      }
    } else {
      state = const AuthState(status: AuthStatus.unauthenticated);
    }
  }
}

final authProvider = NotifierProvider<AuthNotifier, AuthState>(AuthNotifier.new);

final isAuthenticatedProvider = Provider<bool>((ref) {
  return ref.watch(authProvider).isAuthenticated;
});

final currentUserIdProvider = Provider<String?>((ref) {
  return ref.watch(authProvider).userId;
});

final currentTeamIdProvider = Provider<String?>((ref) {
  return ref.watch(authProvider).currentTeamId;
});

final isMasterTeamProvider = Provider<bool>((ref) {
  return ref.watch(authProvider).isMasterTeamMember;
});

/// Admin-ness comes from AuthState.teamMemberships (teamId -> role), which
/// is populated from the `users/{uid}` Firestore doc's `teamMemberships`
/// field (`profile.teamMemberships`) — NOT from the `teams` custom claim.
/// That's fine, not a trust gap: both the claim and this Firestore field
/// are written only by the Admin-SDK membership callables, and Firestore
/// rules deny clients from writing this field directly. But keep the
/// distinction straight — the claim is what Firestore rules trust for
/// isolation; this field is what the UI reads for "is this user an admin of
/// their active team".
final isTeamAdminProvider = Provider<bool>((ref) {
  final auth = ref.watch(authProvider);
  final teamId = auth.currentTeamId;
  if (teamId == null) return false;
  return auth.teamMemberships[teamId] == 'admin';
});

/// Every team the signed-in user belongs to, for the Team settings section.
/// Re-runs when the active team changes (join/create/switch) so the list and
/// the active highlight stay in sync. autoDispose so it refetches each time
/// the settings sheet reopens.
final userTeamsProvider = FutureProvider.autoDispose<List<Team>>((ref) async {
  final userId = ref.watch(authProvider).userId;
  if (userId == null) return const <Team>[];
  ref.watch(currentTeamIdProvider); // refresh when the active team changes
  return ref.read(teamRepositoryProvider).getUserTeams(userId);
});

/// The people in one team, for the admin's member list. The server refuses
/// this call for plain members, so only an admin's UI may watch it.
final teamMembersProvider =
    FutureProvider.autoDispose.family<List<TeamMember>, String>(
  (ref, teamId) => ref.read(teamRepositoryProvider).listMembers(teamId),
);
