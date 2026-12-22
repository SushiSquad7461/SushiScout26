import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:frontend/presentation/screens/auth/login_screen.dart';
import 'package:frontend/core/auth/auth_exceptions.dart';
import 'package:frontend/core/auth/auth_state.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';

void main() {
  group('LoginScreen', () {
    testWidgets('shows Google Sign-In button on mobile platforms', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [authProvider.overrideWith(() => _TestAuthNotifier())],
          child: const MaterialApp(home: LoginScreen()),
        ),
      );

      expect(find.textContaining('google'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('shows email and password fields on Windows/Linux', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [authProvider.overrideWith(() => _TestAuthNotifier())],
          child: const MaterialApp(home: LoginScreen()),
        ),
      );

      expect(find.byType(TextFormField), findsNWidgets(2));
      expect(find.text('Email'), findsOneWidget);
      expect(find.text('Password'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('shows Forgot Password button on desktop', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [authProvider.overrideWith(() => _TestAuthNotifier())],
          child: const MaterialApp(home: LoginScreen()),
        ),
      );

      expect(find.textContaining('Forgot'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('shows Sign In button on desktop', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [authProvider.overrideWith(() => _TestAuthNotifier())],
          child: const MaterialApp(home: LoginScreen()),
        ),
      );

      expect(find.textContaining('Sign In'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });

    group('password reset', () {
      Future<void> tapForgot(
        WidgetTester tester, {
        Object? error,
        String email = 'scout@example.com',
      }) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith(() => _TestAuthNotifier(error)),
            ],
            child: const MaterialApp(home: LoginScreen()),
          ),
        );
        await tester.enterText(find.byType(TextFormField).first, email);
        await tester.ensureVisible(find.text('Forgot Password?'));
        await tester.tap(find.text('Forgot Password?'));
        await tester.pump();
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
      }

      const sent =
          'If that email has an account, a reset link is on its way';

      testWidgets('success says so without confirming the account', (
        tester,
      ) async {
        await tapForgot(tester);
        expect(find.text(sent), findsOneWidget);
      });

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
      });

      testWidgets('an unexpected error shows no technical text', (
        tester,
      ) async {
        await tapForgot(tester, error: StateError('boom'));
        expect(
          find.text('Could not send the reset email. Please try again'),
          findsOneWidget,
        );
      });
    });

    for (final size in const [Size(360, 560), Size(390, 664), Size(320, 480)]) {
      testWidgets(
        'keeps the sign-in button on screen at ${size.width}x${size.height}',
        (tester) async {
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [authProvider.overrideWith(() => _TestAuthNotifier())],
              child: const MaterialApp(home: LoginScreen()),
            ),
          );

          final rect = tester.getRect(find.byType(FilledButton));
          expect(rect.bottom, lessThanOrEqualTo(size.height));
          expect(rect.top, greaterThanOrEqualTo(0));
          debugDefaultTargetPlatformOverride = null;
        },
      );
    }
  });
}

class _TestAuthNotifier extends AuthNotifier {
  _TestAuthNotifier([this.resetError]);

  final Object? resetError;

  @override
  Future<void> sendPasswordResetEmail(String email) async {
    if (resetError != null) throw resetError!;
  }

  @override
  AuthState build() {
    return const AuthState(status: AuthStatus.unauthenticated);
  }
}
