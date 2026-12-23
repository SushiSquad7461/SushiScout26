import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/core/sync_version.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/update_required_provider.dart';
import 'package:frontend/presentation/screens/auth/login_screen.dart';
import 'package:frontend/presentation/screens/auth/team_select_screen.dart';
import 'package:frontend/presentation/screens/update_required_screen.dart';
import 'package:frontend/presentation/widgets/auth_wrapper.dart';

class _FixedAuth extends AuthNotifier {
  _FixedAuth(this._state);
  final AuthState _state;
  @override
  AuthState build() => _state;
}

const _signedIn = AuthState(
  status: AuthStatus.needsTeamSelection,
  userId: 'u1',
);

void main() {
  Future<void> pump(
    WidgetTester tester,
    Stream<Map<String, dynamic>?> config, {
    AuthState auth = _signedIn,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [
          authProvider.overrideWith(() => _FixedAuth(auth)),
          appConfigProvider.overrideWith((ref) => config),
        ],
        child: const MaterialApp(home: AuthWrapper()),
      ),
    );
    await tester.pump();
  }

  testWidgets('an app below the minimum shows the update screen', (
    tester,
  ) async {
    await pump(tester, Stream.value({'minSyncVersion': syncVersion + 1}));
    expect(find.byType(UpdateRequiredScreen), findsOneWidget);
    expect(find.byType(TeamSelectScreen), findsNothing);
  });

  for (final (name, config) in <(String, Stream<Map<String, dynamic>?>)>[
    ('is the current version', Stream.value({'minSyncVersion': syncVersion})),
    ('is not set', Stream.value(null)),
    ('is not a number', Stream.value({'minSyncVersion': '9'})),
    ('cannot be read', Stream.error(StateError('offline'))),
  ]) {
    testWidgets('the app opens if the minimum $name', (tester) async {
      await pump(tester, config);
      expect(find.byType(TeamSelectScreen), findsOneWidget);
      expect(find.byType(UpdateRequiredScreen), findsNothing);
    });
  }

  // The minimum can go up while a scout fills in a report.
  testWidgets('a form that is open stays open with its text', (tester) async {
    final config = StreamController<Map<String, dynamic>?>();
    addTearDown(config.close);
    await pump(tester, config.stream);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: TextField()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'robot tipped');

    config.add({'minSyncVersion': syncVersion + 1});
    await tester.pumpAndSettle();
    expect(find.text('robot tipped'), findsOneWidget);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(UpdateRequiredScreen), findsOneWidget);
  });

  testWidgets('a signed-out user can still reach the login screen', (
    tester,
  ) async {
    await pump(
      tester,
      Stream.value({'minSyncVersion': syncVersion + 1}),
      auth: const AuthState(status: AuthStatus.unauthenticated),
    );
    expect(find.byType(LoginScreen), findsOneWidget);
  });

  testWidgets('the update screen fits a small phone with large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: Size(320, 480),
            textScaler: TextScaler.linear(2),
          ),
          child: UpdateRequiredScreen(),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
