import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/local/preferences.dart';
import 'package:frontend/data/models/event.dart';
import 'package:frontend/data/models/team.dart';
import 'package:frontend/data/repositories/firestore_repository.dart';
import 'package:frontend/data/repositories/providers.dart';
import 'package:frontend/data/repositories/team_repository.dart';
import 'package:frontend/presentation/providers/auth_provider.dart';
import 'package:frontend/presentation/providers/event_providers.dart';
import 'package:frontend/presentation/screens/settings_screen.dart';
import 'package:frontend/presentation/theme/app_theme.dart';
import 'package:frontend/presentation/theme/team_brand.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'settings_screen_test.mocks.dart';

/// Stand-in for the active team, so a test can switch teams while
/// `SettingsScreen` stays mounted. This mirrors the device-test path, where an
/// admin switches teams from the Team section of this same screen.
class _FakeActiveTeam extends Notifier<String> {
  @override
  String build() => 'team1';

  void select(String teamId) => state = teamId;
}

/// Answers the event list only when the test says so.
class _SlowEventListRepository extends FirestoreRepository {
  final Future<List<Event>> events;

  _SlowEventListRepository(this.events)
    : super(FakeFirebaseFirestore(), teamId: 'team1');

  @override
  Future<List<Event>> getEvents() => events;
}

final _fakeActiveTeamProvider = NotifierProvider<_FakeActiveTeam, String>(
  _FakeActiveTeam.new,
);

@GenerateNiceMocks([MockSpec<TeamRepository>()])
void main() {
  const brand = TeamBrands.fallback;
  final sheetField = find.widgetWithText(TextField, 'google sheet link or id');
  late MockTeamRepository mockTeamRepository;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    mockTeamRepository = MockTeamRepository();
    when(mockTeamRepository.getTeamSettings(any)).thenAnswer((_) async => null);
  });

  Widget wrap(List<Override> overrides) => ProviderScope(
    overrides: overrides,
    child: MaterialApp(
      theme: AppTheme.light(brand),
      home: const BrandScope(brand: brand, child: SettingsScreen()),
    ),
  );

  // SettingsScreen scrolls, and its Scaffold spends height on the app bar and
  // the Done action bar, so the Save/Backfill controls sit below the default
  // 800x600 test surface and tester.tap() would miss them. Grow the surface so
  // every control is reachable without scrolling.
  Future<void> growViewport(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  List<Override> overridesWith({required bool isAdmin}) => [
    isTeamAdminProvider.overrideWith((ref) => isAdmin),
    currentUserIdProvider.overrideWith((ref) => 'alice'),
    currentTeamIdProvider.overrideWith((ref) => 'team1'),
    currentEventIdProvider.overrideWith((ref) => 'team1_2026test'),
    teamRepositoryProvider.overrideWith((ref) => mockTeamRepository),
    userTeamsProvider.overrideWith(
      (ref) async => [
        Team(
          id: 'team1',
          name: 'Team One',
          inviteCode: 'ABC123',
          createdBy: 'alice',
          createdAt: DateTime(2026, 1, 1),
          memberCount: 4,
        ),
      ],
    ),
  ];

  Future<List<Override>> baseOverrides({bool isAdmin = true}) async {
    final prefs = await SharedPreferences.getInstance();
    return [
      sharedPreferencesProvider.overrideWith((ref) => prefs),
      ...overridesWith(isAdmin: isAdmin),
    ];
  }

  /// Opens the screen from a home page, so that a test can leave it.
  Future<void> pushSettings(WidgetTester tester) async {
    await growViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: await baseOverrides(),
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const SettingsScreen(),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  TeamSettings connectedSettings() => TeamSettings(
    teamId: 'team1',
    googleSheetId: 'abc123',
    createdBy: 'alice',
    createdAt: DateTime(2026, 1, 1),
  );

  testWidgets('shows the Sheets export section for a team admin', (
    tester,
  ) async {
    await growViewport(tester);
    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();

    expect(find.text('sheets export'), findsOneWidget);
    expect(sheetField, findsOneWidget);
  });

  testWidgets('hides the Sheets export section for a non-admin member', (
    tester,
  ) async {
    await growViewport(tester);
    await tester.pumpWidget(wrap(await baseOverrides(isAdmin: false)));
    await tester.pumpAndSettle();

    expect(find.text('sheets export'), findsNothing);
    expect(sheetField, findsNothing);
    expect(find.widgetWithText(FilledButton, 'save'), findsNothing);
    expect(find.text('backfill this event'), findsNothing);
  });

  // The admin copies the address out of this message. InputDecoration.errorText
  // cut it off, and a text finder alone does not see that, so this also checks
  // the widget that shows it.
  testWidgets('a refused sheet shows the whole server message, to copy', (
    tester,
  ) async {
    await growViewport(tester);
    const message =
        "Can't open that sheet. Share it as Editor with "
        "sushiscout-sync@sushiscout26.iam.gserviceaccount.com, then try again.";
    when(
      mockTeamRepository.setTeamSheet(
        teamId: anyNamed('teamId'),
        sheetId: anyNamed('sheetId'),
      ),
    ).thenThrow(
      FirebaseFunctionsException(code: 'failed-precondition', message: message),
    );

    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();
    await tester.enterText(sheetField, 'abc123');
    await tester.tap(find.widgetWithText(FilledButton, 'save'));
    await tester.pumpAndSettle();

    // An exact match, so the "[firebase_functions/...]" prefix is not there.
    final error = find.widgetWithText(SelectableText, message);
    expect(error, findsOneWidget);
    expect(tester.widget<SelectableText>(error).maxLines, isNull);
    expect(find.text('Connected'), findsNothing);
    // The admin can fix the sharing and try again.
    expect(find.widgetWithText(FilledButton, 'save'), findsOneWidget);
  });

  for (final (error, shown) in [
    // The server uses this code too, so its own words must stay.
    (
      FirebaseFunctionsException(
        code: 'unavailable',
        message: 'Google Sheets is busy. Wait a minute, then try again.',
      ),
      'Google Sheets is busy. Wait a minute, then try again.',
    ),
    // With no server message, the SDK sends the bare code.
    (
      FirebaseFunctionsException(code: 'unavailable', message: 'UNAVAILABLE'),
      'Network connection error. Please check your internet and try again.',
    ),
    (Exception('boom'), 'An unexpected error occurred. Please try again.'),
  ]) {
    testWidgets('a failed save shows plain words for $error', (tester) async {
      await growViewport(tester);
      when(
        mockTeamRepository.setTeamSheet(
          teamId: anyNamed('teamId'),
          sheetId: anyNamed('sheetId'),
        ),
      ).thenAnswer((_) async => throw error);
      await tester.pumpWidget(wrap(await baseOverrides()));
      await tester.pumpAndSettle();

      await tester.enterText(sheetField, 'abc123');
      await tester.tap(find.widgetWithText(FilledButton, 'save'));
      await tester.pumpAndSettle();

      expect(find.text(shown), findsOneWidget);
    });
  }

  testWidgets('Connected status links to the spreadsheet', (tester) async {
    await growViewport(tester);
    when(
      mockTeamRepository.getTeamSettings(any),
    ).thenAnswer((_) async => connectedSettings());

    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();

    expect(find.text('Connected'), findsOneWidget);
    expect(
      find.textContaining('https://docs.google.com/spreadsheets/d/abc123'),
      findsOneWidget,
    );
  });

  testWidgets("saves the typed link for the active team, then shows the "
      "server's id", (tester) async {
    await growViewport(tester);
    const link = 'https://docs.google.com/spreadsheets/d/abc123/edit#gid=0';
    when(
      mockTeamRepository.setTeamSheet(teamId: 'team1', sheetId: link),
    ).thenAnswer((_) async => 'abc123');

    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();
    await tester.enterText(sheetField, link);
    await tester.tap(find.widgetWithText(FilledButton, 'save'));
    await tester.pumpAndSettle();

    expect(find.text('Connected'), findsOneWidget);
    expect(
      find.text('https://docs.google.com/spreadsheets/d/abc123'),
      findsOneWidget,
    );
    final backfill = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'backfill this event'),
    );
    expect(backfill.onPressed, isNotNull);
  });

  group('a slow load of the sheet', () {
    const oldLink = 'https://docs.google.com/spreadsheets/d/abc123';
    const newLink = 'https://docs.google.com/spreadsheets/d/newsheet';
    late Completer<TeamSettings?> load;

    Future<void> openWhileLoading(WidgetTester tester) async {
      load = Completer();
      when(
        mockTeamRepository.getTeamSettings(any),
      ).thenAnswer((_) => load.future);
      when(
        mockTeamRepository.setTeamSheet(teamId: 'team1', sheetId: 'newsheet'),
      ).thenAnswer((_) async => 'newsheet');
      await growViewport(tester);
      await tester.pumpWidget(wrap(await baseOverrides()));
      await tester.pumpAndSettle();
      await tester.enterText(sheetField, 'newsheet');
    }

    String typed(WidgetTester tester) =>
        tester.widget<TextField>(sheetField).controller!.text;

    // With the old id back in the field, a second save connected the old sheet
    // again.
    testWidgets('does not undo a save', (tester) async {
      await openWhileLoading(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'save'));
      await tester.pumpAndSettle();
      load.complete(connectedSettings());
      await tester.pumpAndSettle();

      expect(find.text(newLink), findsOneWidget);
      expect(find.text(oldLink), findsNothing);
      expect(typed(tester), 'newsheet');
    });

    testWidgets('does not hide a save if it fails', (tester) async {
      await openWhileLoading(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'save'));
      await tester.pumpAndSettle();
      load.completeError(Exception('unavailable'));
      await tester.pumpAndSettle();

      expect(find.text('Connected'), findsOneWidget);
      expect(find.text("Couldn't check export status"), findsNothing);
    });

    testWidgets('keeps the text that the admin typed', (tester) async {
      await openWhileLoading(tester);
      load.complete(connectedSettings());
      await tester.pumpAndSettle();

      // Nothing is saved yet, so the old sheet is still the connected one.
      expect(find.text(oldLink), findsOneWidget);
      expect(typed(tester), 'newsheet');
    });
  });

  testWidgets('a save replaces the message of a failed load', (tester) async {
    await growViewport(tester);
    when(
      mockTeamRepository.getTeamSettings(any),
    ).thenAnswer((_) async => throw Exception('unavailable'));
    when(
      mockTeamRepository.setTeamSheet(teamId: 'team1', sheetId: 'abc123'),
    ).thenAnswer((_) async => 'abc123');
    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't check export status"), findsOneWidget);

    await tester.enterText(sheetField, 'abc123');
    await tester.tap(find.widgetWithText(FilledButton, 'save'));
    await tester.pumpAndSettle();

    expect(find.text("Couldn't check export status"), findsNothing);
    expect(find.text('Connected'), findsOneWidget);
  });

  testWidgets('saves the name, program, theme and brand that a scout picks', (
    tester,
  ) async {
    await growViewport(tester);
    await tester.pumpWidget(
      wrap([
        ...await baseOverrides(),
        currentEventProvider.overrideWith((ref) => Stream.value(null)),
      ]),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextField, 'your name'), 'Sam');
    await tester.tap(find.text('FTC'));
    await tester.tap(find.text('dark'));
    await tester.tap(find.text(brand.name));
    await tester.pumpAndSettle();

    // Read the storage, because the choice must survive a restart.
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(PrefKeys.scouterName), 'Sam');
    expect(prefs.getString(PrefKeys.programType), 'FTC');
    expect(prefs.getString(PrefKeys.themeMode), 'dark');
    expect(prefs.getString(PrefKeys.colorSeed), brand.id);
  });

  group('event code', () {
    final field = find.widgetWithText(TextFormField, 'event code');

    Future<ProviderContainer> openSettings(
      WidgetTester tester, {
      String stored = '2026wasno',
    }) async {
      SharedPreferences.setMockInitialValues({PrefKeys.eventCode: stored});
      await pushSettings(tester);
      return ProviderScope.containerOf(
        tester.element(find.byType(SettingsScreen)),
      );
    }

    testWidgets('does not save while the scout types', (tester) async {
      final container = await openSettings(tester);
      final seen = <String>[];
      container.listen(currentEventCodeProvider, (_, next) => seen.add(next));

      for (final text in ['2026', '2026C', '2026CA', '2026CASJ']) {
        await tester.enterText(field, text);
        await tester.pump();
      }
      expect(seen, isEmpty);

      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(seen, ['2026casj']);
      // The field shows what was stored.
      expect(tester.widget<TextFormField>(field).controller!.text, '2026casj');
    });

    testWidgets('saves when the scout moves to another field', (tester) async {
      final container = await openSettings(tester);
      await tester.enterText(field, '2026casj');
      await tester.tap(find.widgetWithText(TextField, 'your name'));
      await tester.pumpAndSettle();

      expect(container.read(currentEventCodeProvider), '2026casj');
    });

    testWidgets('saves when the scout taps outside the field', (tester) async {
      final container = await openSettings(tester);
      await tester.enterText(field, '2026casj');
      await tester.pump();
      await tester.tap(find.text('profile'));
      await tester.pumpAndSettle();

      expect(container.read(currentEventCodeProvider), '2026casj');
    });

    final waysOut = <String, Future<void> Function(WidgetTester)>{
      'done': (tester) => tester.tap(find.text('done')),
      'the back arrow': (tester) => tester.tap(find.byTooltip('Back')),
      'the system back button': (tester) => tester.binding.handlePopRoute(),
      // Not a pop, so no pop callback runs. The returned future completes
      // only when the new route closes, so do not await it.
      'a removed route': (tester) async => unawaited(
        tester
            .state<NavigatorState>(find.byType(Navigator))
            .pushAndRemoveUntil(
              MaterialPageRoute<void>(builder: (_) => const Scaffold()),
              (_) => false,
            ),
      ),
    };
    for (final MapEntry(key: name, value: leave) in waysOut.entries) {
      testWidgets('saves when the scout leaves by $name', (tester) async {
        final container = await openSettings(tester);
        await tester.enterText(field, '2026CASJ');
        await leave(tester);
        await tester.pumpAndSettle();

        expect(find.byType(SettingsScreen), findsNothing);
        expect(container.read(currentEventCodeProvider), '2026casj');
      });
    }

    testWidgets('keeps the last good code while the text is invalid', (
      tester,
    ) async {
      final container = await openSettings(tester);
      await tester.enterText(field, 'my event/1');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(
        find.text('Event code must be letters and digits only'),
        findsOneWidget,
      );
      expect(container.read(currentEventCodeProvider), '2026wasno');

      await tester.tap(find.text('done'));
      await tester.pumpAndSettle();
      expect(container.read(currentEventCodeProvider), '2026wasno');
      expect(
        find.text('Event code not changed. Still on 2026wasno.'),
        findsOneWidget,
      );
    });

    testWidgets('does not touch a stored code that nobody edited', (
      tester,
    ) async {
      final container = await openSettings(tester, stored: '2026TEST');
      await tester.tap(field);
      await tester.pump();
      await tester.tap(find.text('done'));
      await tester.pumpAndSettle();

      expect(container.read(currentEventCodeProvider), '2026TEST');
      expect(find.textContaining('not changed'), findsNothing);
    });

    // An older build could store any text. Opening settings is not an edit.
    testWidgets('says nothing about an old invalid code nobody edited', (
      tester,
    ) async {
      final container = await openSettings(tester, stored: 'my event/1');
      await tester.tap(find.text('done'));
      await tester.pumpAndSettle();

      expect(container.read(currentEventCodeProvider), 'my event/1');
      expect(find.textContaining('not changed'), findsNothing);
    });

    testWidgets('a backfill waits for a code that was typed just before', (
      tester,
    ) async {
      await growViewport(tester);
      SharedPreferences.setMockInitialValues({PrefKeys.eventCode: '2026wasno'});
      final events = Completer<List<Event>>();
      when(
        mockTeamRepository.getTeamSettings(any),
      ).thenAnswer((_) async => connectedSettings());
      when(
        mockTeamRepository.backfillEventToSheets(eventId: anyNamed('eventId')),
      ).thenAnswer((_) async => {'syncedCount': 1, 'failedCount': 0});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        wrap([
          sharedPreferencesProvider.overrideWith((ref) => prefs),
          isTeamAdminProvider.overrideWith((ref) => true),
          currentUserIdProvider.overrideWith((ref) => 'alice'),
          currentTeamIdProvider.overrideWith((ref) => 'team1'),
          teamRepositoryProvider.overrideWith((ref) => mockTeamRepository),
          userTeamsProvider.overrideWith((ref) async => const <Team>[]),
          firestoreRepositoryProvider.overrideWith(
            (ref) => _SlowEventListRepository(events.future),
          ),
        ]),
      );
      await tester.pumpAndSettle();

      await tester.enterText(field, '2026casj');
      await tester.pump();
      await tester.tap(
        find.widgetWithText(OutlinedButton, 'backfill this event'),
      );
      await tester.pump();
      events.complete([]);
      await tester.pumpAndSettle();

      verify(
        mockTeamRepository.backfillEventToSheets(eventId: 'team1_2026casj'),
      ).called(1);
    });
  });

  group('backfill result', () {
    Future<void> runBackfill(
      WidgetTester tester,
      Future<Map<String, dynamic>> Function() answer,
    ) async {
      await growViewport(tester);
      when(
        mockTeamRepository.getTeamSettings(any),
      ).thenAnswer((_) async => connectedSettings());
      when(
        mockTeamRepository.backfillEventToSheets(eventId: anyNamed('eventId')),
      ).thenAnswer((_) => answer());

      await tester.pumpWidget(wrap(await baseOverrides()));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(OutlinedButton, 'backfill this event'),
      );
      await tester.pumpAndSettle();
    }

    Map<String, dynamic> counts(num synced, num failed) => {
      'success': true,
      'eventId': 'team1_2026test',
      'syncedCount': synced,
      'failedCount': failed,
    };

    testWidgets('names how many matches were exported', (tester) async {
      await runBackfill(tester, () async => counts(5, 0));

      expect(
        find.text('Backfill complete. Exported 5 matches.'),
        findsOneWidget,
      );
    });

    // The web build can hand a JSON number over as a double.
    testWidgets('accepts counts that arrive as doubles', (tester) async {
      await runBackfill(tester, () async => counts(1.0, 0.0));

      expect(find.text('Backfill complete. Exported 1 match.'), findsOneWidget);
    });

    testWidgets('says when some matches were not exported', (tester) async {
      await runBackfill(tester, () async => counts(10, 2));

      expect(
        find.text('Exported 10 of 12 matches. 2 were not exported. Try again.'),
        findsOneWidget,
      );
      expect(find.textContaining('Backfill complete'), findsNothing);
    });

    testWidgets('says when there was nothing to export', (tester) async {
      await runBackfill(tester, () async => counts(0, 0));

      expect(find.text('This event has no matches to export.'), findsOneWidget);
    });

    testWidgets('shows the server message without its prefix', (tester) async {
      await runBackfill(
        tester,
        () async => throw FirebaseFunctionsException(
          code: 'failed-precondition',
          message: 'This team has no Google Sheet configured',
        ),
      );

      expect(
        find.text('Backfill failed: This team has no Google Sheet configured'),
        findsOneWidget,
      );
      expect(find.textContaining('firebase_functions'), findsNothing);
    });

    // The app reads 'unavailable' as a network problem of this device, so the
    // server must not use that code when it is Google Sheets that is busy.
    testWidgets('passes on that Google Sheets is busy', (tester) async {
      await runBackfill(
        tester,
        () async => throw FirebaseFunctionsException(
          code: 'resource-exhausted',
          message: 'Google Sheets is busy. Wait a minute, then try again.',
        ),
      );

      expect(
        find.text(
          'Backfill failed: Google Sheets is busy. Wait a minute, then try '
          'again.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('does not repeat the server prefix', (tester) async {
      await runBackfill(
        tester,
        () async => throw FirebaseFunctionsException(
          code: 'internal',
          message: 'Backfill failed: quota exceeded',
        ),
      );

      expect(find.text('Backfill failed: quota exceeded'), findsOneWidget);
    });

    // With no server message, the SDK sends the bare code as the message.
    // On the web it is in lower case.
    for (final message in ['INTERNAL', 'internal']) {
      testWidgets('replaces a bare "$message" with plain words', (
        tester,
      ) async {
        await runBackfill(
          tester,
          () async => throw FirebaseFunctionsException(
            code: 'internal',
            message: message,
          ),
        );

        expect(
          find.text(
            'Backfill failed: An unexpected error occurred. Please try again.',
          ),
          findsOneWidget,
        );
      });
    }

    // A backfill can run for minutes, so the admin often leaves this screen.
    testWidgets('still reports after the screen is closed', (tester) async {
      final server = Completer<Map<String, dynamic>>();
      when(
        mockTeamRepository.getTeamSettings(any),
      ).thenAnswer((_) async => connectedSettings());
      when(
        mockTeamRepository.backfillEventToSheets(eventId: anyNamed('eventId')),
      ).thenAnswer((_) => server.future);
      await pushSettings(tester);
      await tester.tap(
        find.widgetWithText(OutlinedButton, 'backfill this event'),
      );
      await tester.pump();
      await tester.tap(find.text('done'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsNothing);

      server.complete(counts(10, 2));
      await tester.pumpAndSettle();

      expect(find.textContaining('2 were not exported'), findsOneWidget);
    });

    testWidgets('explains a timeout', (tester) async {
      await runBackfill(
        tester,
        () async => throw FirebaseFunctionsException(
          code: 'deadline-exceeded',
          message: 'DEADLINE_EXCEEDED',
        ),
      );

      expect(
        find.text(
          'Backfill took too long. Check the sheet in a few minutes, then '
          'try again.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('shows a plain message for any other failure', (tester) async {
      await runBackfill(tester, () async => throw Exception('network error'));

      expect(
        find.text(
          'Backfill failed: Network connection error. Please check your '
          'internet and try again.',
        ),
        findsOneWidget,
      );
    });
  });

  testWidgets('Backfill button is disabled when no sheet id is configured', (
    tester,
  ) async {
    await growViewport(tester);
    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();

    final button = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'backfill this event'),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('shows a distinct status when loading the sheet fails, not '
      '"Not configured"', (tester) async {
    await growViewport(tester);
    when(
      mockTeamRepository.getTeamSettings(any),
    ).thenAnswer((_) async => throw Exception('permission-denied'));

    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();

    expect(find.text("Couldn't check export status"), findsOneWidget);
    expect(
      find.text("Not configured — matches aren't being exported."),
      findsNothing,
    );
  });

  testWidgets('shows the Team section', (tester) async {
    await growViewport(tester);
    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();

    expect(find.text('team'), findsOneWidget);
    expect(find.textContaining('ABC123'), findsOneWidget);
  });

  testWidgets('lays out at phone width without throwing a layout error', (
    tester,
  ) async {
    // The reporting device: 1280x2856 @480dpi => 427x952 logical. Drives the
    // real screen, so a reintroduced infinite-height constraint fails here.
    tester.view.devicePixelRatio = 3.0;
    tester.view.physicalSize = const Size(1280, 2856);
    addTearDown(tester.view.reset);

    when(
      mockTeamRepository.getTeamSettings(any),
    ).thenAnswer((_) async => connectedSettings());

    await tester.pumpWidget(wrap(await baseOverrides()));
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: 'settings screen threw during layout',
    );
  });

  // Program Type is a property of the EVENT, not the scout: dashboard.dart
  // overwrites the preference with the event document's programType on every
  // Scout Match tap. An always-editable SegmentedButton therefore lied — pick
  // FTC against an FRC event and it silently reverted. The control must only
  // offer a choice while that choice is still real.
  group('program type', () {
    Event frcEvent() => Event(
      id: 'team1_2026test',
      name: '2026TEST',
      programType: 'FRC',
      tbaKey: '2026test',
      startDate: DateTime(2026, 1, 1),
      teamId: 'team1',
    );

    testWidgets('is a read-only block once the event document exists', (
      tester,
    ) async {
      await growViewport(tester);
      await tester.pumpWidget(
        wrap([
          ...await baseOverrides(),
          currentEventProvider.overrideWith((ref) => Stream.value(frcEvent())),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.text('FRC'), findsOneWidget);
      expect(find.text('FTC'), findsNothing);
      expect(find.textContaining('set by event'), findsOneWidget);
      expect(find.textContaining('An event is one program'), findsOneWidget);
    });

    testWidgets('stays editable when no event document exists yet', (
      tester,
    ) async {
      await growViewport(tester);
      await tester.pumpWidget(
        wrap([
          ...await baseOverrides(),
          currentEventProvider.overrideWith((ref) => Stream.value(null)),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('set by event'), findsNothing);
      expect(
        find.textContaining('the first one you save creates it'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(SegmentedButton<String>, 'FTC'),
        findsOneWidget,
      );
    });

    testWidgets('a failed event load leaves the control editable', (
      tester,
    ) async {
      // A wrong lock would strand an offline scout with no way to pick their
      // program; a wrong unlock only means the document wins, as it does today.
      await growViewport(tester);
      await tester.pumpWidget(
        wrap([
          ...await baseOverrides(),
          currentEventProvider.overrideWith(
            (ref) => Stream.error(Exception('offline')),
          ),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('set by event'), findsNothing);
      expect(
        find.widgetWithText(SegmentedButton<String>, 'FTC'),
        findsOneWidget,
      );
    });
  });

  // Regression: an admin switched the active team from 7461 to 23404, and the
  // section kept the previous team's sheet on screen: "Connected", its link,
  // and its id prefilled in the field. The section loaded once in initState.
  // Tapping save there would attach 7461's spreadsheet to 23404.
  group('active team switch', () {
    // In production isTeamAdminProvider reads the same auth state as the
    // active team, so admin-ness follows the fake team here as well.
    Future<ProviderContainer> pumpSwitchable(
      WidgetTester tester, {
      Set<String> adminOf = const {'team1', 'team2', 'team3'},
      List<Override> extra = const [],
    }) async {
      await growViewport(tester);
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        wrap([
          sharedPreferencesProvider.overrideWith((ref) => prefs),
          isTeamAdminProvider.overrideWith(
            (ref) => adminOf.contains(ref.watch(_fakeActiveTeamProvider)),
          ),
          currentUserIdProvider.overrideWith((ref) => 'alice'),
          currentTeamIdProvider.overrideWith(
            (ref) => ref.watch(_fakeActiveTeamProvider),
          ),
          currentEventIdProvider.overrideWith(
            (ref) => '${ref.watch(_fakeActiveTeamProvider)}_2026test',
          ),
          teamRepositoryProvider.overrideWith((ref) => mockTeamRepository),
          userTeamsProvider.overrideWith((ref) async => const <Team>[]),
          ...extra,
        ]),
      );
      return ProviderScope.containerOf(
        tester.element(find.byType(SettingsScreen)),
      );
    }

    String sheetFieldText(WidgetTester tester) =>
        tester.widget<TextField>(sheetField).controller!.text;

    void expectNotConfigured(WidgetTester tester) {
      expect(
        find.text("Not configured — matches aren't being exported."),
        findsOneWidget,
      );
      expect(find.text('Connected'), findsNothing);
      expect(find.textContaining('docs.google.com'), findsNothing);
      expect(sheetFieldText(tester), isEmpty);
      final backfill = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, 'backfill this event'),
      );
      expect(backfill.onPressed, isNull);
    }

    testWidgets("drops the previous team's sheet when the new team has none", (
      tester,
    ) async {
      when(
        mockTeamRepository.getTeamSettings('team1'),
      ).thenAnswer((_) async => connectedSettings());
      when(
        mockTeamRepository.getTeamSettings('team2'),
      ).thenAnswer((_) async => null);

      final container = await pumpSwitchable(tester);
      await tester.pumpAndSettle();
      expect(find.text('Connected'), findsOneWidget);
      expect(sheetFieldText(tester), 'abc123');

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();

      verify(mockTeamRepository.getTeamSettings('team2')).called(1);
      expectNotConfigured(tester);
    });

    testWidgets('shows the new team its own sheet', (tester) async {
      when(
        mockTeamRepository.getTeamSettings('team1'),
      ).thenAnswer((_) async => connectedSettings());
      when(mockTeamRepository.getTeamSettings('team2')).thenAnswer(
        (_) async => TeamSettings(
          teamId: 'team2',
          googleSheetId: 'team2sheet',
          createdBy: 'bob',
          createdAt: DateTime(2026, 1, 1),
        ),
      );

      final container = await pumpSwitchable(tester);
      await tester.pumpAndSettle();

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();

      expect(
        find.textContaining(
          'https://docs.google.com/spreadsheets/d/team2sheet',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('/d/abc123'), findsNothing);
      expect(sheetFieldText(tester), 'team2sheet');
    });

    testWidgets("ignores the old team's load if it lands after the switch", (
      tester,
    ) async {
      final team1Load = Completer<TeamSettings?>();
      when(
        mockTeamRepository.getTeamSettings('team1'),
      ).thenAnswer((_) => team1Load.future);
      when(
        mockTeamRepository.getTeamSettings('team2'),
      ).thenAnswer((_) async => null);

      final container = await pumpSwitchable(tester);
      await tester.pump();

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();

      team1Load.complete(connectedSettings());
      await tester.pumpAndSettle();

      expectNotConfigured(tester);
    });

    testWidgets("clears the old team's load-failure and save-error state", (
      tester,
    ) async {
      when(
        mockTeamRepository.getTeamSettings('team1'),
      ).thenAnswer((_) async => throw Exception('permission-denied'));
      when(
        mockTeamRepository.getTeamSettings('team2'),
      ).thenAnswer((_) async => null);
      when(
        mockTeamRepository.setTeamSheet(
          teamId: anyNamed('teamId'),
          sheetId: anyNamed('sheetId'),
        ),
      ).thenThrow(
        FirebaseFunctionsException(code: 'internal', message: 'team1 error'),
      );

      final container = await pumpSwitchable(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'save'));
      await tester.pumpAndSettle();
      expect(find.text("Couldn't check export status"), findsOneWidget);
      expect(find.text('team1 error'), findsOneWidget);

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();

      expect(find.text("Couldn't check export status"), findsNothing);
      expect(find.text('team1 error'), findsNothing);
      expectNotConfigured(tester);
    });

    testWidgets("ignores the old team's save if it lands after the switch", (
      tester,
    ) async {
      final team1Save = Completer<String>();
      when(
        mockTeamRepository.getTeamSettings(any),
      ).thenAnswer((_) async => null);
      when(
        mockTeamRepository.setTeamSheet(teamId: 'team1', sheetId: 'abc123'),
      ).thenAnswer((_) => team1Save.future);

      final container = await pumpSwitchable(tester);
      await tester.pumpAndSettle();
      await tester.enterText(sheetField, 'abc123');
      await tester.tap(find.widgetWithText(FilledButton, 'save'));
      await tester.pump();

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();

      team1Save.complete('abc123');
      await tester.pumpAndSettle();

      expectNotConfigured(tester);
      expect(find.widgetWithText(FilledButton, 'save'), findsOneWidget);
    });

    testWidgets(
      "ignores the old team's backfill if it lands after the switch",
      (tester) async {
        final team1Backfill = Completer<Map<String, dynamic>>();
        when(
          mockTeamRepository.getTeamSettings('team1'),
        ).thenAnswer((_) async => connectedSettings());
        when(mockTeamRepository.getTeamSettings('team2')).thenAnswer(
          (_) async => TeamSettings(
            teamId: 'team2',
            googleSheetId: 'team2sheet',
            createdBy: 'bob',
            createdAt: DateTime(2026, 1, 1),
          ),
        );
        when(
          mockTeamRepository.backfillEventToSheets(eventId: 'team1_2026test'),
        ).thenAnswer((_) => team1Backfill.future);

        final container = await pumpSwitchable(tester);
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(OutlinedButton, 'backfill this event'),
        );
        await tester.pump();
        expect(find.text('backfilling…'), findsOneWidget);

        container.read(_fakeActiveTeamProvider.notifier).select('team2');
        await tester.pumpAndSettle();

        // Team 2 has its own sheet, so its backfill button is usable at once.
        final backfill = tester.widget<OutlinedButton>(
          find.widgetWithText(OutlinedButton, 'backfill this event'),
        );
        expect(backfill.onPressed, isNotNull);

        team1Backfill.complete({
          'success': true,
          'eventId': 'team1_2026test',
          'syncedCount': 5,
          'failedCount': 0,
        });
        await tester.pumpAndSettle();

        expect(find.textContaining('Backfill complete'), findsNothing);
        // The backfill still ran against team 1's own event id.
        verify(
          mockTeamRepository.backfillEventToSheets(eventId: 'team1_2026test'),
        ).called(1);
      },
    );

    testWidgets("ignores the old team's failures after the switch", (
      tester,
    ) async {
      final team1Load = Completer<TeamSettings?>();
      final team1Save = Completer<String>();
      when(
        mockTeamRepository.getTeamSettings('team1'),
      ).thenAnswer((_) => team1Load.future);
      when(
        mockTeamRepository.getTeamSettings('team2'),
      ).thenAnswer((_) async => null);
      when(
        mockTeamRepository.setTeamSheet(teamId: 'team1', sheetId: 'abc123'),
      ).thenAnswer((_) => team1Save.future);

      final container = await pumpSwitchable(tester);
      await tester.pumpAndSettle();
      await tester.enterText(sheetField, 'abc123');
      await tester.tap(find.widgetWithText(FilledButton, 'save'));
      await tester.pump();

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();
      team1Load.completeError(Exception('permission-denied'));
      team1Save.completeError(
        FirebaseFunctionsException(code: 'internal', message: 'team1 error'),
      );
      await tester.pumpAndSettle();

      expect(find.text('team1 error'), findsNothing);
      expectNotConfigured(tester);
    });

    // The admin tapped backfill for team 1. The event id is read after the
    // wait, so without a check team 2's event would be exported instead.
    testWidgets('a backfill that still waits for the event code is dropped', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({PrefKeys.eventCode: '2026wasno'});
      final events = Completer<List<Event>>();
      when(
        mockTeamRepository.getTeamSettings(any),
      ).thenAnswer((_) async => connectedSettings());

      final container = await pumpSwitchable(
        tester,
        extra: [
          firestoreRepositoryProvider.overrideWith(
            (ref) => _SlowEventListRepository(events.future),
          ),
        ],
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'event code'),
        '2026casj',
      );
      await tester.pump();
      await tester.tap(
        find.widgetWithText(OutlinedButton, 'backfill this event'),
      );
      await tester.pump();

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();
      events.complete([]);
      await tester.pumpAndSettle();

      verifyNever(
        mockTeamRepository.backfillEventToSheets(eventId: anyNamed('eventId')),
      );
    });

    testWidgets('reloads the sheet when switching through a non-admin team', (
      tester,
    ) async {
      when(
        mockTeamRepository.getTeamSettings('team1'),
      ).thenAnswer((_) async => connectedSettings());
      when(
        mockTeamRepository.getTeamSettings(argThat(isNot('team1'))),
      ).thenAnswer((_) async => null);

      final container = await pumpSwitchable(
        tester,
        adminOf: const {'team1', 'team3'},
      );
      await tester.pumpAndSettle();
      expect(find.text('Connected'), findsOneWidget);

      container.read(_fakeActiveTeamProvider.notifier).select('team2');
      await tester.pumpAndSettle();
      expect(find.text('sheets export'), findsNothing);

      container.read(_fakeActiveTeamProvider.notifier).select('team3');
      await tester.pumpAndSettle();

      expect(find.text('sheets export'), findsOneWidget);
      expectNotConfigured(tester);
    });
  });
}
