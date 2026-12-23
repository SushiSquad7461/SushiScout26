import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:frontend/data/models/team.dart';
import 'package:frontend/data/models/user_profile.dart';
import 'package:frontend/data/repositories/auth_repository.dart';
import 'package:frontend/data/repositories/team_repository.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';

import 'auth_provider_in_app_team_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<AuthService>(),
  MockSpec<AuthRepository>(),
  MockSpec<TeamRepository>(),
  MockSpec<User>(),
])
void main() {
  late ProviderContainer container;
  late MockAuthService mockAuthService;
  late MockAuthRepository mockAuthRepository;
  late MockTeamRepository mockTeamRepository;

  Team team(String id) => Team(
        id: id,
        name: 'Team $id',
        inviteCode: 'CODE$id',
        createdBy: 'alice',
        createdAt: DateTime(2026, 1, 1),
        memberCount: 3,
      );

  setUp(() {
    mockAuthService = MockAuthService();
    mockAuthRepository = MockAuthRepository();
    mockTeamRepository = MockTeamRepository();
    container = ProviderContainer(overrides: [
      authServiceProvider.overrideWithValue(mockAuthService),
      authRepositoryProvider.overrideWithValue(mockAuthRepository),
      teamRepositoryProvider.overrideWithValue(mockTeamRepository),
    ]);
    when(mockAuthRepository.authStateChanges)
        .thenAnswer((_) => const Stream.empty());
    final mockUser = MockUser();
    when(mockUser.uid).thenReturn('alice');
    when(mockAuthRepository.currentUser).thenReturn(mockUser);
    // _loadUserProfile runs mid-flow; keep it on a benign no-profile path so
    // it doesn't throw. (It won't overwrite our asserted currentTeamId because
    // switchTeam runs AFTER it.)
    when(mockAuthRepository.getCurrentUserProfile()).thenAnswer((_) async => null);
    when(mockAuthRepository.updateCurrentTeamId(any)).thenAnswer((_) async {});
    when(mockAuthService.forceRefreshClaims())
        .thenAnswer((_) async => {'teams': {'teamB': 'admin'}});
  });

  tearDown(() => container.dispose());

  void seedAuthed() {
    container.read(authProvider.notifier).state = container
        .read(authProvider)
        .copyWith(
          status: AuthStatus.authenticated,
          userId: 'alice',
          currentTeamId: 'teamA',
          teamMemberships: {'teamA': 'admin'},
        );
  }

  group('opening the app', () {
    // Another admin promoted this person, so their token is out of date.
    Future<void> open() async {
      when(mockAuthRepository.authStateChanges)
          .thenAnswer((_) => Stream.value(mockAuthRepository.currentUser));
      when(mockAuthRepository.getCurrentUserProfile())
          .thenAnswer((_) async => UserProfile(
                id: 'alice',
                email: 'alice@x.org',
                currentTeamId: 'teamA',
                teamMemberships: const {'teamA': 'admin'},
                createdAt: DateTime(2026, 1, 1),
                lastLoginAt: DateTime(2026, 1, 1),
              ));
      when(mockTeamRepository.getTeam('teamA'))
          .thenAnswer((_) async => team('teamA'));
      container.read(authProvider);
      await pumpEventQueue();
    }

    test('refreshes a token that has an old role', () async {
      await open();
      verify(mockAuthService.refreshStaleClaims({'teamA': 'admin'})).called(1);
      expect(container.read(isTeamAdminProvider), isTrue);
    });

    test('does not wait for a slow network, and neither does a join', () async {
      when(mockAuthService.refreshStaleClaims(any))
          .thenAnswer((_) => Completer<void>().future);
      await open();
      expect(container.read(authProvider).status, AuthStatus.authenticated);

      when(mockTeamRepository.joinTeamByCode(
        inviteCode: anyNamed('inviteCode'),
        userId: anyNamed('userId'),
      )).thenAnswer((_) async => team('teamB'));
      await container
          .read(authProvider.notifier)
          .joinTeamInApp('CODE')
          .timeout(const Duration(seconds: 2));
      expect(container.read(authProvider).currentTeamId, 'teamB');
    });

    test('works offline', () async {
      when(mockAuthService.refreshStaleClaims(any))
          .thenAnswer((_) async => throw Exception('no network'));
      await open();
      expect(container.read(authProvider).status, AuthStatus.authenticated);
    });
  });

  group('joinTeamInApp', () {
    test('joins, then auto-switches active team without ever going loading',
        () async {
      when(mockTeamRepository.joinTeamByCode(
        inviteCode: anyNamed('inviteCode'),
        userId: anyNamed('userId'),
      )).thenAnswer((_) async => team('teamB'));
      when(mockTeamRepository.getTeam('teamB'))
          .thenAnswer((_) async => team('teamB'));
      seedAuthed();

      final seen = <AuthStatus>[];
      container.listen(authProvider, (_, next) => seen.add(next.status));

      await container.read(authProvider.notifier).joinTeamInApp('CODE');

      verify(mockTeamRepository.joinTeamByCode(
              inviteCode: 'CODE', userId: 'alice'))
          .called(1);
      expect(container.read(authProvider).currentTeamId, 'teamB');
      expect(seen.contains(AuthStatus.loading), isFalse);
      expect(seen.contains(AuthStatus.error), isFalse);
    });

    test('rethrows on failure and leaves status authenticated', () async {
      when(mockTeamRepository.joinTeamByCode(
        inviteCode: anyNamed('inviteCode'),
        userId: anyNamed('userId'),
      )).thenThrow(Exception('bad code'));
      seedAuthed();

      await expectLater(
        container.read(authProvider.notifier).joinTeamInApp('NOPE'),
        throwsA(isA<Exception>()),
      );
      expect(container.read(authProvider).status, AuthStatus.authenticated);
    });
  });

  group('createTeamInApp', () {
    test('creates, then auto-switches active team without going loading',
        () async {
      when(mockTeamRepository.createTeam(
        name: anyNamed('name'),
        createdBy: anyNamed('createdBy'),
        isMasterTeam: anyNamed('isMasterTeam'),
      )).thenAnswer((_) async => team('teamB'));
      when(mockTeamRepository.getTeam('teamB'))
          .thenAnswer((_) async => team('teamB'));
      seedAuthed();

      final seen = <AuthStatus>[];
      container.listen(authProvider, (_, next) => seen.add(next.status));

      await container.read(authProvider.notifier).createTeamInApp('New Team');

      verify(mockTeamRepository.createTeam(
              name: 'New Team', createdBy: 'alice', isMasterTeam: false))
          .called(1);
      expect(container.read(authProvider).currentTeamId, 'teamB');
      expect(seen.contains(AuthStatus.loading), isFalse);
      expect(seen.contains(AuthStatus.error), isFalse);
    });
  });

  test('switchTeam rethrows on failure and does not set status = error',
      () async {
    when(mockTeamRepository.getTeam('teamB')).thenThrow(Exception('offline'));
    seedAuthed();

    await expectLater(
      container.read(authProvider.notifier).switchTeam('teamB'),
      throwsA(isA<Exception>()),
    );
    expect(container.read(authProvider).status, AuthStatus.authenticated);
    expect(container.read(authProvider).currentTeamId, 'teamA');
  });
}
