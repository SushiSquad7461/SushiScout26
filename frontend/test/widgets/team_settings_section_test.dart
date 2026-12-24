import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/data/models/team.dart';
import 'package:frontend/data/repositories/auth_repository.dart';
import 'package:frontend/data/repositories/rejected_writes.dart';
import 'package:frontend/data/repositories/team_repository.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/widgets/team_members_list.dart';
import 'package:frontend/presentation/widgets/team_settings_section.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'team_settings_section_test.mocks.dart';

extension on Team {
  Team ownedBy(String ownerId) => Team(
    id: id,
    name: name,
    inviteCode: inviteCode,
    createdBy: createdBy,
    ownerId: ownerId,
    createdAt: createdAt,
    memberCount: memberCount,
  );
}

@GenerateNiceMocks([
  MockSpec<TeamRepository>(),
  MockSpec<AuthService>(),
  MockSpec<AuthRepository>(),
  MockSpec<User>(),
])
void main() {
  const noNetwork =
      'Network connection error. Please check your internet and try again.';
  late MockTeamRepository mockTeamRepository;
  late MockAuthService mockAuthService;
  late MockAuthRepository mockAuthRepository;

  Team team(String id, {String? code, int memberCount = 3}) => Team(
    id: id,
    name: 'Team $id',
    inviteCode: code ?? 'CODE$id',
    createdBy: 'alice',
    createdAt: DateTime(2026, 1, 1),
    memberCount: memberCount,
  );

  setUp(() {
    mockTeamRepository = MockTeamRepository();
    mockAuthService = MockAuthService();
    mockAuthRepository = MockAuthRepository();
    when(
      mockAuthRepository.authStateChanges,
    ).thenAnswer((_) => const Stream.empty());
    final mockUser = MockUser();
    when(mockUser.uid).thenReturn('alice');
    // _loadUserProfile runs mid-flow inside joinTeamInApp/createTeamInApp; it
    // must resolve userId to 'alice' (not null) via currentUser, matching
    // auth_provider_in_app_team_test.dart's pattern, so the switchTeam call
    // that follows isn't a no-op on a wiped userId.
    when(mockAuthRepository.currentUser).thenReturn(mockUser);
    when(
      mockAuthRepository.getCurrentUserProfile(),
    ).thenAnswer((_) async => null);
    when(mockAuthRepository.updateCurrentTeamId(any)).thenAnswer((_) async {});
    when(mockAuthService.forceRefreshClaims()).thenAnswer(
      (_) async => {
        'teams': {'teamA': 'admin', 'teamB': 'member'},
      },
    );
  });

  // Real authProvider + mocked repos; seed an authenticated two-team user.
  ProviderContainer authedContainer({
    String current = 'teamA',
    String roleInB = 'member',
  }) {
    final c = ProviderContainer(
      overrides: [
        teamRepositoryProvider.overrideWithValue(mockTeamRepository),
        authServiceProvider.overrideWithValue(mockAuthService),
        authRepositoryProvider.overrideWithValue(mockAuthRepository),
      ],
    );
    addTearDown(c.dispose);
    c.read(authProvider.notifier).state = c
        .read(authProvider)
        .copyWith(
          status: AuthStatus.authenticated,
          userId: 'alice',
          currentTeamId: current,
          teamMemberships: {'teamA': 'admin', 'teamB': roleInB},
        );
    return c;
  }

  Widget wrap(ProviderContainer c) => UncontrolledProviderScope(
    container: c,
    child: const MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: TeamSettingsSection())),
    ),
  );

  Future<void> grow(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('counts one person as "1 member"', (tester) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA', memberCount: 1), team('teamB')]);

    await tester.pumpWidget(wrap(authedContainer()));
    await tester.pumpAndSettle();

    expect(find.text('Owner · 1 member'), findsOneWidget);
    expect(find.text('1 member'), findsOneWidget);
  });

  testWidgets('shows current team name, member count and invite code', (
    tester,
  ) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA', code: 'ABC123'), team('teamB')]);

    await tester.pumpWidget(wrap(authedContainer()));
    await tester.pumpAndSettle();

    expect(find.text('Team teamA'), findsWidgets);
    expect(find.textContaining('ABC123'), findsOneWidget);
    // alice created teamA, so she owns it.
    expect(find.text('Owner · 3 members'), findsOneWidget);
  });

  testWidgets('copy puts the code of the active team on the clipboard', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await grow(tester);
    when(mockTeamRepository.getUserTeams('alice')).thenAnswer(
      (_) async => [
        team('teamA', code: 'AAAA1111'),
        team('teamB', code: 'BBBB2222'),
      ],
    );
    await tester.pumpWidget(wrap(authedContainer(current: 'teamB')));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Copy invite code'));
    await tester.pumpAndSettle();

    expect(copied, 'BBBB2222');
  });

  group('regenerate', () {
    // The old code stops working at once, so a stray tap must not do it.
    testWidgets('asks first, and cancel keeps the code', (tester) async {
      await grow(tester);
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamA', code: 'OLDCODE1')]);
      await tester.pumpWidget(wrap(authedContainer()));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(TextButton, 'regenerate'));
      await tester.pumpAndSettle();
      expect(find.text('regenerate invite code?'), findsOneWidget);
      await tester.tap(find.text('cancel'));
      await tester.pumpAndSettle();

      verifyNever(
        mockTeamRepository.regenerateInviteCode(
          teamId: anyNamed('teamId'),
          requestingUserId: anyNamed('requestingUserId'),
        ),
      );
      expect(find.text('OLDCODE1'), findsOneWidget);
    });

    testWidgets('changes the active team, then shows its new code', (
      tester,
    ) async {
      await grow(tester);
      var code = 'OLDCODE1';
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamB'), team('teamA', code: code)]);
      when(
        mockTeamRepository.regenerateInviteCode(
          teamId: 'teamA',
          requestingUserId: 'alice',
        ),
      ).thenAnswer((_) async => code = 'NEWCODE2');
      await tester.pumpWidget(wrap(authedContainer()));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(TextButton, 'regenerate'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'regenerate'));
      await tester.pumpAndSettle();

      expect(find.text('NEWCODE2'), findsOneWidget);
      expect(find.text('OLDCODE1'), findsNothing);
    });

    testWidgets('a refusal shows why, and can be tried again', (tester) async {
      await grow(tester);
      const reason = 'Only a team admin can regenerate the invite code';
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamA', code: 'OLDCODE1')]);
      when(
        mockTeamRepository.regenerateInviteCode(
          teamId: anyNamed('teamId'),
          requestingUserId: anyNamed('requestingUserId'),
        ),
      ).thenAnswer((_) async => throw const AuthException(reason));
      await tester.pumpWidget(wrap(authedContainer()));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(TextButton, 'regenerate'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'regenerate'));
      await tester.pumpAndSettle();

      expect(find.text(reason), findsOneWidget);
      expect(find.text('OLDCODE1'), findsOneWidget);
      final button = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'regenerate'),
      );
      expect(button.onPressed, isNotNull);
    });
  });

  group('leave', () {
    final leave = find.widgetWithText(TextButton, 'leave team');
    final confirm = find.widgetWithText(FilledButton, 'leave');

    /// Opens the settings of alice over a home screen. She owns teamA, and is a
    /// member of teamB, which kim owns.
    Future<ProviderContainer> open(
      WidgetTester tester, {
      String current = 'teamB',
      Map<String, String>? memberships,
    }) async {
      await grow(tester);
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamA'), team('teamB').ownedBy('kim')]);
      final c = authedContainer(current: current);
      if (memberships != null) {
        c.read(authProvider.notifier).state = c
            .read(authProvider)
            .copyWith(teamMemberships: memberships);
      }
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: SingleChildScrollView(child: TeamSettingsSection()),
                    ),
                  ),
                ),
                child: const Text('home'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('home'));
      await tester.pumpAndSettle();
      return c;
    }

    void verifyLeft(Object times) {
      final call = verify(
        mockTeamRepository.leaveTeam(teamId: 'teamB', userId: 'alice'),
      );
      call.called(times);
    }

    testWidgets('asks first, and cancel stays in the team', (tester) async {
      final c = await open(tester);
      await tester.tap(leave);
      await tester.pumpAndSettle();
      expect(find.text('leave Team teamB?'), findsOneWidget);
      await tester.tap(find.text('cancel'));
      await tester.pumpAndSettle();

      verifyNever(
        mockTeamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      );
      expect(c.read(currentTeamIdProvider), 'teamB');
    });

    testWidgets('leaves, and opens another team', (tester) async {
      final c = await open(tester);
      await tester.tap(leave);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();

      verifyLeft(1);
      expect(c.read(currentTeamIdProvider), 'teamA');
      expect(find.byType(TeamSettingsSection), findsOneWidget);
    });

    // The team screen is below the settings. It must be in front.
    testWidgets('closes the settings after the last team', (tester) async {
      final c = await open(tester, memberships: {'teamB': 'member'});
      await tester.tap(leave);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();

      expect(c.read(authProvider).needsTeam, isTrue);
      expect(find.byType(TeamSettingsSection), findsNothing);
      expect(find.text('home'), findsOneWidget);
    });

    testWidgets('a refusal shows why, and can be tried again', (tester) async {
      when(
        mockTeamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) async => throw const AuthException('Still uploading.'));
      final c = await open(tester);
      await tester.tap(leave);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();

      expect(find.text('Still uploading.'), findsOneWidget);
      expect(c.read(currentTeamIdProvider), 'teamB');
      expect(tester.widget<TextButton>(leave).onPressed, isNotNull);
    });

    testWidgets('a second tap does not leave twice', (tester) async {
      final answer = Completer<void>();
      when(
        mockTeamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) => answer.future);
      await open(tester);
      await tester.tap(leave);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      // Not pumpAndSettle: the progress dialog never settles.
      await tester.pump(const Duration(seconds: 1));

      final busy = find.widgetWithText(TextButton, 'leaving…');
      expect(tester.widget<TextButton>(busy).onPressed, isNull);
      answer.complete();
      await tester.pumpAndSettle();
      verifyLeft(1);
    });

    // A report for the old team would be refused, and the scout loses it.
    testWidgets('nothing else can start until the server answers', (
      tester,
    ) async {
      final answer = Completer<void>();
      when(
        mockTeamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) => answer.future);
      await open(tester);
      await tester.tap(leave);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('take a moment'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.tapAt(const Offset(5, 5));
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('take a moment'), findsOneWidget);

      answer.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('take a moment'), findsNothing);
      expect(find.byType(TeamSettingsSection), findsOneWidget);
    });

    // On a captive portal, a delete can wait for minutes.
    testWidgets('a slow answer says that the app can be closed', (
      tester,
    ) async {
      final answer = Completer<void>();
      when(
        mockTeamRepository.leaveTeam(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) => answer.future);
      await open(tester);
      await tester.tap(leave);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pump();
      await tester.pump(const Duration(seconds: 25));
      expect(find.textContaining('close the app'), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      expect(find.textContaining('close the app'), findsOneWidget);

      answer.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('close the app'), findsNothing);
    });

    // The app holds the only copy of a save that the server refused.
    testWidgets('warns about reports that were not saved', (tester) async {
      final c = await open(tester);
      c
          .read(rejectedWritesProvider.notifier)
          .add(
            RejectedWrite(
              matchId: 'm1',
              kind: MatchWriteKind.create,
              message: 'x',
              retry: () {},
            ),
          );
      await tester.tap(leave);
      await tester.pumpAndSettle();
      expect(find.textContaining('1 report was not saved'), findsOneWidget);
    });

    group('delete team', () {
      final delete = find.widgetWithText(TextButton, 'delete team');
      final confirmDelete = find.widgetWithText(FilledButton, 'delete forever');
      final number = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );

      void verifyNothingDeleted() => verifyNever(
        mockTeamRepository.deleteTeam(
          teamId: anyNamed('teamId'),
          typedNumber: anyNamed('typedNumber'),
        ),
      );

      testWidgets('only the owner has the button', (tester) async {
        await open(tester, memberships: {'teamA': 'admin', 'teamB': 'admin'});
        expect(delete, findsNothing);
      });

      testWidgets('needs the exact team number', (tester) async {
        final c = await open(tester, current: 'teamA');
        await tester.tap(delete);
        await tester.pumpAndSettle();
        expect(find.text('delete Team teamA?'), findsOneWidget);
        expect(tester.widget<FilledButton>(confirmDelete).onPressed, isNull);

        for (final typed in ['Team', 'Team teamB', 'Team teamAA']) {
          await tester.enterText(number, typed);
          await tester.pump();
          expect(tester.widget<FilledButton>(confirmDelete).onPressed, isNull);
          // The enter key must not go around the button.
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.pumpAndSettle();
        }
        expect(find.byType(AlertDialog), findsOneWidget);
        verifyNothingDeleted();

        await tester.enterText(number, ' Team teamA ');
        await tester.pump();
        await tester.tap(confirmDelete);
        await tester.pumpAndSettle();
        verify(
          mockTeamRepository.deleteTeam(
            teamId: 'teamA',
            typedNumber: 'Team teamA',
          ),
        ).called(1);
        expect(c.read(currentTeamIdProvider), 'teamB');
      });

      testWidgets('cancel deletes nothing', (tester) async {
        final c = await open(tester, current: 'teamA');
        await tester.tap(delete);
        await tester.pumpAndSettle();
        await tester.enterText(number, 'Team teamA');
        await tester.pump();
        await tester.tap(find.text('cancel'));
        await tester.pumpAndSettle();

        verifyNothingDeleted();
        expect(c.read(currentTeamIdProvider), 'teamA');
      });

      testWidgets('closes the settings after the last team', (tester) async {
        await open(tester, current: 'teamA', memberships: {'teamA': 'admin'});
        await tester.tap(delete);
        await tester.pumpAndSettle();
        await tester.enterText(number, 'Team teamA');
        await tester.pump();
        await tester.tap(confirmDelete);
        await tester.pumpAndSettle();
        expect(find.byType(TeamSettingsSection), findsNothing);
      });

      testWidgets('a failure shows why, and can be tried again', (
        tester,
      ) async {
        when(
          mockTeamRepository.deleteTeam(
            teamId: anyNamed('teamId'),
            typedNumber: anyNamed('typedNumber'),
          ),
        ).thenAnswer((_) async => throw const AuthException('Try again.'));
        final c = await open(tester, current: 'teamA');
        await tester.tap(delete);
        await tester.pumpAndSettle();
        await tester.enterText(number, 'Team teamA');
        await tester.pump();
        await tester.tap(confirmDelete);
        await tester.pumpAndSettle();

        expect(find.text('Try again.'), findsOneWidget);
        expect(c.read(currentTeamIdProvider), 'teamA');
        expect(tester.widget<TextButton>(delete).onPressed, isNotNull);
      });
    });

    testWidgets('the owner is told to transfer the team first', (tester) async {
      await open(tester, current: 'teamA');
      expect(leave, findsNothing);
      expect(find.textContaining('transfer it'), findsOneWidget);
    });
  });

  group('a team switch during regenerate', () {
    const reason = 'The team is busy. Try again in a moment.';
    final regenerate = find.widgetWithText(TextButton, 'regenerate');
    final confirm = find.widgetWithText(FilledButton, 'regenerate');
    late Completer<String> newCode;
    late Completer<Team?> teamB;
    late ProviderContainer container;

    // Spinners never settle, so pump a fixed time.
    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    /// An admin of both teams, with teamA active.
    Future<void> open(WidgetTester tester) async {
      await grow(tester);
      newCode = Completer();
      teamB = Completer();
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamA'), team('teamB')]);
      when(mockTeamRepository.getTeam('teamB')).thenAnswer((_) => teamB.future);
      when(
        mockTeamRepository.regenerateInviteCode(
          teamId: 'teamA',
          requestingUserId: 'alice',
        ),
      ).thenAnswer((_) => newCode.future);
      container = authedContainer(roleInB: 'admin');
      await tester.pumpWidget(wrap(container));
      await settle(tester);
    }

    Future<void> startRegenerate(WidgetTester tester) async {
      await tester.tap(regenerate);
      await settle(tester);
      await tester.tap(confirm);
      await settle(tester);
      expect(find.text('regenerating…'), findsOneWidget);
    }

    Future<void> switchToTeamB(WidgetTester tester) async {
      await tester.tap(find.text('Team teamB'));
      teamB.complete(team('teamB'));
      await settle(tester);
      expect(container.read(currentTeamIdProvider), 'teamB');
    }

    testWidgets('leaves the button of the new team usable', (tester) async {
      await open(tester);
      await startRegenerate(tester);
      await switchToTeamB(tester);

      expect(tester.widget<TextButton>(regenerate).onPressed, isNotNull);
    });

    testWidgets('hides a later refusal for the old team', (tester) async {
      await open(tester);
      await startRegenerate(tester);
      await switchToTeamB(tester);
      newCode.completeError(const AuthException(reason));
      await settle(tester);

      expect(find.text(reason), findsNothing);
    });

    testWidgets('removes the error of the old team', (tester) async {
      await open(tester);
      await startRegenerate(tester);
      await tester.tap(find.text('Team teamB'));
      newCode.completeError(const AuthException(reason));
      await settle(tester);
      expect(find.text(reason), findsOneWidget);

      teamB.complete(team('teamB'));
      await settle(tester);
      expect(container.read(currentTeamIdProvider), 'teamB');
      expect(find.text(reason), findsNothing);
    });

    testWidgets('keeps the new team busy when the old one ends', (
      tester,
    ) async {
      await open(tester);
      when(
        mockTeamRepository.regenerateInviteCode(
          teamId: 'teamB',
          requestingUserId: 'alice',
        ),
      ).thenAnswer((_) => Completer<String>().future);
      await startRegenerate(tester);
      await switchToTeamB(tester);
      await startRegenerate(tester);
      newCode.complete('NEWCODE2');
      await settle(tester);

      expect(find.text('regenerating…'), findsOneWidget);
    });

    // The old code stops working at once, and the admin now sees teamB.
    testWidgets('drops a request that nobody confirmed yet', (tester) async {
      await open(tester);
      await tester.tap(find.text('Team teamB'));
      await tester.pump();
      await tester.tap(regenerate);
      await settle(tester);
      teamB.complete(team('teamB'));
      await settle(tester);
      expect(container.read(currentTeamIdProvider), 'teamB');
      await tester.tap(confirm);
      await settle(tester);

      verifyNever(
        mockTeamRepository.regenerateInviteCode(
          teamId: anyNamed('teamId'),
          requestingUserId: anyNamed('requestingUserId'),
        ),
      );
      expect(tester.widget<TextButton>(regenerate).onPressed, isNotNull);
    });
  });

  testWidgets('Regenerate is hidden for a non-admin member', (tester) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamB', code: 'ABC123')]);

    await tester.pumpWidget(wrap(authedContainer(current: 'teamB')));
    await tester.pumpAndSettle();

    // Active team teamB -> role 'member' -> not admin.
    expect(find.textContaining('ABC123'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'regenerate'), findsNothing);
  });

  testWidgets('tapping a non-active team switches the active team', (
    tester,
  ) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA'), team('teamB')]);
    when(
      mockTeamRepository.getTeam('teamB'),
    ).thenAnswer((_) async => team('teamB'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Team teamB'));
    await tester.pumpAndSettle();

    expect(c.read(authProvider).currentTeamId, 'teamB');
    // Stored too, so that a restart opens the same team.
    verify(mockAuthRepository.updateCurrentTeamId('teamB')).called(1);
  });

  testWidgets('join with invite code calls the in-app join path', (
    tester,
  ) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA')]);
    when(
      mockTeamRepository.joinTeamByCode(
        inviteCode: anyNamed('inviteCode'),
        userId: anyNamed('userId'),
      ),
    ).thenAnswer((_) async => team('teamB'));
    when(
      mockTeamRepository.getTeam('teamB'),
    ).thenAnswer((_) async => team('teamB'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    // The server does not remove spaces from the code, so the app must.
    await tester.enterText(
      find.widgetWithText(TextField, 'invite code'),
      ' JOIN ME ',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'join'));
    await tester.pumpAndSettle();

    verify(
      mockTeamRepository.joinTeamByCode(inviteCode: 'JOINME', userId: 'alice'),
    ).called(1);
    expect(c.read(authProvider).currentTeamId, 'teamB');
  });

  testWidgets('a failed join shows an inline error, not a screen swap', (
    tester,
  ) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA')]);
    when(
      mockTeamRepository.joinTeamByCode(
        inviteCode: anyNamed('inviteCode'),
        userId: anyNamed('userId'),
      ),
    ).thenThrow(const AuthExceptionInvalidInviteCode());

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'invite code'),
      'NOPE',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'join'));
    await tester.pumpAndSettle();

    // An exact match, so no exception name is in front of it.
    expect(find.text('Invalid invite code'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'join'), findsOneWidget);
    expect(c.read(authProvider).status, AuthStatus.authenticated);
  });

  // With no network, the functions SDK gives a bare code as the message.
  for (final code in ['UNAVAILABLE', 'unavailable']) {
    testWidgets('a failed create shows plain words for "$code"', (
      tester,
    ) async {
      await grow(tester);
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamA')]);
      when(
        mockTeamRepository.createTeam(
          name: anyNamed('name'),
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      ).thenAnswer((_) async => throw AuthException(code));
      await tester.pumpWidget(wrap(authedContainer()));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.widgetWithText(TextField, 'new team number'),
        '254',
      );
      await tester.tap(find.widgetWithText(OutlinedButton, 'create'));
      await tester.pumpAndSettle();

      expect(find.text(noNetwork), findsOneWidget);
    });
  }

  testWidgets('a failed switch shows an inline error, not a screen swap', (
    tester,
  ) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA'), team('teamB')]);
    when(mockTeamRepository.getTeam('teamB')).thenAnswer(
      (_) async => throw FirebaseException(
        plugin: 'cloud_firestore',
        code: 'permission-denied',
      ),
    );

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Team teamB'));
    await tester.pumpAndSettle();

    expect(
      find.text("You don't have permission to perform this action."),
      findsOneWidget,
    );
    expect(c.read(authProvider).status, AuthStatus.authenticated);
    expect(c.read(authProvider).currentTeamId, 'teamA');
  });

  testWidgets('create rejects a non-numeric team name inline and does not '
      'call createTeam', (tester) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA')]);

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'new team number'),
      'Sushi Robotics',
    );
    await tester.tap(find.widgetWithText(OutlinedButton, 'create'));
    await tester.pumpAndSettle();

    expect(find.text('Team number must be 1-5 digits'), findsOneWidget);
    verifyNever(
      mockTeamRepository.createTeam(
        name: anyNamed('name'),
        createdBy: anyNamed('createdBy'),
        isMasterTeam: anyNamed('isMasterTeam'),
      ),
    );
  });

  testWidgets('create accepts a valid team number and calls createTeam', (
    tester,
  ) async {
    await grow(tester);
    when(
      mockTeamRepository.getUserTeams('alice'),
    ).thenAnswer((_) async => [team('teamA')]);
    when(
      mockTeamRepository.createTeam(
        name: anyNamed('name'),
        createdBy: anyNamed('createdBy'),
        isMasterTeam: anyNamed('isMasterTeam'),
      ),
    ).thenAnswer((_) async => team('teamB'));
    when(
      mockTeamRepository.getTeam('teamB'),
    ).thenAnswer((_) async => team('teamB'));

    final c = authedContainer(current: 'teamA');
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'new team number'),
      '254',
    );
    await tester.tap(find.widgetWithText(OutlinedButton, 'create'));
    await tester.pumpAndSettle();

    expect(find.text('Team number must be 1-5 digits'), findsNothing);
    verify(
      mockTeamRepository.createTeam(
        name: '254',
        createdBy: 'alice',
        isMasterTeam: false,
      ),
    ).called(1);
    expect(c.read(authProvider).currentTeamId, 'teamB');
  });

  group('manage members', () {
    const alice = TeamMember(
      userId: 'alice',
      role: 'admin',
      displayName: 'Alice',
      email: 'a@x.org',
    );
    const dana = TeamMember(
      userId: 'dana',
      role: 'admin',
      displayName: 'Dana',
      email: 'dana@x.org',
    );
    const sam = TeamMember(
      userId: 'sam',
      role: 'member',
      displayName: 'Sam',
      email: 'sam@x.org',
    );
    const noName = TeamMember(
      userId: 'kim',
      role: 'member',
      email: 'kim@x.org',
    );

    /// The signed-in user is always alice.
    void serve({
      List<TeamMember> members = const [alice, dana, sam, noName],
      String owner = 'alice',
      String code = 'OLDCODE1',
    }) {
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamA', code: code).ownedBy(owner)]);
      when(
        mockTeamRepository.listMembers('teamA'),
      ).thenAnswer((_) async => members);
    }

    Future<void> openMembers(WidgetTester tester) async {
      await grow(tester);
      await tester.pumpWidget(wrap(authedContainer()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('manage members'));
      await tester.pumpAndSettle();
    }

    Future<List<String>> menuOf(WidgetTester tester, String name) async {
      await tester.tap(find.byTooltip('Manage $name'));
      await tester.pumpAndSettle();
      return [
        for (final text in tester.widgetList<Text>(
          find.descendant(
            of: find.byWidgetPredicate((w) => w is PopupMenuItem),
            matching: find.byType(Text),
          ),
        ))
          text.data!,
      ];
    }

    Future<void> choose(WidgetTester tester, String name, String action) async {
      await menuOf(tester, name);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }

    Future<void> confirm(WidgetTester tester, String button) async {
      await tester.tap(find.widgetWithText(FilledButton, button));
      await tester.pumpAndSettle();
    }

    setUp(serve);

    testWidgets('is hidden for a plain member, and asks the server nothing', (
      tester,
    ) async {
      await grow(tester);
      when(
        mockTeamRepository.getUserTeams('alice'),
      ).thenAnswer((_) async => [team('teamB').ownedBy('dana')]);
      await tester.pumpWidget(wrap(authedContainer(current: 'teamB')));
      await tester.pumpAndSettle();

      expect(find.text('Member · 3 members'), findsOneWidget);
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

    testWidgets('the owner can manage everybody else', (tester) async {
      await openMembers(tester);
      expect(find.text('Owner · 3 members'), findsOneWidget);
      expect(find.text('Owner · a@x.org'), findsOneWidget);
      expect(find.byTooltip('Manage Alice'), findsNothing);
      expect(await menuOf(tester, 'Sam'), [
        'make admin',
        'transfer ownership',
        'remove from team',
      ]);
      await tester.tapAt(Offset.zero); // close the menu
      await tester.pumpAndSettle();
      expect(await menuOf(tester, 'Dana'), [
        'make regular member',
        'transfer ownership',
        'remove from team',
      ]);
    });

    testWidgets('an admin can only remove members', (tester) async {
      serve(owner: 'dana');
      await openMembers(tester);
      expect(find.text('Admin · 3 members'), findsOneWidget);
      // The owner comes first, above the other admins.
      expect(
        tester.getTopLeft(find.text('Dana')).dy,
        lessThan(tester.getTopLeft(find.text('Alice')).dy),
      );
      expect(find.byTooltip('Manage Dana'), findsNothing);
      expect(find.byTooltip('Manage Alice'), findsNothing);
      expect(await menuOf(tester, 'Sam'), ['remove from team']);
    });

    testWidgets('the owner promotes a member, then demotes them', (
      tester,
    ) async {
      await openMembers(tester);
      await choose(tester, 'Sam', 'make admin');
      expect(find.text('make Sam an admin?'), findsOneWidget);
      verifyNever(
        mockTeamRepository.setMemberRole(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
          role: anyNamed('role'),
        ),
      );

      serve(
        members: [
          alice,
          const TeamMember(
            userId: 'sam',
            role: 'admin',
            displayName: 'Sam',
            email: 's@x.org',
          ),
        ],
      );
      await confirm(tester, 'make admin');
      verify(
        mockTeamRepository.setMemberRole(
          teamId: 'teamA',
          userId: 'sam',
          role: 'admin',
        ),
      ).called(1);
      expect(find.text('Admin · s@x.org'), findsOneWidget);

      await choose(tester, 'Sam', 'make regular member');
      expect(find.text('make Sam a regular member?'), findsOneWidget);
      await confirm(tester, 'make member');
      verify(
        mockTeamRepository.setMemberRole(
          teamId: 'teamA',
          userId: 'sam',
          role: 'member',
        ),
      ).called(1);
    });

    testWidgets('a transfer takes the owner tools away from the old owner', (
      tester,
    ) async {
      await openMembers(tester);
      await choose(tester, 'Dana', 'transfer ownership');
      expect(find.text('make Dana the owner?'), findsOneWidget);
      expect(
        find.textContaining('only the new owner can give the team back'),
        findsOneWidget,
      );

      serve(owner: 'dana');
      await confirm(tester, 'transfer');
      verify(
        mockTeamRepository.transferOwnership(teamId: 'teamA', userId: 'dana'),
      ).called(1);
      expect(find.text('Admin · 3 members'), findsOneWidget);
      expect(find.text('Owner · dana@x.org'), findsOneWidget);
      expect(find.byTooltip('Manage Dana'), findsNothing);
      expect(await menuOf(tester, 'Sam'), ['remove from team']);
    });

    testWidgets('remove asks first, then shows the new list and invite code', (
      tester,
    ) async {
      await openMembers(tester);
      await choose(tester, 'Sam', 'remove from team');
      expect(find.text('remove Sam?'), findsOneWidget);
      verifyNever(
        mockTeamRepository.removeMember(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      );

      serve(members: [alice, noName], code: 'NEWCODE2');
      await confirm(tester, 'remove');

      verify(
        mockTeamRepository.removeMember(teamId: 'teamA', userId: 'sam'),
      ).called(1);
      expect(find.text('Sam'), findsNothing);
      expect(find.text('kim@x.org'), findsOneWidget);
      expect(find.text('NEWCODE2'), findsOneWidget);
    });

    testWidgets('a long name fits a small phone with large text', (
      tester,
    ) async {
      const longName = 'Bartholomew Featherstonehaugh-Montgomery';
      serve(
        members: const [
          TeamMember(
            userId: 'bart',
            role: 'member',
            displayName: longName,
            email: 'bartholomew.featherstonehaugh@students.example.org',
          ),
        ],
      );
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: authedContainer(),
          child: const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: TeamMembersList(teamId: 'teamA', ownerId: 'alice'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // A layout overflow fails the test by itself.
      for (final (action, title) in [
        ('make admin', 'make $longName an admin?'),
        ('transfer ownership', 'make $longName the owner?'),
        ('remove from team', 'remove $longName?'),
      ]) {
        await tester.ensureVisible(find.byTooltip('Manage $longName'));
        await choose(tester, longName, action);
        expect(find.text(title), findsOneWidget);
        await tester.ensureVisible(find.text('cancel'));
        await tester.tap(find.text('cancel'));
        await tester.pumpAndSettle();
      }
    });

    testWidgets('cancel changes nothing', (tester) async {
      await openMembers(tester);
      for (final action in [
        'make admin',
        'transfer ownership',
        'remove from team',
      ]) {
        await choose(tester, 'Sam', action);
        await tester.tap(find.text('cancel'));
        await tester.pumpAndSettle();
      }
      verifyNever(
        mockTeamRepository.setMemberRole(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
          role: anyNamed('role'),
        ),
      );
      verifyNever(
        mockTeamRepository.transferOwnership(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      );
      verifyNever(
        mockTeamRepository.removeMember(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      );
    });

    testWidgets('a refused change shows why and keeps the person listed', (
      tester,
    ) async {
      when(
        mockTeamRepository.removeMember(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenThrow(
        const AuthException('Only the team owner can remove an admin'),
      );
      await openMembers(tester);
      await choose(tester, 'Dana', 'remove from team');
      await confirm(tester, 'remove');

      expect(
        find.text('Only the team owner can remove an admin'),
        findsOneWidget,
      );
      expect(find.text('Dana'), findsOneWidget);
    });

    testWidgets('an unexpected error shows no technical text', (tester) async {
      when(
        mockTeamRepository.removeMember(
          teamId: anyNamed('teamId'),
          userId: anyNamed('userId'),
        ),
      ).thenAnswer((_) async => throw const AuthException('UNAVAILABLE'));
      await openMembers(tester);
      await choose(tester, 'Dana', 'remove from team');
      await confirm(tester, 'remove');

      expect(find.text(noNetwork), findsOneWidget);
    });

    testWidgets(
      'one change at a time, and the code reloads if the list closes',
      (tester) async {
        final server = Completer<void>();
        when(
          mockTeamRepository.removeMember(
            teamId: anyNamed('teamId'),
            userId: anyNamed('userId'),
          ),
        ).thenAnswer((_) => server.future);
        await openMembers(tester);
        await choose(tester, 'Sam', 'remove from team');
        await tester.tap(find.widgetWithText(FilledButton, 'remove'));
        // The spinner never settles, so pump fixed times.
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(find.byTooltip('Manage Sam'), findsNothing);
        await tester.tap(find.byTooltip('Manage Dana'));
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('remove from team'), findsNothing);

        await tester.tap(find.text('manage members')); // collapse the list
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(find.byType(TeamMembersList), findsNothing);

        serve(code: 'NEWCODE2');
        server.complete();
        await tester.pumpAndSettle();
        expect(find.text('NEWCODE2'), findsOneWidget);
      },
    );

    testWidgets('a failed load can be retried', (tester) async {
      when(
        mockTeamRepository.listMembers('teamA'),
      ).thenAnswer((_) async => throw const AuthException('offline'));
      await openMembers(tester);
      expect(find.text("Couldn't load members"), findsOneWidget);

      serve();
      await tester.tap(find.text('retry'));
      await tester.pumpAndSettle();
      expect(find.text('Sam'), findsOneWidget);
    });
  });
}
