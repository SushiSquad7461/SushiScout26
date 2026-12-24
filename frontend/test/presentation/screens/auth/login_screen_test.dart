import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/screens/auth/login_screen.dart';

const _signedOut = AuthState(status: AuthStatus.unauthenticated);

class _TestAuthNotifier extends AuthNotifier {
  _TestAuthNotifier({this.initial = _signedOut, this.resetError});

  final AuthState initial;
  final Object? resetError;
  final resets = <String>[];
  final signIns = <(String, String)>[];
  int googleSignIns = 0;

  @override
  AuthState build() => initial;

  @override
  Future<void> sendPasswordResetEmail(String email) async {
    resets.add(email);
    if (resetError != null) throw resetError!;
  }

  @override
  Future<void> signInWithEmailAndPassword(String email, String password) async {
    signIns.add((email, password));
  }

  @override
  Future<void> signInWithGoogle() async => googleSignIns++;
}

void main() {
  final phone = TargetPlatformVariant.only(TargetPlatform.iOS);
  final desktop = TargetPlatformVariant.only(TargetPlatform.windows);

  final email = find.byType(TextFormField).first;
  final password = find.byType(TextFormField).last;

  Future<_TestAuthNotifier> pump(
    WidgetTester tester, {
    AuthState state = _signedOut,
    Object? resetError,
  }) async {
    final notifier = _TestAuthNotifier(initial: state, resetError: resetError);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authProvider.overrideWith(() => notifier)],
        child: const MaterialApp(home: LoginScreen()),
      ),
    );
    return notifier;
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.ensureVisible(find.text(label));
    await tester.tap(find.text(label));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('a phone signs in with Google only', variant: phone, (
    tester,
  ) async {
    final notifier = await pump(tester);
    expect(find.byType(TextFormField), findsNothing);

    await tap(tester, 'sign in with google');
    expect(notifier.googleSignIns, 1);
  });

  testWidgets('the Google button is off during a sign-in', variant: phone, (
    tester,
  ) async {
    await pump(tester, state: const AuthState(status: AuthStatus.loading));
    final button = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button.onPressed, isNull);
  });

  testWidgets(
    'a desktop signs in with email and password',
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }),
    (tester) async {
      final notifier = await pump(tester);
      expect(find.textContaining('google first'), findsOneWidget);

      await tester.enterText(email, ' scout@example.com ');
      // A space can be part of a password.
      await tester.enterText(password, 'sushi 1 ');
      await tap(tester, 'Sign In');

      expect(notifier.signIns, [('scout@example.com', 'sushi 1 ')]);
      // The button works again after a refusal.
      expect(find.text('Sign In'), findsOneWidget);
    },
  );

  testWidgets('the enter key signs in', variant: desktop, (tester) async {
    final notifier = await pump(tester);
    await tester.enterText(email, 'scout@example.com');
    await tester.enterText(password, 'sushi1');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    expect(notifier.signIns, hasLength(1));
  });

  testWidgets('missing or wrong fields do not reach the server', (
    tester,
  ) async {
    final notifier = await pump(tester);
    await tap(tester, 'Sign In');
    expect(find.text('Please enter your email'), findsOneWidget);
    expect(find.text('Please enter your password'), findsOneWidget);

    await tester.enterText(email, 'scout');
    await tap(tester, 'Sign In');
    expect(find.text('Please enter a valid email'), findsOneWidget);
    expect(notifier.signIns, isEmpty);
  }, variant: desktop);

  testWidgets('the password is hidden until the eye is tapped', (tester) async {
    await pump(tester);
    bool hidden() => tester
        .widget<TextField>(
          find.descendant(of: password, matching: find.byType(TextField)),
        )
        .obscureText;
    expect(hidden(), isTrue);

    await tester.ensureVisible(find.byTooltip('Show password'));
    await tester.tap(find.byTooltip('Show password'));
    await tester.pump();
    expect(hidden(), isFalse);
  }, variant: desktop);

  testWidgets(
    'a failed sign-in shows the reason',
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.iOS,
    }),
    (tester) async {
      await pump(
        tester,
        state: const AuthState(
          status: AuthStatus.error,
          errorMessage: 'This account has been disabled',
        ),
      );
      expect(find.text('This account has been disabled'), findsOneWidget);
    },
  );

  group('password reset', () {
    const sent = 'If that email has an account, a reset link is on its way';

    Future<_TestAuthNotifier> tapForgot(
      WidgetTester tester, {
      Object? error,
      String address = 'scout@example.com',
    }) async {
      final notifier = await pump(tester, resetError: error);
      await tester.enterText(email, address);
      await tap(tester, 'Forgot Password?');
      return notifier;
    }

    testWidgets('success says so without confirming the account', (
      tester,
    ) async {
      final notifier = await tapForgot(tester);
      expect(notifier.resets, ['scout@example.com']);
      expect(find.text(sent), findsOneWidget);
    }, variant: desktop);

    testWidgets('needs an email first', (tester) async {
      final notifier = await tapForgot(tester, address: '');
      expect(find.text('Please enter your email first'), findsOneWidget);
      expect(notifier.resets, isEmpty);
    }, variant: desktop);

    testWidgets('a failure shows the failure, not success', (tester) async {
      await tapForgot(
        tester,
        error: const AuthException(
          'Network error. Please check your connection',
        ),
      );
      expect(
        find.text(
          'Could not send the reset email. '
          'Network error. Please check your connection',
        ),
        findsOneWidget,
      );
      expect(find.text(sent), findsNothing);
    }, variant: desktop);

    testWidgets('an unexpected error shows no technical text', (tester) async {
      await tapForgot(tester, error: StateError('boom'));
      expect(
        find.text('Could not send the reset email. Please try again'),
        findsOneWidget,
      );
    }, variant: desktop);
  });

  for (final size in const [Size(360, 560), Size(390, 664), Size(320, 480)]) {
    testWidgets(
      'keeps the sign-in button on screen at ${size.width}x${size.height}',
      variant: phone,
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await pump(tester);

        final rect = tester.getRect(find.byType(FilledButton));
        expect(rect.bottom, lessThanOrEqualTo(size.height));
        expect(rect.top, greaterThanOrEqualTo(0));
      },
    );
  }
}
