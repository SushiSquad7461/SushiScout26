import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/data/repositories/rejected_writes.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/event_providers.dart';
import 'package:frontend/presentation/screens/dashboard.dart';
import 'package:frontend/presentation/widgets/connection_status.dart';
import 'package:frontend/presentation/widgets/rejected_write_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('shows "start scouting" as the primary action label', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final fake = FakeFirebaseFirestore();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          firestoreRepositoryProvider.overrideWithValue(
            FirestoreRepository(fake, teamId: 'teamA'),
          ),
          currentTeamIdProvider.overrideWithValue('teamA'),
          currentEventIdProvider.overrideWithValue('teamA_2026test'),
          matchesViewProvider.overrideWith(
            (ref) => Stream.value(
              const MatchesView(matches: [], isFromCache: false),
            ),
          ),
        ],
        child: const MaterialApp(home: DashboardScreen()),
      ),
    );
    await tester.pump();

    expect(find.text('start scouting'), findsOneWidget);
    expect(find.text('scout match'), findsNothing);
  });

  // If a scout's first report is rejected, the dashboard is empty and the
  // banner takes much of a small screen. The empty state must scroll then.
  testWidgets('empty state fits under a rejected-write banner', (tester) async {
    tester.view.physicalSize = const Size(412, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        firestoreRepositoryProvider.overrideWithValue(
          FirestoreRepository(FakeFirebaseFirestore(), teamId: 'teamA'),
        ),
        currentTeamIdProvider.overrideWithValue('teamA'),
        currentEventIdProvider.overrideWithValue('teamA_2026test'),
        matchesViewProvider.overrideWith(
          (ref) =>
              Stream.value(const MatchesView(matches: [], isFromCache: false)),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => RejectedWriteBanner(child: child!),
          home: const DashboardScreen(),
        ),
      ),
    );
    await tester.pump();
    container
        .read(rejectedWritesProvider.notifier)
        .add(
          RejectedWrite(
            message: 'Match 1 · Team 7461 was not saved',
            retry: () {},
          ),
        );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Try again'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
