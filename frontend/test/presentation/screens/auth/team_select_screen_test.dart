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
import 'package:frontend/presentation/screens/auth/team_select_screen.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'team_select_screen_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<TeamRepository>(),
  MockSpec<AuthService>(),
  MockSpec<AuthRepository>(),
])
void main() {
  late MockTeamRepository mockTeamRepository;
  late MockAuthService mockAuthService;
  late MockAuthRepository mockAuthRepository;

  setUp(() {
    mockTeamRepository = MockTeamRepository();
    mockAuthService = MockAuthService();
    mockAuthRepository = MockAuthRepository();
    when(
      mockAuthRepository.authStateChanges,
    ).thenAnswer((_) => const Stream.empty());
    when(mockAuthRepository.currentUser).thenReturn(null);
    when(
      mockAuthRepository.getCurrentUserProfile(),
    ).thenAnswer((_) async => null);
  });

  ProviderContainer container() {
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
        .copyWith(status: AuthStatus.needsTeamSelection, userId: 'alice');
    return c;
  }

  Widget wrap(ProviderContainer c) => UncontrolledProviderScope(
    container: c,
    child: const MaterialApp(home: TeamSelectScreen()),
  );

  Future<void> openCreateTab(WidgetTester tester) async {
    await tester.tap(find.text('Create Team'));
    await tester.pumpAndSettle();
  }

  testWidgets('filters non-digit characters as they are typed', (tester) async {
    final c = container();
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();
    await openCreateTab(tester);

    await tester.enterText(
      find.widgetWithText(TextField, 'Team Number'),
      'Sushi254Robotics',
    );
    await tester.pumpAndSettle();

    expect(find.text('254'), findsOneWidget);
  });

  testWidgets(
    'rejects a leading-zero team number inline; does not call createTeam',
    (tester) async {
      final c = container();
      await tester.pumpWidget(wrap(c));
      await tester.pumpAndSettle();
      await openCreateTab(tester);

      await tester.enterText(
        find.widgetWithText(TextField, 'Team Number'),
        '0',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Create Team'));
      await tester.pumpAndSettle();

      expect(find.text('Team number must be 1-5 digits'), findsOneWidget);
      verifyNever(
        mockTeamRepository.createTeam(
          name: anyNamed('name'),
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      );
    },
  );

  testWidgets(
    'truncates a 6-digit team number to 5 digits and still calls createTeam',
    (tester) async {
      when(
        mockTeamRepository.createTeam(
          name: anyNamed('name'),
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      ).thenAnswer(
        (_) async => Team(
          id: 'newTeam',
          name: '99999',
          inviteCode: 'CODE1',
          createdBy: 'alice',
          createdAt: DateTime(2026, 1, 1),
          memberCount: 1,
        ),
      );
      when(mockAuthService.forceRefreshClaims()).thenAnswer(
        (_) async => {
          'teams': {'newTeam': 'admin'},
        },
      );

      final c = container();
      await tester.pumpWidget(wrap(c));
      await tester.pumpAndSettle();
      await openCreateTab(tester);

      await tester.enterText(
        find.widgetWithText(TextField, 'Team Number'),
        '999999',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Create Team'));
      await tester.pumpAndSettle();

      // The 6th digit is blocked at entry, so the field holds '99999' — the
      // max valid value — and creation proceeds rather than failing.
      verify(
        mockTeamRepository.createTeam(
          name: '99999',
          createdBy: anyNamed('createdBy'),
          isMasterTeam: anyNamed('isMasterTeam'),
        ),
      ).called(1);
    },
  );

  testWidgets('sign out is on screen and signs the user out', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = container();
    await tester.pumpWidget(wrap(c));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sign Out'));
    await tester.pumpAndSettle();

    verify(mockAuthRepository.signOut()).called(1);
    expect(c.read(authProvider).status, AuthStatus.unauthenticated);
    expect(tester.takeException(), isNull);
  });

  testWidgets('both tab labels are readable on the ink app bar', (
    tester,
  ) async {
    const brand = TeamBrands.fallback;
    for (final theme in [AppTheme.light(brand), AppTheme.dark(brand)]) {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container(),
          child: MaterialApp(theme: theme, home: const TeamSelectScreen()),
        ),
      );
      await tester.pumpAndSettle();
      for (final label in ['Join Team', 'Create Team']) {
        final text = find.descendant(
          of: find.byType(TabBar),
          matching: find.text(label),
        );
        final color = DefaultTextStyle.of(tester.element(text)).style.color!;
        final ink = AppTheme.chrome(brand).computeLuminance();
        final contrast = (color.computeLuminance() + 0.05) / (ink + 0.05);
        expect(contrast, greaterThan(4.5), reason: label);
      }
    }
  });

  // A person who cannot see the reason, for example that the app is too old,
  // cannot get into a team at all.
  testWidgets('a refusal shows why on both tabs, and can be tried again', (
    tester,
  ) async {
    const tooOld = AuthException('This version of SushiScout is too old.');
    when(
      mockTeamRepository.joinTeamByCode(
        inviteCode: anyNamed('inviteCode'),
        userId: anyNamed('userId'),
      ),
    ).thenThrow(const AuthExceptionInvalidInviteCode());
    when(
      mockTeamRepository.createTeam(
        name: anyNamed('name'),
        createdBy: anyNamed('createdBy'),
        isMasterTeam: anyNamed('isMasterTeam'),
      ),
    ).thenThrow(tooOld);
    await tester.pumpWidget(wrap(container()));
    await tester.pumpAndSettle();

    final join = find.widgetWithText(FilledButton, 'Join Team');
    await tester.enterText(
      find.widgetWithText(TextField, 'Invite Code'),
      'ABCD2345',
    );
    await tester.tap(join);
    await tester.pumpAndSettle();
    expect(find.text('Invalid invite code'), findsOneWidget);
    expect(tester.widget<FilledButton>(join).onPressed, isNotNull);

    await openCreateTab(tester);
    final create = find.widgetWithText(FilledButton, 'Create Team');
    await tester.enterText(
      find.widgetWithText(TextField, 'Team Number'),
      '254',
    );
    await tester.tap(create);
    await tester.pumpAndSettle();
    expect(find.text(tooOld.message), findsOneWidget);
    expect(tester.widget<FilledButton>(create).onPressed, isNotNull);
  });

  group('invite code', () {
    const tooShort = 'That code is too short. Invite codes have 8 characters';

    Future<void> join(WidgetTester tester, String code) async {
      await tester.pumpWidget(wrap(container()));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Invite Code'),
        code,
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Join Team'));
      await tester.pumpAndSettle();
    }

    void verifyNotSent() => verifyNever(
      mockTeamRepository.joinTeamByCode(
        inviteCode: anyNamed('inviteCode'),
        userId: anyNamed('userId'),
      ),
    );

    testWidgets('the hint gives the real length', (tester) async {
      await tester.pumpWidget(wrap(container()));
      await tester.pumpAndSettle();
      expect(find.text('Enter 8-character code'), findsOneWidget);
    });

    testWidgets('a short code shows a message until the user types', (
      tester,
    ) async {
      await join(tester, 'ABC12');
      expect(find.text(tooShort), findsOneWidget);
      verifyNotSent();

      await tester.enterText(
        find.widgetWithText(TextField, 'Invite Code'),
        'ABC123',
      );
      await tester.pumpAndSettle();
      expect(find.text(tooShort), findsNothing);
    });

    testWidgets('an empty code shows a message', (tester) async {
      await join(tester, ' ');
      expect(find.text('Enter an invite code'), findsOneWidget);
      verifyNotSent();
    });

    // The server does not trim the code, so the app must.
    for (final (typed, sent) in [
      ('OLD123 ', 'OLD123'),
      ('ABCD2345', 'ABCD2345'),
      // Pasted from a chat. The length limit counted the spaces, so the last
      // characters were lost.
      (' ABCD2345', 'ABCD2345'),
      ('ABCD 2345 ', 'ABCD2345'),
    ]) {
      testWidgets('"$typed" is sent to the server as $sent', (tester) async {
        when(
          mockTeamRepository.joinTeamByCode(
            inviteCode: anyNamed('inviteCode'),
            userId: anyNamed('userId'),
          ),
        ).thenAnswer((_) async => null);
        await join(tester, typed);
        verify(
          mockTeamRepository.joinTeamByCode(inviteCode: sent, userId: 'alice'),
        ).called(1);
      });
    }
  });
}
