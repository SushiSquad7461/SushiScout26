import 'dart:async';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/data/models/team.dart';
import 'package:frontend/data/models/user_profile.dart';
import 'package:frontend/data/repositories/auth_repository.dart';
import 'package:frontend/data/repositories/rejected_writes.dart';
import 'package:frontend/data/repositories/team_repository.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'auth_provider_test.mocks.dart';

/// Firestore keeps an offline write on the device at once, but the future of
/// that write completes only when the server answers.
class _OfflineAuthRepository extends AuthRepository {
  _OfflineAuthRepository({required super.authService, super.firestore});

  @override
  Future<void> updateCurrentTeamId(String teamId) {
    unawaited(super.updateCurrentTeamId(teamId));
    return Completer<void>().future;
  }
}

@GenerateNiceMocks([
  MockSpec<AuthService>(),
  MockSpec<AuthRepository>(),
  MockSpec<TeamRepository>(),
  MockSpec<User>(),
])
void main() {
  const noNetwork =
      'Network connection error. Please check your internet and try again.';
  late ProviderContainer container;
  late MockAuthService authService;
  late MockAuthRepository authRepository;
  late MockTeamRepository teamRepository;
  late MockUser firebaseUser;

  Team team(String id, {bool isMasterTeam = false}) => Team(
    id: id,
    name: 'Team $id',
    inviteCode: 'CODE$id',
    createdBy: 'alice',
    createdAt: DateTime(2026, 1, 1),
    memberCount: 3,
    isMasterTeam: isMasterTeam,
  );

  /// What the server stores for alice.
  void serverProfile({
    String? currentTeamId,
    Map<String, String> memberships = const {},
  }) {
    final profile = UserProfile(
      id: 'alice',
      email: 'alice@x.org',
      currentTeamId: currentTeamId,
      teamMemberships: memberships,
      createdAt: DateTime(2026, 1, 1),
    );
    when(
      authRepository.getCurrentUserProfile(),
    ).thenAnswer((_) async => profile);
    when(
      authRepository.getCurrentUserProfile(fromServer: true),
    ).thenAnswer((_) async => profile);
  }

  void tokenLists(Map<String, String> teams) => when(
    authService.forceRefreshClaims(),
  ).thenAnswer((_) async => {'teams': teams});

  FirebaseException firestoreError(String code) =>
      FirebaseException(plugin: 'cloud_firestore', code: code);

  AuthState state() => container.read(authProvider);
  AuthNotifier notifier() => container.read(authProvider.notifier);

  setUp(() {
    authService = MockAuthService();
    authRepository = MockAuthRepository();
    teamRepository = MockTeamRepository();
    firebaseUser = MockUser();
    container = ProviderContainer(
      overrides: [
        authServiceProvider.overrideWithValue(authService),
        authRepositoryProvider.overrideWithValue(authRepository),
        teamRepositoryProvider.overrideWithValue(teamRepository),
      ],
    );
    addTearDown(container.dispose);

    when(
      authRepository.authStateChanges,
    ).thenAnswer((_) => const Stream.empty());
    when(firebaseUser.uid).thenReturn('alice');
    when(firebaseUser.email).thenReturn('alice@x.org');
    when(authRepository.currentUser).thenReturn(firebaseUser);
    for (final id in ['teamA', 'teamB']) {
      when(teamRepository.getTeam(id)).thenAnswer((_) async => team(id));
    }
  });

  void refuseUntilTheTokenIsNew(String teamId) {
    var tokenIsNew = false;
    when(authService.forceRefreshClaims()).thenAnswer((_) async {
      tokenIsNew = true;
      return {};
    });
    when(teamRepository.getTeam(teamId)).thenAnswer(
      (_) async =>
          tokenIsNew ? team(teamId) : throw firestoreError('permission-denied'),
    );
  }

  /// Opens the app as alice.
  Future<void> open() async {
    when(
      authRepository.authStateChanges,
    ).thenAnswer((_) => Stream.value(firebaseUser));
    container.read(authProvider);
    await pumpEventQueue();
  }

  /// Opens the app as alice, who is an admin of teamA.
  Future<void> openInTeamA() async {
    serverProfile(currentTeamId: 'teamA', memberships: {'teamA': 'admin'});
    await open();
    expect(state().status, AuthStatus.authenticated);
  }

  group('opening the app', () {
    test('with nobody signed in goes to the login screen', () async {
      when(
        authRepository.authStateChanges,
      ).thenAnswer((_) => Stream.value(null));
      expect(state().status, AuthStatus.loading);
      await pumpEventQueue();
      expect(state().status, AuthStatus.unauthenticated);
    });

    test('restores the last team and the roles', () async {
      serverProfile(
        currentTeamId: 'teamB',
        memberships: {'teamA': 'admin', 'teamB': 'member'},
      );
      await open();

      expect(state().status, AuthStatus.authenticated);
      expect(state().userId, 'alice');
      expect(state().currentTeamId, 'teamB');
      expect(state().teamMemberships, {'teamA': 'admin', 'teamB': 'member'});
    });

    test('as a new person asks for a team', () async {
      when(
        authRepository.getCurrentUserProfile(),
      ).thenAnswer((_) async => null);
      await open();

      expect(state().status, AuthStatus.needsTeamSelection);
      // joinTeam and createTeam need the id.
      expect(state().userId, 'alice');
    });

    test('with no team at all asks for a team', () async {
      serverProfile();
      await open();

      expect(state().status, AuthStatus.needsTeamSelection);
      expect(state().userId, 'alice');
    });

    // A switch made offline can reach the server after an admin removed this
    // person from that team. The rules then refuse every read of it.
    test('opens another team if the last one is not theirs now', () async {
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) async => throw firestoreError('permission-denied'));
      serverProfile(currentTeamId: 'teamB', memberships: {'teamA': 'admin'});
      await open();

      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamA');
    });

    test('asks for a team if the last one was their only one', () async {
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) async => throw firestoreError('permission-denied'));
      serverProfile(currentTeamId: 'teamB');
      await open();

      expect(state().status, AuthStatus.needsTeamSelection);
      expect(state().userId, 'alice');
    });

    // On Windows, the first read can come from the device after a slow start.
    test('reloadProfile finds a team from another device', () async {
      serverProfile();
      await open();
      expect(state().status, AuthStatus.needsTeamSelection);

      serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'member'});
      await notifier().reloadProfile();
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    test('reloadProfile keeps a team that the person opens meanwhile', () async {
      serverProfile(
        currentTeamId: 'teamA',
        memberships: {'teamA': 'admin', 'teamB': 'member'},
      );
      await open();

      final slowRead = Completer<Team?>();
      when(teamRepository.getTeam('teamA')).thenAnswer((_) => slowRead.future);
      final reloaded = notifier().reloadProfile();
      await pumpEventQueue();
      await notifier().switchTeam('teamB');
      slowRead.complete(team('teamA'));
      await reloaded;
      expect(state().currentTeamId, 'teamB');
    });

    // The team screen must not come back: a second tap makes a second team.
    test('reloadProfile does not interrupt a create', () async {
      serverProfile();
      await open();

      final created = Completer<Team>();
      when(
        teamRepository.createTeam(
          name: anyNamed('name'),
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      ).thenAnswer((_) => created.future);
      tokenLists({'teamB': 'admin'});
      final done = notifier().createTeam('B');
      await notifier().reloadProfile();
      expect(state().status, AuthStatus.loading);

      serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'admin'});
      created.complete(team('teamB'));
      await done;
      expect(state().currentTeamId, 'teamB');
    });

    test('reloadProfile keeps the app open if the read fails', () async {
      serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'member'});
      await open();
      when(
        authRepository.getCurrentUserProfile(),
      ).thenAnswer((_) async => throw firestoreError('unavailable'));

      await notifier().reloadProfile();
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    // A leave and a join at the same moment can store no active team.
    test('with no active team opens a team of the person', () async {
      serverProfile(memberships: {'teamB': 'member'});
      await open();

      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    test('shows an error if the profile cannot be read', () async {
      when(
        authRepository.getCurrentUserProfile(),
      ).thenAnswer((_) async => throw firestoreError('unavailable'));
      await open();

      expect(state().status, AuthStatus.error);
      expect(state().errorMessage, noNetwork);
    });

    test('opens a team that was joined on another device', () async {
      refuseUntilTheTokenIsNew('teamB');
      serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'member'});
      await open();

      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    // Another admin promoted this person, so their token is out of date.
    test('refreshes a token that has an old role', () async {
      await openInTeamA();
      verify(authService.refreshStaleClaims({'teamA': 'admin'})).called(1);
    });

    test('does not wait for a slow token refresh', () async {
      when(
        authService.refreshStaleClaims(any),
      ).thenAnswer((_) => Completer<void>().future);
      await openInTeamA();
    });

    test('works if the token refresh fails', () async {
      when(
        authService.refreshStaleClaims(any),
      ).thenAnswer((_) async => throw Exception('no network'));
      await openInTeamA();
    });
  });

  test('a session that ends clears the user and the team', () async {
    final users = StreamController<User?>();
    addTearDown(users.close);
    serverProfile(currentTeamId: 'teamA', memberships: {'teamA': 'admin'});
    when(authRepository.authStateChanges).thenAnswer((_) => users.stream);
    container.read(authProvider);
    users.add(firebaseUser);
    await pumpEventQueue();
    expect(container.read(currentTeamIdProvider), 'teamA');

    users.add(null);
    await pumpEventQueue();
    expect(state().status, AuthStatus.unauthenticated);
    expect(container.read(currentUserIdProvider), isNull);
    expect(container.read(currentTeamIdProvider), isNull);
    expect(container.read(isTeamAdminProvider), isFalse);
  });

  test('a profile that arrives after the session ended is dropped', () async {
    final users = StreamController<User?>();
    addTearDown(users.close);
    final profile = Completer<UserProfile?>();
    when(authRepository.authStateChanges).thenAnswer((_) => users.stream);
    when(
      authRepository.getCurrentUserProfile(),
    ).thenAnswer((_) => profile.future);
    container.read(authProvider);
    users.add(firebaseUser);
    await pumpEventQueue();

    when(authRepository.currentUser).thenReturn(null);
    users.add(null);
    await pumpEventQueue();
    profile.complete(
      UserProfile(
        id: 'alice',
        email: 'alice@x.org',
        currentTeamId: 'teamA',
        teamMemberships: const {'teamA': 'admin'},
        createdAt: DateTime(2026, 1, 1),
      ),
    );
    await pumpEventQueue();

    expect(state().status, AuthStatus.unauthenticated);
    expect(state().currentTeamId, isNull);
  });

  group('signOut', () {
    test('clears the user and the team', () async {
      await openInTeamA();
      await notifier().signOut();

      verify(authRepository.signOut()).called(1);
      expect(state().status, AuthStatus.unauthenticated);
      expect(state().userId, isNull);
      expect(state().currentTeamId, isNull);
      expect(state().teamMemberships, isEmpty);
    });

    // A state with no user would show the login screen to a person who is
    // still signed in.
    test('keeps the user if it fails', () async {
      await openInTeamA();
      when(
        authRepository.signOut(),
      ).thenAnswer((_) async => throw Exception('x'));
      await notifier().signOut();

      expect(state().status, AuthStatus.error);
      expect(
        state().errorMessage,
        'Sign out failed: An unexpected error occurred. Please try again.',
      );
      expect(state().userId, 'alice');
      expect(state().currentTeamId, 'teamA');
    });
  });

  // The rules trust only the claim in the token. If the app reads team data
  // before the new token arrives, every read is refused.
  group('the first team', () {
    Future<void> openWithNoTeam() async {
      serverProfile();
      await open();
      clearInteractions(authRepository);
      clearInteractions(authService);
    }

    void serverJoins() =>
        when(
          teamRepository.joinTeamByCode(
            inviteCode: anyNamed('inviteCode'),
            userId: anyNamed('userId'),
          ),
        ).thenAnswer((_) async {
          serverProfile(
            currentTeamId: 'teamB',
            memberships: {'teamB': 'member'},
          );
          return team('teamB');
        });

    test('joinTeam gets the new claim before it loads the team', () async {
      await openWithNoTeam();
      serverJoins();
      tokenLists({'teamB': 'member'});

      await notifier().joinTeam('CODE');

      verifyInOrder([
        teamRepository.joinTeamByCode(inviteCode: 'CODE', userId: 'alice'),
        authService.forceRefreshClaims(),
        authRepository.getCurrentUserProfile(),
      ]);
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    test('createTeam gets the new claim before it loads the team', () async {
      await openWithNoTeam();
      when(
        teamRepository.createTeam(
          name: anyNamed('name'),
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      ).thenAnswer((_) async {
        serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'admin'});
        return team('teamB');
      });
      tokenLists({'teamB': 'admin'});

      await notifier().createTeam('254');

      verifyInOrder([
        teamRepository.createTeam(name: '254', createdBy: 'alice'),
        authService.forceRefreshClaims(),
        authRepository.getCurrentUserProfile(),
      ]);
      expect(state().status, AuthStatus.authenticated);
      expect(container.read(isTeamAdminProvider), isTrue);
    });

    // The answer to the first try was lost on a bad network. Each new try said
    // "already a member", and the person could not get into the app.
    test('joinTeam opens the team if the person is in it already', () async {
      await openWithNoTeam();
      serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'member'});
      when(
        teamRepository.joinTeamByCode(
          inviteCode: anyNamed('inviteCode'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) async => throw const AuthExceptionAlreadyInTeam());

      await notifier().joinTeam('CODE');
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    test('joinTeam works if the token refresh fails', () async {
      await openWithNoTeam();
      serverJoins();
      when(
        authService.forceRefreshClaims(),
      ).thenAnswer((_) async => throw Exception('no network'));

      await notifier().joinTeam('CODE');
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    // testWidgets has a fake clock.
    testWidgets('joinTeam asks again if the claim is late', (tester) async {
      serverProfile();
      when(
        authRepository.authStateChanges,
      ).thenAnswer((_) => Stream.value(firebaseUser));
      container.read(authProvider);
      await tester.pump();
      clearInteractions(authRepository);
      serverJoins();
      tokenLists({});

      final joined = notifier().joinTeam('CODE');
      await tester.pump();
      verify(authService.forceRefreshClaims()).called(1);
      verifyNever(authRepository.getCurrentUserProfile());

      tokenLists({'teamB': 'member'});
      await tester.pump(const Duration(seconds: 1));
      await joined;
      verify(authService.forceRefreshClaims()).called(1);
      expect(state().currentTeamId, 'teamB');
    });

    // Without the user id, the app would show the login screen instead of the
    // team screen with the message.
    test('a refused code shows the reason and keeps the user', () async {
      await openWithNoTeam();
      when(
        teamRepository.joinTeamByCode(
          inviteCode: anyNamed('inviteCode'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) async => throw const AuthExceptionInvalidInviteCode());

      await notifier().joinTeam('NOPE');

      expect(state().status, AuthStatus.error);
      expect(state().errorMessage, 'Invalid invite code');
      expect(state().userId, 'alice');
      verifyNever(authService.forceRefreshClaims());
    });

    // The functions SDK gives a bare code as the message, and the token
    // refresh throws an error of its own.
    for (final error in [
      const AuthException('UNAVAILABLE'),
      FirebaseAuthException(code: 'network-request-failed'),
    ]) {
      test('no network shows plain words for ${error.runtimeType}', () async {
        await openWithNoTeam();
        when(
          teamRepository.joinTeamByCode(
            inviteCode: anyNamed('inviteCode'),
            userId: anyNamed('userId'),
          ),
        ).thenAnswer((_) async => throw error);
        when(
          teamRepository.createTeam(
            name: anyNamed('name'),
            createdBy: anyNamed('createdBy'),
            isMasterTeam: anyNamed('isMasterTeam'),
          ),
        ).thenAnswer((_) async => throw error);

        await notifier().joinTeam('CODE');
        expect(state().errorMessage, endsWith(noNetwork));
        expect(state().errorMessage, isNot(contains('network-request')));
        await notifier().createTeam('254');
        expect(state().errorMessage, endsWith(noNetwork));
        expect(state().errorMessage, isNot(contains('network-request')));
      });
    }

    test('a failed createTeam keeps the user', () async {
      await openWithNoTeam();
      when(
        teamRepository.createTeam(
          name: anyNamed('name'),
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      ).thenAnswer((_) async => throw const AuthException('Update the app'));

      await notifier().createTeam('254');

      expect(state().status, AuthStatus.error);
      expect(state().errorMessage, 'Update the app');
      expect(state().userId, 'alice');
    });
  });

  // The settings sheet lies over the dashboard. A loading or error status
  // replaces the dashboard, and the sheet closes with it.
  group('another team, from the settings sheet', () {
    late List<AuthStatus> seen;

    Future<void> openSettings() async {
      await openInTeamA();
      clearInteractions(authRepository);
      clearInteractions(authService);
      seen = [];
      container.listen(authProvider, (_, next) => seen.add(next.status));
    }

    void serverAnswers(Future<Team> Function() answer) {
      when(
        teamRepository.joinTeamByCode(
          inviteCode: anyNamed('inviteCode'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) => answer());
      when(
        teamRepository.createTeam(
          name: anyNamed('name'),
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      ).thenAnswer((_) => answer());
    }

    Future<Team> addsTeamB() async {
      serverProfile(
        currentTeamId: 'teamB',
        memberships: {'teamA': 'admin', 'teamB': 'member'},
      );
      return team('teamB');
    }

    for (final (name, call) in <(String, Future<void> Function())>[
      ('joinTeamInApp', () => notifier().joinTeamInApp('CODE')),
      ('createTeamInApp', () => notifier().createTeamInApp('254')),
    ]) {
      test('$name gets the new claim, then switches to the team', () async {
        await openSettings();
        serverAnswers(addsTeamB);
        tokenLists({'teamA': 'admin', 'teamB': 'member'});

        await call();

        verifyInOrder([
          authService.forceRefreshClaims(),
          authRepository.getCurrentUserProfile(),
          authRepository.updateCurrentTeamId('teamB'),
        ]);
        expect(state().currentTeamId, 'teamB');
        expect(state().teamMemberships, {'teamA': 'admin', 'teamB': 'member'});
        expect(seen.toSet(), {AuthStatus.authenticated});
      });

      // The server already added the person. A second create would make a
      // second team with the same number.
      test('$name works if the token refresh fails', () async {
        await openSettings();
        serverAnswers(addsTeamB);
        when(
          authService.forceRefreshClaims(),
        ).thenAnswer((_) async => throw Exception('no network'));

        await call();
        expect(state().currentTeamId, 'teamB');
        expect(state().teamMemberships.keys, containsAll(['teamA', 'teamB']));
      });

      test('$name throws on failure and changes nothing', () async {
        await openSettings();
        serverAnswers(() async => throw const AuthException('bad code'));

        await expectLater(call(), throwsA(isA<AuthException>()));
        expect(seen, isEmpty);
        expect(state().currentTeamId, 'teamA');
      });
    }

    // The server already added the person. A loading or error status here
    // would close the sheet, or even show the login screen.
    for (final (name, role, call)
        in <(String, String, Future<void> Function())>[
          ('joinTeamInApp', 'member', () => notifier().joinTeamInApp('CODE')),
          ('createTeamInApp', 'admin', () => notifier().createTeamInApp('254')),
        ]) {
      test('$name opens the team if the profile cannot be read', () async {
        await openSettings();
        serverAnswers(() async {
          when(
            authRepository.getCurrentUserProfile(),
          ).thenAnswer((_) async => throw firestoreError('unavailable'));
          return team('teamB');
        });
        tokenLists({'teamA': 'admin', 'teamB': role});

        await call();

        expect(seen.toSet(), {AuthStatus.authenticated});
        expect(state().userId, 'alice');
        expect(state().currentTeamId, 'teamB');
        expect(state().teamMemberships, {'teamA': 'admin', 'teamB': role});
      });
    }

    test('a tap on another team during a join wins', () async {
      await openSettings();
      final answer = Completer<Team>();
      serverAnswers(() => answer.future);
      when(
        teamRepository.getTeam('teamC'),
      ).thenAnswer((_) async => team('teamC'));

      final joined = notifier().joinTeamInApp('CODE');
      await notifier().switchTeam('teamC');
      clearInteractions(authRepository);
      serverProfile(
        currentTeamId: 'teamB',
        memberships: {'teamA': 'admin', 'teamB': 'member', 'teamC': 'member'},
      );
      tokenLists({'teamA': 'admin', 'teamB': 'member', 'teamC': 'member'});
      answer.complete(team('teamB'));
      await joined;

      expect(state().currentTeamId, 'teamC');
      expect(state().teamMemberships, contains('teamB'));
      // The server made teamB the active team, so a restart would open it.
      verify(authRepository.updateCurrentTeamId('teamC')).called(1);
      verifyNever(authRepository.updateCurrentTeamId('teamB'));
    });

    // The profile still names the old team if its read began before the tap.
    test('a slow profile does not undo a tap on another team', () async {
      await openSettings();
      serverAnswers(() async => team('teamB'));
      tokenLists({'teamB': 'member'});
      final profile = Completer<UserProfile?>();
      when(
        authRepository.getCurrentUserProfile(),
      ).thenAnswer((_) => profile.future);

      final joined = notifier().joinTeamInApp('CODE');
      await pumpEventQueue();
      await notifier().switchTeam('teamC');
      profile.complete(
        UserProfile(
          id: 'alice',
          email: 'alice@x.org',
          currentTeamId: 'teamA',
          teamMemberships: const {'teamA': 'admin', 'teamB': 'member'},
          createdAt: DateTime(2026, 1, 1),
        ),
      );
      await joined;

      expect(state().currentTeamId, 'teamC');
    });

    test('a sign-out during a join wins', () async {
      await openSettings();
      final answer = Completer<Team>();
      serverAnswers(() => answer.future);
      tokenLists({'teamB': 'member'});

      final joined = notifier().joinTeamInApp('CODE');
      await notifier().signOut();
      serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'member'});
      answer.complete(team('teamB'));
      await joined;

      expect(state().status, AuthStatus.unauthenticated);
      expect(state().currentTeamId, isNull);
      expect(state().teamMemberships, isEmpty);
    });

    test('a slow stale-token check does not hold up a join', () async {
      when(
        authService.refreshStaleClaims(any),
      ).thenAnswer((_) => Completer<void>().future);
      await openSettings();
      serverAnswers(addsTeamB);
      tokenLists({'teamB': 'member'});

      var done = false;
      unawaited(notifier().joinTeamInApp('CODE').then((_) => done = true));
      await pumpEventQueue();
      expect(done, isTrue);
    });
  });

  group('switchTeam', () {
    Future<void> openInTwoTeams() async {
      serverProfile(
        currentTeamId: 'teamA',
        memberships: {'teamA': 'admin', 'teamB': 'member'},
      );
      await open();
    }

    test('stores the team, and needs no new token', () async {
      await openInTwoTeams();
      expect(container.read(isTeamAdminProvider), isTrue);
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) async => team('teamB', isMasterTeam: true));

      await notifier().switchTeam('teamB');

      verify(authRepository.updateCurrentTeamId('teamB')).called(1);
      // The claim already lists every team of this person, and a refresh fails
      // without a network.
      verifyNever(authService.forceRefreshClaims());
      expect(state().status, AuthStatus.authenticated);
      expect(container.read(currentTeamIdProvider), 'teamB');
      expect(state().isMasterTeamMember, isTrue);
      // An admin of teamA is a plain member of teamB.
      expect(container.read(isTeamAdminProvider), isFalse);
    });

    // The refresh just after a join can fail, or the person joined on another
    // device. The rules then refuse the team until the token is new.
    test('gets a new token if the server refuses the team', () async {
      await openInTwoTeams();
      refuseUntilTheTokenIsNew('teamB');

      await notifier().switchTeam('teamB');
      expect(state().currentTeamId, 'teamB');
      verify(authService.forceRefreshClaims()).called(1);
    });

    // A refusal with a new token means that somebody removed this person.
    test('throws and stays in the old team if the server refuses', () async {
      await openInTwoTeams();
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) async => throw firestoreError('permission-denied'));

      await expectLater(
        notifier().switchTeam('teamB'),
        throwsA(isA<FirebaseException>()),
      );
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamA');
      verifyNever(authRepository.updateCurrentTeamId(any));
    });

    test('does not wait for the server to store the choice', () async {
      await openInTwoTeams();
      when(
        authRepository.updateCurrentTeamId(any),
      ).thenAnswer((_) => Completer<void>().future);

      unawaited(notifier().switchTeam('teamB'));
      await pumpEventQueue();
      expect(state().currentTeamId, 'teamB');
    });

    test('works offline, also for a team that is not on the device', () async {
      await openInTwoTeams();
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) async => throw firestoreError('unavailable'));

      await notifier().switchTeam('teamB');
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
      verify(authRepository.updateCurrentTeamId('teamB')).called(1);
    });

    // A captive portal can leave a read without any answer. testWidgets has a
    // fake clock.
    testWidgets('waits at most 5 seconds for the team', (tester) async {
      serverProfile(
        currentTeamId: 'teamA',
        memberships: {'teamA': 'admin', 'teamB': 'member'},
      );
      when(
        authRepository.authStateChanges,
      ).thenAnswer((_) => Stream.value(firebaseUser));
      container.read(authProvider);
      await tester.pump();
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) => Completer<Team?>().future);

      unawaited(notifier().switchTeam('teamB'));
      await tester.pump(const Duration(seconds: 5));
      expect(state().currentTeamId, 'teamB');
    });

    test('keeps the new team if the choice cannot be stored', () async {
      await openInTwoTeams();
      when(
        authRepository.updateCurrentTeamId(any),
      ).thenAnswer((_) async => throw firestoreError('permission-denied'));

      await notifier().switchTeam('teamB');
      await pumpEventQueue();
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    group('with a second tap before the first answer', () {
      late Map<String, Completer<Team?>> answers;

      Future<void> openInThreeTeams() async {
        serverProfile(
          currentTeamId: 'teamA',
          memberships: {'teamA': 'admin', 'teamB': 'member', 'teamC': 'member'},
        );
        await open();
        answers = {'teamB': Completer(), 'teamC': Completer()};
        for (final MapEntry(:key, :value) in answers.entries) {
          when(teamRepository.getTeam(key)).thenAnswer((_) => value.future);
        }
      }

      for (final order in [
        ['teamB', 'teamC'],
        ['teamC', 'teamB'],
      ]) {
        test('the last tap wins if ${order.first} answers first', () async {
          await openInThreeTeams();
          final first = notifier().switchTeam('teamB');
          final second = notifier().switchTeam('teamC');
          for (final id in order) {
            answers[id]!.complete(team(id));
            await pumpEventQueue();
          }
          await Future.wait([first, second]);

          expect(state().currentTeamId, 'teamC');
          // A restart must open the same team.
          verify(authRepository.updateCurrentTeamId('teamC')).called(1);
          verifyNever(authRepository.updateCurrentTeamId('teamB'));
        });
      }

      test('a refusal of the first team is not reported', () async {
        await openInThreeTeams();
        final first = notifier().switchTeam('teamB');
        final second = notifier().switchTeam('teamC');
        answers['teamB']!.completeError(firestoreError('permission-denied'));
        answers['teamC']!.complete(team('teamC'));

        await Future.wait([first, second]);
        expect(state().currentTeamId, 'teamC');
      });
    });

    // Otherwise a scout who keeps tapping never gets there.
    testWidgets('a second tap on the same team does not wait longer', (
      tester,
    ) async {
      serverProfile(
        currentTeamId: 'teamA',
        memberships: {'teamA': 'admin', 'teamB': 'member'},
      );
      when(
        authRepository.authStateChanges,
      ).thenAnswer((_) => Stream.value(firebaseUser));
      container.read(authProvider);
      await tester.pump();
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) => Completer<Team?>().future);

      unawaited(notifier().switchTeam('teamB'));
      await tester.pump(const Duration(seconds: 3));
      unawaited(notifier().switchTeam('teamB'));
      await tester.pump(const Duration(seconds: 2));
      expect(state().currentTeamId, 'teamB');

      await tester.pump(const Duration(seconds: 3));
      expect(state().currentTeamId, 'teamB');
      verify(authRepository.updateCurrentTeamId('teamB')).called(1);
    });

    test('a sign-out before the answer wins', () async {
      await openInTwoTeams();
      final answer = Completer<Team?>();
      when(teamRepository.getTeam('teamB')).thenAnswer((_) => answer.future);

      final switched = notifier().switchTeam('teamB');
      await notifier().signOut();
      answer.complete(team('teamB'));
      await switched;

      expect(state().status, AuthStatus.unauthenticated);
      expect(state().currentTeamId, isNull);
      verifyNever(authRepository.updateCurrentTeamId(any));
    });

    test('a restart that is still offline opens the new team', () async {
      final firestore = FakeFirebaseFirestore();
      final user = firestore.doc('users/alice');
      await user.set({
        'email': 'alice@x.org',
        'currentTeamId': 'teamA',
        'teamMemberships': {'teamA': 'admin', 'teamB': 'member'},
      });
      when(
        authService.authStateChanges,
      ).thenAnswer((_) => Stream.value(firebaseUser));
      when(authService.currentUser).thenReturn(firebaseUser);
      when(
        authService.getUserProfile('alice'),
      ).thenAnswer((_) async => UserProfile.fromFirestore(await user.get()));
      when(
        teamRepository.getTeam('teamB'),
      ).thenAnswer((_) async => throw firestoreError('unavailable'));

      Future<ProviderContainer> start() async {
        final app = ProviderContainer(
          overrides: [
            authServiceProvider.overrideWithValue(authService),
            authRepositoryProvider.overrideWithValue(
              _OfflineAuthRepository(
                authService: authService,
                firestore: firestore,
              ),
            ),
            teamRepositoryProvider.overrideWithValue(teamRepository),
          ],
        );
        addTearDown(app.dispose);
        app.read(authProvider);
        await pumpEventQueue();
        return app;
      }

      final app = await start();
      expect(app.read(currentTeamIdProvider), 'teamA');
      unawaited(app.read(authProvider.notifier).switchTeam('teamB'));
      await pumpEventQueue();

      final restarted = (await start()).read(authProvider);
      expect(restarted.status, AuthStatus.authenticated);
      expect(restarted.currentTeamId, 'teamB');
    });
  });

  // This runs from the settings sheet too, so it must not set a loading or an
  // error status.
  group('leaveTeam', () {
    late List<AuthStatus> seen;

    Future<void> openIn(Map<String, String> memberships) async {
      serverProfile(currentTeamId: 'teamA', memberships: memberships);
      await open();
      clearInteractions(authRepository);
      clearInteractions(authService);
      seen = [];
      container.listen(authProvider, (_, next) => seen.add(next.status));
    }

    test('opens another team, then gets a token without the old one', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      await notifier().leaveTeam('teamA');

      verifyInOrder([
        // After the leave, the server refuses each report that still waits.
        teamRepository.waitForUploads(),
        teamRepository.leaveTeam(teamId: 'teamA', userId: 'alice'),
        authRepository.updateCurrentTeamId('teamB'),
        authService.forceRefreshClaims(reconnect: false),
      ]);
      expect(state().currentTeamId, 'teamB');
      expect(state().teamMemberships, {'teamB': 'member'});
      expect(container.read(isTeamAdminProvider), isFalse);
      expect(seen.toSet(), {AuthStatus.authenticated});
    });

    void leaveAnswers(Future<void> Function() answer) => when(
      teamRepository.leaveTeam(
        teamId: anyNamed('teamId'),
        userId: anyNamed('userId'),
      ),
    ).thenAnswer((_) => answer());

    test('does not leave if a report cannot upload', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      when(
        teamRepository.waitForUploads(),
      ).thenAnswer((_) async => throw const AuthException('waiting'));

      await expectLater(
        notifier().leaveTeam('teamA'),
        throwsA(isA<AuthException>()),
      );
      verifyNever(
        teamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      );
    });

    // "Try again" sends the report again, and that needs the team.
    test('does not leave if the server refuses a report meanwhile', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      when(teamRepository.waitForUploads()).thenAnswer(
        (_) async => container
            .read(rejectedWritesProvider.notifier)
            .add(
              RejectedWrite(
                matchId: 'm1',
                kind: MatchWriteKind.create,
                message: 'x',
                retry: () {},
              ),
            ),
      );

      await expectLater(
        notifier().leaveTeam('teamA'),
        throwsA(isA<AuthException>()),
      );
      expect(state().currentTeamId, 'teamA');

      // The scout knows about that report now, so a second try goes ahead.
      when(teamRepository.waitForUploads()).thenAnswer((_) async {});
      await notifier().leaveTeam('teamA');
      expect(state().currentTeamId, 'teamB');
    });

    test('works if only the answer of the server is lost', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      leaveAnswers(() async {
        serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'member'});
        throw const AuthException('no answer');
      });

      await notifier().leaveTeam('teamA');
      expect(state().currentTeamId, 'teamB');
      expect(state().teamMemberships, {'teamB': 'member'});
    });

    // The profile on the device can be older than a join. It then does not list
    // the team, which looks like a leave that worked.
    test(
      'a failure offline is not a success because of an old profile',
      () async {
        await openIn({'teamA': 'admin', 'teamB': 'member'});
        leaveAnswers(() async => throw const AuthException('offline'));
        serverProfile(currentTeamId: 'teamB', memberships: {'teamB': 'member'});
        when(
          authRepository.getCurrentUserProfile(fromServer: true),
        ).thenAnswer((_) async => throw firestoreError('unavailable'));

        await expectLater(
          notifier().leaveTeam('teamA'),
          throwsA(isA<AuthException>()),
        );
        expect(state().currentTeamId, 'teamA');
      },
    );

    // The person joined teamC on another device.
    test('opens the team that the server chose', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      leaveAnswers(
        () async => serverProfile(
          currentTeamId: 'teamC',
          memberships: {'teamB': 'member', 'teamC': 'member'},
        ),
      );

      await notifier().leaveTeam('teamA');
      expect(state().currentTeamId, 'teamC');
      expect(state().teamMemberships.keys, ['teamB', 'teamC']);
      // On Windows, the old connection does not know teamC.
      verify(authService.forceRefreshClaims(reconnect: true)).called(1);
      verifyNever(authService.forceRefreshClaims(reconnect: false));
    });

    // The status is "needs a team" after the leave.
    test('a join that ends after it opens the new team', () async {
      await openIn({'teamA': 'member'});
      await notifier().leaveTeam('teamA');
      expect(state().status, AuthStatus.needsTeamSelection);

      await notifier().switchTeam('teamB');
      expect(state().status, AuthStatus.authenticated);
      expect(state().currentTeamId, 'teamB');
    });

    test('with no other team asks for a team', () async {
      await openIn({'teamA': 'member'});
      await notifier().leaveTeam('teamA');

      expect(state().status, AuthStatus.needsTeamSelection);
      // joinTeam and createTeam need the id.
      expect(state().userId, 'alice');
      expect(state().currentTeamId, isNull);
      expect(state().teamMemberships, isEmpty);
      verify(authService.forceRefreshClaims(reconnect: false)).called(1);
    });

    test('of a team that is not open keeps the open team', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      await notifier().leaveTeam('teamB');

      expect(state().currentTeamId, 'teamA');
      expect(state().teamMemberships, {'teamA': 'admin'});
      verifyNever(authRepository.updateCurrentTeamId(any));
    });

    test('works if the token refresh fails', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      when(
        authService.forceRefreshClaims(reconnect: false),
      ).thenAnswer((_) async => throw Exception('no network'));
      await notifier().leaveTeam('teamA');

      expect(state().currentTeamId, 'teamB');
    });

    test('throws and keeps the team if the server refuses', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      when(
        teamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) async => throw const AuthExceptionCannotLeaveTeam());

      await expectLater(
        notifier().leaveTeam('teamA'),
        throwsA(isA<AuthExceptionCannotLeaveTeam>()),
      );
      expect(seen, isEmpty);
      expect(state().currentTeamId, 'teamA');
      verifyNever(authService.forceRefreshClaims(reconnect: false));
    });

    // The same rules as for a leave: open another team, or ask for one.
    test(
      'deleteTeam sends the typed number, then opens another team',
      () async {
        await openIn({'teamA': 'admin', 'teamB': 'member'});
        await notifier().deleteTeam('teamA', typedNumber: '254');

        verifyInOrder([
          teamRepository.deleteTeam(teamId: 'teamA', typedNumber: '254'),
          authService.forceRefreshClaims(reconnect: false),
        ]);
        expect(state().currentTeamId, 'teamB');
        expect(state().teamMemberships, {'teamB': 'member'});
        expect(seen.toSet(), {AuthStatus.authenticated});
      },
    );

    test('a refused deleteTeam throws and keeps the team', () async {
      await openIn({'teamA': 'admin'});
      when(
        teamRepository.deleteTeam(
          teamId: anyNamed('teamId'),
          typedNumber: anyNamed('typedNumber'),
        ),
      ).thenAnswer((_) async => throw const AuthException('no'));

      await expectLater(
        notifier().deleteTeam('teamA', typedNumber: '254'),
        throwsA(isA<AuthException>()),
      );
      expect(seen, isEmpty);
      expect(state().currentTeamId, 'teamA');
    });

    test('a sign-out before the answer wins', () async {
      await openIn({'teamA': 'admin', 'teamB': 'member'});
      final answer = Completer<void>();
      when(
        teamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) => answer.future);
      final leaving = notifier().leaveTeam('teamA');
      await notifier().signOut();
      answer.complete();
      await leaving;

      expect(state().status, AuthStatus.unauthenticated);
      expect(state().currentTeamId, isNull);
    });
  });
}
