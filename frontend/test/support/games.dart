import 'dart:convert';
import 'dart:io';

import 'package:frontend/data/games/bundled_games.g.dart';
import 'package:frontend/data/games/game.dart';

final frcGame = GameCatalog.bundled.games['frc-2026']!;
final ftcGame = GameCatalog.bundled.games['ftc-2026']!;

const starterId = 'frc-2099';

/// What `scripts/games.py publish` stores after somebody made a new FRC game.
/// No code in the app knows this game.
String publishedWithStarter() {
  final data = jsonDecode(bundledGamesJson) as Map<String, dynamic>;
  final starter = File('../scripts/starter_game.json')
      .readAsStringSync()
      .replaceFirst('"ID"', '"$starterId"')
      .replaceFirst('"PROGRAM"', '"FRC"');
  (data['games'] as List).add(jsonDecode(starter));
  // Both, so that a new game file does not change what the tests expect.
  data['current'] = {'FRC': starterId, 'FTC': 'ftc-2026'};
  return jsonEncode(data);
}

final catalogWithStarter = GameCatalog.parse(publishedWithStarter());
