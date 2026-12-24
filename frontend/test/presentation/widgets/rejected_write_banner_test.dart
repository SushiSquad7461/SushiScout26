import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/core/auth/auth_service.dart';
import 'package:frontend/data/repositories/rejected_writes.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/widgets/rejected_write_banner.dart';

/// An auth service whose claims refresh does whatever the test needs.
class _FakeAuthService extends Fake implements AuthService {
  Future<Map<String, dynamic>> Function() onRefresh = () async => {};

  @override
  Future<Map<String, dynamic>> forceRefreshClaims({
    bool reconnect = true,
  }) => onRefresh();
}

void main() {
  late ProviderContainer container;
  late _FakeAuthService authService;

  setUp(() {
    authService = _FakeAuthService();
    container = ProviderContainer(
      overrides: [authServiceProvider.overrideWithValue(authService)],
    );
    addTearDown(container.dispose);
  });

  void reject(String message, {void Function()? retry}) {
    container
        .read(rejectedWritesProvider.notifier)
        .add(
          RejectedWrite(
            matchId: message,
            kind: MatchWriteKind.create,
            message: message,
            retry: retry ?? () {},
          ),
        );
  }

  // Mirrors main.dart: the banner host sits in MaterialApp.builder.
  Future<void> pumpApp(WidgetTester tester) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        builder: (context, child) => RejectedWriteBanner(child: child!),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const Scaffold(body: Text('second screen')),
                ),
              ),
              child: const Text('go'),
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('shows nothing until a write is rejected', (tester) async {
    await pumpApp(tester);
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('names the report that was rejected', (tester) async {
    await pumpApp(tester);
    reject('Match 12 · Team 7461 was not saved');
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Match 12 · Team 7461 was not saved'),
      findsOneWidget,
    );
  });

  testWidgets('stays until the scout acts, across screens', (tester) async {
    await pumpApp(tester);
    reject('Match 12 · Team 7461 was not saved');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(minutes: 5));

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();

    expect(find.text('second screen'), findsOneWidget);
    expect(
      find.textContaining('Match 12 · Team 7461 was not saved'),
      findsOneWidget,
    );
  });

  testWidgets('lists several rejections in one banner', (tester) async {
    await pumpApp(tester);
    for (var i = 1; i <= 5; i++) {
      reject('Match $i · Team 7461 was not saved');
    }
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(find.textContaining('rejected 5 changes'), findsOneWidget);
    expect(find.textContaining('Match 3 · Team 7461'), findsOneWidget);
    expect(find.textContaining('Match 4 · Team 7461'), findsNothing);
    expect(find.textContaining('and 2 more'), findsOneWidget);
  });

  testWidgets('the buttons stay above the keyboard on a small phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    addTearDown(tester.view.reset);
    await pumpApp(tester);
    for (var i = 1; i <= 5; i++) {
      reject('Changes to Match $i · Team 7461 were not saved');
    }
    await tester.pumpAndSettle();

    expect(tester.getRect(find.byType(MaterialBanner)).height, lessThan(180));
    expect(find.text('Try again').hitTestable(), findsOneWidget);
  });

  testWidgets('try again retries every write and hides the banner', (
    tester,
  ) async {
    final retried = <int>[];
    await pumpApp(tester);
    reject('one', retry: () => retried.add(1));
    reject('two', retry: () => retried.add(2));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(retried, [1, 2]);
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('try again refreshes the team claims before it retries', (
    tester,
  ) async {
    final calls = <String>[];
    authService.onRefresh = () async {
      calls.add('refresh');
      return {};
    };
    await pumpApp(tester);
    reject('one', retry: () => calls.add('retry'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(calls, ['refresh', 'retry']);
  });

  testWidgets('try again still retries if the claims refresh fails', (
    tester,
  ) async {
    authService.onRefresh = () async => throw Exception('offline');
    var retried = false;
    await pumpApp(tester);
    reject('one', retry: () => retried = true);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(retried, isTrue);
  });

  // On a captive portal the refresh neither answers nor fails. The banner
  // holds the only copy of the report, so the retry must not wait for it.
  testWidgets('try again still retries if the claims refresh never answers', (
    tester,
  ) async {
    authService.onRefresh = () => Completer<Map<String, dynamic>>().future;
    var retried = false;
    await pumpApp(tester);
    reject('one', retry: () => retried = true);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Try again'));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(retried, isTrue);
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('a retry that fails at once shows the banner again', (
    tester,
  ) async {
    await pumpApp(tester);
    reject('one', retry: () => reject('one'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsOneWidget);
  });

  testWidgets('discard hides the banner without a retry', (tester) async {
    var retried = false;
    await pumpApp(tester);
    reject('one', retry: () => retried = true);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsNothing);
    expect(retried, isFalse);
    expect(container.read(rejectedWritesProvider), isEmpty);
  });
}
