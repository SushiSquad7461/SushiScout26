import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/data/models/match_report.dart';
import 'package:frontend/presentation/screens/match_details.dart';
import 'package:frontend/presentation/widgets/match_search_delegate.dart';

MatchReport _match(int number, int team, String scouter) => MatchReport(
  id: 'teamA_e_qm${number}_$team',
  matchId: 'teamA_e_qm$number',
  matchNumber: number,
  teamNumber: team,
  alliance: 'Red',
  scouterName: scouter,
  gameData: const {'auto_fuel': 3},
  createdAt: DateTime(2026, 7, 22),
  eventId: 'teamA_e',
  teamId: 'teamA',
);

void main() {
  Future<void> openSearch(WidgetTester tester) async {
    final matches = [
      _match(1, 254, 'Alice'),
      _match(12, 971, 'Bob'),
      _match(30, 1254, 'Carol'),
    ];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showSearch(
                  context: context,
                  delegate: MatchSearchDelegate(matches),
                ),
                child: const Text('open search'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open search'));
    await tester.pumpAndSettle();
  }

  List<String> results(WidgetTester tester) => [
    for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
      (tile.title! as Text).data!,
  ];

  testWidgets('finds a report by team, match number or scout', (tester) async {
    await openSearch(tester);
    expect(results(tester), ['Team 254', 'Team 971', 'Team 1254']);

    for (final (query, found) in [
      ('254', ['Team 254', 'Team 1254']),
      ('12', ['Team 971', 'Team 1254']), // match 12, and team 1254
      ('30', ['Team 1254']),
      ('bOB', ['Team 971']),
      (' 971 ', ['Team 971']), // a phone keyboard adds a space after a word
    ]) {
      await tester.enterText(find.byType(TextField), query);
      await tester.pumpAndSettle();
      expect(results(tester), found, reason: query);

      // The search key of the keyboard keeps the same list.
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(results(tester), found, reason: '$query, submitted');
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('says when nothing matches, and clear shows all again', (
    tester,
  ) async {
    await openSearch(tester);
    await tester.enterText(find.byType(TextField), '9999');
    await tester.pumpAndSettle();
    expect(find.text('No matches found'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.clear));
    await tester.pumpAndSettle();
    expect(results(tester), hasLength(3));
  });

  testWidgets('a tap opens that report, and back leaves the search', (
    tester,
  ) async {
    await openSearch(tester);
    await tester.enterText(find.byType(TextField), 'bob');
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ListTile));
    await tester.pumpAndSettle();

    final details = tester.widget<MatchDetailsScreen>(
      find.byType(MatchDetailsScreen),
    );
    expect(details.match.id, 'teamA_e_qm12_971');

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('open search'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
  });
}
