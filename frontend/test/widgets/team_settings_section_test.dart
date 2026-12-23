import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/data/models/team.dart';
import 'package:frontend/data/repositories/auth_repository.dart';
import 'package:frontend/data/repositories/team_repository.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/widgets/team_members_list.dart';
import 'package:frontend/presentation/widgets/team_settings_section.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'team_settings_section_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<TeamRepository>(),
  MockSpec<AuthService>(),
  MockSpec<AuthRepository>(),
  MockSpec<User>(),
])
void main() {
  late MockTeamRepository mockTeamRepository;
  late MockAuthService mockAuthService;
  late MockAuthRepository mockAuthRepository;

  Team team(String id, {String? code}) => Team(
        id: id,
        name: 'Team $id',
        inviteCode: code ?? 'CODE$id',
        createdBy: 'alice',
        createdAt: DateTime(2026, 1, 1),
        memberCount: 3,
      );

  setUp(() {
    mockTeamRepository = MockTeamRepository();
    mockAuthService = MockAuthService();
    mockAuthRepository = MockAuthRepository();
    when(mockAuthRepository.authStateChanges)
        .thenAnswer((_) => const Stream.empty());
    final mockUser = MockUser();
    when(mockUser.uid).thenReturn('alice');
    // _loadUserProfile runs mid-flow inside joinTeamInApp/createTeamInApp; it
    // must resolve userId to 'alice' (not null) via currentUser, matching
    // auth_provider_in_app_team_test.dart's pattern, so the switchTeam call
    // that follows isn't a no-op on a wiped userId.
    when(mockAuthRepository.currentUser).thenReturn(mockUser);
    when(mockAuthRepository.getCurrentUserProfile())
        .thenAnswer((_) async => null);
    when(mockAuthRepository.updateCurrentTeamId(any)).thenAnswer((_) async {});
    when(mockAuthService.forceRefreshClaims())
        .thenAnswer((_) async => {'teams': {'teamA': 'admin', 'teamB': 'member'}});
  });

  // Real authProvider + mocked repos; seed an authenticated two-team user.
  ProviderContainer authedContainer({String current = 'teamA'}) {
    final c = ProviderContainer(overrides: [
      teamRepositoryProvider.overrideWithValue(mockTeamRepository),
      authServiceProvider.overrideWithValue(mockAuthService),
      authRepositoryProvider.overrideWithValue(mockAuthRepository),
    ]);
    c.read(authProvider.notifier).state = c.read(authProvider).copyWith(
          status: AuthStatus.authenticated,
          userId: 'alice',
          currentTeamId: current,
          teamMemberships: {'teamA': 'admin', 'teamB': 'member'},
        );
    return c;
  }

  Widget wrap(ProviderContainer c) => UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: TeamSettingsSection()),
          ),
        ),
      );

  Future<void> grow(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('shows current team name, member count and invite code',
      (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA', code: 'ABC123'), team('teamB')]);

    await tester.pumpWidget(wrap(authedContainer()));
    await tester.pumpAndSettle();

    expect(find.text('Team teamA'), findsWidgets);
    expect(find.textContaining('ABC123'), findsOneWidget);
    // Active team teamA -> role 'admin', plus member count.
    expect(find.textContaining('Admin · 3 members'), findsOneWidget);
  });

  testWidgets('invite code is visible and Regenerate shows for an admin',
      (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA', code: 'ABC123')]);

    await tester.pumpWidget(wrap(authedContainer()));
    await tester.pumpAndSettle();

    expect(find.textContaining('ABC123'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'regenerate'), findsOneWidget);
  });

  testWidgets('Regenerate is hidden for a non-admin member', (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamB', code: 'ABC123')]);

    await tester.pumpWidget(wrap(authedContainer(current: 'teamB')));
    await tester.pumpAndSettle();

    // Active team teamB -> role 'member' -> not admin.
    expect(find.textContaining('ABC123'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'regenerate'), findsNothing);
  });

  testWidgets('tapping a non-active team switches the active team',
      (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA'), team('teamB')]);
    when(mockTeamRepository.getTeam('teamB'))
        .thenAnswer((_) async => team('teamB'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Team teamB'));
    await tester.pumpAndSettle();

    expect(c.read(authProvider).currentTeamId, 'teamB');
  });

  testWidgets('join with invite code calls the in-app join path',
      (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA')]);
    when(mockTeamRepository.joinTeamByCode(
      inviteCode: anyNamed('inviteCode'),
      userId: anyNamed('userId'),
    )).thenAnswer((_) async => team('teamB'));
    when(mockTeamRepository.getTeam('teamB'))
        .thenAnswer((_) async => team('teamB'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextField, 'invite code'), 'JOINME');
    await tester.tap(find.widgetWithText(FilledButton, 'join'));
    await tester.pumpAndSettle();

    verify(mockTeamRepository.joinTeamByCode(
            inviteCode: 'JOINME', userId: 'alice'))
        .called(1);
    expect(c.read(authProvider).currentTeamId, 'teamB');
  });

  testWidgets('a failed join shows an inline error, not a screen swap',
      (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA')]);
    when(mockTeamRepository.joinTeamByCode(
      inviteCode: anyNamed('inviteCode'),
      userId: anyNamed('userId'),
    )).thenThrow(Exception('invalid code'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextField, 'invite code'), 'NOPE');
    await tester.tap(find.widgetWithText(FilledButton, 'join'));
    await tester.pumpAndSettle();

    expect(find.textContaining('invalid code'), findsOneWidget);
    expect(c.read(authProvider).status, AuthStatus.authenticated);
  });

  testWidgets('a failed switch shows an inline error, not a screen swap',
      (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA'), team('teamB')]);
    when(mockTeamRepository.getTeam('teamB')).thenThrow(Exception('offline'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Team teamB'));
    await tester.pumpAndSettle();

    expect(find.textContaining('offline'), findsOneWidget);
    expect(c.read(authProvider).status, AuthStatus.authenticated);
    expect(c.read(authProvider).currentTeamId, 'teamA');
  });

  testWidgets('create rejects a non-numeric team name inline and does not '
      'call createTeam', (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA')]);

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextField, 'new team number'), 'Sushi Robotics');
    await tester.tap(find.widgetWithText(OutlinedButton, 'create'));
    await tester.pumpAndSettle();

    expect(find.text('Team number must be 1-5 digits'), findsOneWidget);
    verifyNever(mockTeamRepository.createTeam(
      name: anyNamed('name'),
      createdBy: anyNamed('createdBy'),
      isMasterTeam: anyNamed('isMasterTeam'),
    ));
  });

  testWidgets('create accepts a valid team number and calls createTeam',
      (tester) async {
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice'))
        .thenAnswer((_) async => [team('teamA')]);
    when(mockTeamRepository.createTeam(
      name: anyNamed('name'),
      createdBy: anyNamed('createdBy'),
      isMasterTeam: anyNamed('isMasterTeam'),
    )).thenAnswer((_) async => team('teamB'));
    when(mockTeamRepository.getTeam('teamB'))
        .thenAnswer((_) async => team('teamB'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.widgetWithText(TextField, 'new team number'), '254');
    await tester.tap(find.widgetWithText(OutlinedButton, 'create'));
    await tester.pumpAndSettle();

    expect(find.text('Team number must be 1-5 digits'), findsNothing);
    verify(mockTeamRepository.createTeam(
      name: '254', createdBy: 'alice', isMasterTeam: false,
    )).called(1);
  });

  group('manage members', () {
    const alice = TeamMember(
        userId: 'alice', role: 'admin', displayName: 'Alice', email: 'a@x.org');
    const sam = TeamMember(
        userId: 'sam', role: 'member', displayName: 'Sam', email: 'sam@x.org');
    const noName =
        TeamMember(userId: 'kim', role: 'member', email: 'kim@x.org');

    Future<void> openMembers(WidgetTester tester) async {
      await grow(tester);
      await tester.pumpWidget(wrap(authedContainer()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('manage members'));
      await tester.pumpAndSettle();
    }

    setUp(() {
      when(mockTeamRepository.getUserTeams('alice'))
          .thenAnswer((_) async => [team('teamA', code: 'OLDCODE1')]);
      when(mockTeamRepository.listMembers('teamA'))
          .thenAnswer((_) async => [alice, sam, noName]);
    });

    testWidgets('is hidden for a plain member, and asks the server nothing',
        (tester) async {
      await grow(tester);
      when(mockTeamRepository.getUserTeams('alice'))
          .thenAnswer((_) async => [team('teamB')]);
      await tester.pumpWidget(wrap(authedContainer(current: 'teamB')));
      await tester.pumpAndSettle();

      expect(find.text('manage members'), findsNothing);
      verifyNever(mockTeamRepository.listMembers(any));
    });

    testWidgets('loads names only when opened', (tester) async {
      await grow(tester);
      await tester.pumpWidget(wrap(authedContainer()));
      await tester.pumpAndSettle();
      verifyNever(mockTeamRepository.listMembers(any));

      await tester.tap(find.text('manage members'));
      await tester.pumpAndSettle();
      expect(find.text('Sam'), findsOneWidget);
      expect(find.text('Member · sam@x.org'), findsOneWidget);
      // No display name: the address is the title, and is not repeated.
      expect(find.text('kim@x.org'), findsOneWidget);
    });

    testWidgets('an admin has no remove button', (tester) async {
      await openMembers(tester);
      expect(find.byTooltip('Remove Alice'), findsNothing);
      expect(find.byTooltip('Remove Sam'), findsOneWidget);
      expect(find.byTooltip('Make Alice an admin'), findsNothing);
    });

    testWidgets('make admin says it is permanent, then shows the new role',
        (tester) async {
      await openMembers(tester);
      await tester.tap(find.byTooltip('Make Sam an admin'));
      await tester.pumpAndSettle();
      expect(find.text('make Sam an admin?'), findsOneWidget);
      expect(find.textContaining("You can't undo this"), findsOneWidget);
      verifyNever(mockTeamRepository.promoteMember(
          teamId: anyNamed('teamId'), userId: anyNamed('userId')));

      when(mockTeamRepository.listMembers('teamA')).thenAnswer((_) async => [
            alice,
            const TeamMember(
                userId: 'sam',
                role: 'admin',
                displayName: 'Sam',
                email: 'sam@x.org'),
            noName,
          ]);
      await tester.tap(find.widgetWithText(FilledButton, 'make admin'));
      await tester.pumpAndSettle();

      verify(mockTeamRepository.promoteMember(teamId: 'teamA', userId: 'sam'))
          .called(1);
      verifyNever(mockTeamRepository.removeMember(
          teamId: anyNamed('teamId'), userId: anyNamed('userId')));
      expect(find.text('Admin · sam@x.org'), findsOneWidget);
      expect(find.byTooltip('Remove Sam'), findsNothing);
      expect(find.byTooltip('Make Sam an admin'), findsNothing);
    });

    testWidgets('a failed promotion shows why', (tester) async {
      when(mockTeamRepository.promoteMember(
              teamId: anyNamed('teamId'), userId: anyNamed('userId')))
          .thenThrow(const AuthException('That person is not in this team'));
      await openMembers(tester);
      await tester.tap(find.byTooltip('Make Sam an admin'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'make admin'));
      await tester.pumpAndSettle();

      expect(find.text('That person is not in this team'), findsOneWidget);
      expect(find.text('Member · sam@x.org'), findsOneWidget);
    });

    testWidgets('a second tap does nothing while a change is in progress',
        (tester) async {
      final server = Completer<void>();
      when(mockTeamRepository.promoteMember(
              teamId: anyNamed('teamId'), userId: anyNamed('userId')))
          .thenAnswer((_) => server.future);
      await openMembers(tester);
      await tester.tap(find.byTooltip('Make Sam an admin'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'make admin'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.byTooltip('Make Sam an admin'), findsNothing);
      await tester.tap(find.byTooltip('Remove kim@x.org'));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(AlertDialog), findsNothing);

      server.complete();
      await tester.pumpAndSettle();
      expect(find.byTooltip('Make Sam an admin'), findsOneWidget);
    });

    testWidgets('remove asks first, then shows the new list and invite code',
        (tester) async {
      await openMembers(tester);
      await tester.tap(find.byTooltip('Remove Sam'));
      await tester.pumpAndSettle();
      expect(find.text('remove Sam?'), findsOneWidget);
      verifyNever(mockTeamRepository.removeMember(
          teamId: anyNamed('teamId'), userId: anyNamed('userId')));

      when(mockTeamRepository.listMembers('teamA'))
          .thenAnswer((_) async => [alice, noName]);
      when(mockTeamRepository.getUserTeams('alice'))
          .thenAnswer((_) async => [team('teamA', code: 'NEWCODE2')]);
      await tester.tap(find.widgetWithText(FilledButton, 'remove'));
      await tester.pumpAndSettle();

      verify(mockTeamRepository.removeMember(teamId: 'teamA', userId: 'sam'))
          .called(1);
      expect(find.text('Sam'), findsNothing);
      expect(find.text('kim@x.org'), findsOneWidget);
      expect(find.text('NEWCODE2'), findsOneWidget);
    });

    testWidgets('a long name fits a small phone with large text',
        (tester) async {
      const longName = 'Bartholomew Featherstonehaugh-Montgomery';
      when(mockTeamRepository.listMembers('teamA')).thenAnswer((_) async => [
            const TeamMember(
                userId: 'bart',
                role: 'member',
                displayName: longName,
                email: 'bartholomew.featherstonehaugh@students.example.org'),
          ]);
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: authedContainer(),
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: TeamMembersList(teamId: 'teamA'),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byTooltip('Remove $longName'));
      await tester.tap(find.byTooltip('Remove $longName'));
      await tester.pumpAndSettle();
      // A layout overflow fails the test by itself.
      expect(find.text('remove $longName?'), findsOneWidget);
      await tester.ensureVisible(find.text('cancel'));
      await tester.tap(find.text('cancel'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Make $longName an admin'));
      await tester.pumpAndSettle();
      expect(find.text('make $longName an admin?'), findsOneWidget);
    });

    testWidgets('cancel removes nobody', (tester) async {
      await openMembers(tester);
      await tester.tap(find.byTooltip('Remove Sam'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('cancel'));
      await tester.pumpAndSettle();
      verifyNever(mockTeamRepository.removeMember(
          teamId: anyNamed('teamId'), userId: anyNamed('userId')));
    });

    testWidgets('a failed removal shows why and keeps the person listed',
        (tester) async {
      when(mockTeamRepository.removeMember(
              teamId: anyNamed('teamId'), userId: anyNamed('userId')))
          .thenThrow(const AuthException("A team admin can't be removed"));
      await openMembers(tester);
      await tester.tap(find.byTooltip('Remove Sam'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'remove'));
      await tester.pumpAndSettle();

      expect(find.text("A team admin can't be removed"), findsOneWidget);
      expect(find.text('Sam'), findsOneWidget);
    });

    testWidgets('a failed load can be retried', (tester) async {
      when(mockTeamRepository.listMembers('teamA'))
          .thenAnswer((_) async => throw const AuthException('offline'));
      await openMembers(tester);
      expect(find.text("Couldn't load members"), findsOneWidget);

      when(mockTeamRepository.listMembers('teamA'))
          .thenAnswer((_) async => [alice, sam]);
      await tester.tap(find.text('retry'));
      await tester.pumpAndSettle();
      expect(find.text('Sam'), findsOneWidget);
    });
  });
}
