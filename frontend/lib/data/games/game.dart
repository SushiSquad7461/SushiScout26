import 'dart:convert';

import '../models/event.dart';
import '../models/match_report.dart';
import '../models/stored_values.dart';
import 'bundled_games.g.dart';

/// The label of each stored `defense_cause`, as in
/// `functions/services/games.py`.
const defenseCauseLabels = {'broke': 'Robot Broke', 'strategic': 'Strategic'};

/// The rating that has a cause of defense under it. Every game has it.
const defenseRatingKey = 'defense_rating';

/// The phase lengths of one game's match. The timer takes one of these, so all
/// games share the widget and still follow their own field clock.
class MatchTiming {
  final int autoSeconds;

  /// The field-disabled pause between auto and teleop. The match clock holds
  /// through it.
  final int transitionSeconds;

  /// Teleop length, including the endgame window.
  final int teleopSeconds;

  /// How many seconds before the end the ENDGAME phase starts.
  final int endgameSeconds;

  const MatchTiming({
    required this.autoSeconds,
    required this.transitionSeconds,
    required this.teleopSeconds,
    required this.endgameSeconds,
  });

  /// The internal tick count that drives phases and progress. This is NOT
  /// the clock the scout sees — see [clockSeconds].
  int get totalSeconds => autoSeconds + transitionSeconds + teleopSeconds;

  /// What the match clock reads before the match starts.
  int get clockStartSeconds => autoSeconds + teleopSeconds;

  /// The match clock reading for [remaining] internal ticks. Auto counts
  /// down from [clockStartSeconds]. The clock then holds at the teleop
  /// length through the transition, as on a real field, and teleop counts
  /// down to 0:00. Teleop and endgame readings equal the internal count.
  int clockSeconds(int remaining) {
    if (remaining > totalSeconds - autoSeconds) {
      return remaining - transitionSeconds;
    }
    if (remaining > teleopSeconds) return teleopSeconds;
    return remaining;
  }
}

enum FieldType {
  counter,
  bool,
  select,
  rating,

  /// A stored value of a game that this app does not know. No form shows it.
  unknown,
}

enum GamePage {
  auto('autonomous'),
  teleop('teleop'),
  endgame('endgame');

  final String title;
  const GamePage(this.title);
}

class GameOption {
  final int value;
  final String label;

  const GameOption(this.value, this.label);
}

/// One thing that the scout records.
class GameField {
  /// The key in `gameData`.
  final String key;
  final FieldType type;
  final GamePage page;

  /// Fields that follow each other with the same group share a heading.
  final String? group;
  final String label;
  final String? help;

  /// The column in the exports. The sheet has the same one.
  final String column;

  /// Whether the scout can count several pieces for each tap.
  final bool steps;
  final List<GameOption> options;

  const GameField({
    required this.key,
    required this.type,
    required this.page,
    required this.label,
    String? column,
    this.group,
    this.help,
    this.steps = false,
    this.options = const [],
  }) : column = column ?? label;

  factory GameField._parse(Map<String, dynamic> data) {
    final type = FieldType.values.byName(data['type'] as String);
    final options = [
      for (final option in data['options'] as List? ?? const [])
        GameOption(option['value'] as int, option['label'] as String),
    ];
    if (type == FieldType.unknown ||
        (type == FieldType.select) != options.isNotEmpty) {
      throw const FormatException('A field has the wrong type');
    }
    return GameField(
      key: data['key'] as String,
      type: type,
      page: GamePage.values.byName(data['page'] as String),
      label: data['label'] as String,
      column: data['column'] as String?,
      group: data['group'] as String?,
      help: data['help'] as String?,
      steps: data['steps'] as bool? ?? false,
      options: options,
    );
  }

  /// The stored value, or what the form starts with if there is none. A bool, a
  /// number, or for an unknown game any text.
  Object read(Map<String, dynamic> gameData) {
    final stored = gameData[key];
    return switch (type) {
      FieldType.counter => asInt(stored) ?? 0,
      FieldType.bool => asBool(stored),
      FieldType.select => asInt(stored) ?? options.first.value,
      FieldType.rating => asNum(stored) ?? 0,
      FieldType.unknown => stored is num || stored is bool ? stored : '$stored',
    };
  }

  /// The value for a cell of an export. A number stays a number.
  Object cell(Map<String, dynamic> gameData) {
    final value = read(gameData);
    return type == FieldType.select ? _optionLabel(value) : value;
  }

  /// The value for a person.
  String text(Map<String, dynamic> gameData) => switch (cell(gameData)) {
    true => 'Yes',
    false => 'No',
    final value => type == FieldType.rating ? '$value/5' : '$value',
  };

  String _optionLabel(Object value) {
    for (final option in options) {
      if (option.value == value) return option.label;
    }
    return '$value';
  }
}

/// What the scouts record in one game. `docs/NEW_GAME.md` explains the files.
class GameDefinition {
  final String id;

  /// 'FRC' or 'FTC'.
  final String program;
  final MatchTiming timing;
  final List<GameField> fields;

  /// The keys in the order of the export columns, with `robot_died`.
  final List<String> columnOrder;
  final String _summary;

  /// False for [GameDefinition.unknown]. The form then cannot open.
  final bool isKnown;

  GameDefinition._({
    required this.id,
    required this.program,
    required this.timing,
    required this.fields,
    required this.columnOrder,
    required String summary,
    this.isKnown = true,
  }) : _summary = summary;

  factory GameDefinition._parse(Map<String, dynamic> data) {
    final timing = data['timing'] as Map<String, dynamic>;
    final fields = [
      for (final field in data['fields'] as List)
        GameField._parse(field as Map<String, dynamic>),
    ];
    final keys = {for (final field in fields) field.key};
    final order = (data['columnOrder'] as List?)?.cast<String>().toList();
    if (keys.length != fields.length ||
        !keys.contains(defenseRatingKey) ||
        (order != null && !order.toSet().containsAll(keys))) {
      throw const FormatException('The fields of a game are not correct');
    }
    return GameDefinition._(
      id: data['id'] as String,
      program: data['program'] as String,
      timing: MatchTiming(
        autoSeconds: timing['auto'] as int,
        transitionSeconds: timing['transition'] as int,
        teleopSeconds: timing['teleop'] as int,
        endgameSeconds: timing['endgame'] as int,
      ),
      fields: fields,
      columnOrder: order ?? [...keys, 'robot_died'],
      summary: data['summary'] as String,
    );
  }

  /// A game that is not on this device. Its reports show the stored keys, so
  /// that no value is hidden or left out of an export.
  factory GameDefinition.unknown(
    String id,
    String program,
    Iterable<Map<String, dynamic>> gameData,
  ) {
    const standard = {
      'robot_died',
      'defense_cause',
      'died_at_seconds',
      'died_reason',
    };
    final keys = {
      for (final data in gameData) ...data.keys,
    }.difference(standard).toList()..sort();
    return GameDefinition._(
      id: id,
      program: program,
      timing: const MatchTiming(
        autoSeconds: 0,
        transitionSeconds: 0,
        teleopSeconds: 0,
        endgameSeconds: 0,
      ),
      fields: [
        for (final key in keys)
          GameField(
            key: key,
            type: FieldType.unknown,
            page: GamePage.teleop,
            label: key,
          ),
      ],
      columnOrder: [...keys, 'robot_died'],
      summary: 'update the app to see this report',
      isKnown: false,
    );
  }

  bool get isFtc => program == 'FTC';

  GameField? field(String key) {
    for (final field in fields) {
      if (field.key == key) return field;
    }
    return null;
  }

  /// The fields of [page] in runs that share a group.
  List<(String?, List<GameField>)> groupsOf(GamePage page) {
    final groups = <(String?, List<GameField>)>[];
    for (final field in fields) {
      if (field.page != page) continue;
      if (groups.isEmpty || groups.last.$1 != field.group) {
        groups.add((field.group, []));
      }
      groups.last.$2.add(field);
    }
    return groups;
  }

  /// One line about a report, for the match list.
  String summaryOf(Map<String, dynamic> gameData) {
    if (!fields.any((field) => gameData.containsKey(field.key))) {
      return 'no data recorded';
    }
    return _summary.replaceAllMapped(
      RegExp(r'\{(.*?)\}'),
      (match) => field(match[1]!)?.text(gameData) ?? '',
    );
  }
}

/// Every game that this app knows, and the one that a new event gets.
class GameCatalog {
  /// The format that this app reads. The same number as `FORMAT` in
  /// `functions/services/games.py`.
  static const format = 1;

  /// The games that came with this app. They apply until the first connection.
  static final GameCatalog bundled = GameCatalog.parse(bundledGamesJson);

  final Map<String, GameDefinition> games;
  final Map<String, String> _current;
  final Map<String, String> _legacy;

  GameCatalog._(this.games, this._current, this._legacy);

  /// Throws a [FormatException] if [text] is not a catalog that this app can
  /// read. `scripts/games.py` checks a game before it publishes it.
  factory GameCatalog.parse(String text) {
    try {
      final data = jsonDecode(text) as Map<String, dynamic>;
      if (data['format'] != format) {
        throw const FormatException('The games have another format');
      }
      final games = {
        for (final item in data['games'] as List)
          (item as Map<String, dynamic>)['id'] as String: GameDefinition._parse(
            item,
          ),
      };
      Map<String, String> role(String name) {
        final ids = (data[name] as Map<String, dynamic>).cast<String, String>();
        for (final program in ['FRC', 'FTC']) {
          if (games[ids[program]]?.program != program) {
            throw FormatException('No $name game for $program');
          }
        }
        return ids;
      }

      return GameCatalog._(games, role('current'), role('legacy'));
    } on FormatException {
      rethrow;
    } catch (_) {
      // A wrong type or an unknown name. The error can quote the text.
      throw const FormatException('The games cannot be read');
    }
  }

  static String _program(String programType) =>
      programType == 'FTC' ? 'FTC' : 'FRC';

  /// The game that a new event of this program gets.
  GameDefinition current(String programType) =>
      games[_current[_program(programType)]]!;

  /// The game of an event from before the events had a game.
  GameDefinition legacy(String programType) =>
      games[_legacy[_program(programType)]]!;

  /// The game of an event, or null if this app does not know it yet. The same
  /// rules as `Catalog.resolve` in `functions/services/games.py`.
  GameDefinition? ofEvent(Event event) {
    if (event.gameId.isEmpty) return legacy(event.programType);
    final game = games[event.gameId];
    // An admin corrected the program of the event.
    if (game != null && game.program != _program(event.programType)) {
      return current(event.programType);
    }
    return game;
  }

  /// The game that a report was made with. It can differ from the game of the
  /// event, and only this one fits the stored values.
  GameDefinition ofReport(MatchReport report) => _ofReports([report]);

  GameDefinition _ofReports(List<MatchReport> reports) {
    final report = reports.first;
    if (report.gameId.isEmpty) return legacy(report.isFtc ? 'FTC' : 'FRC');
    return games[report.gameId] ??
        GameDefinition.unknown(
          report.gameId,
          _program(report.programType),
          reports.map((report) => report.gameData),
        );
  }

  /// The reports of each game, in the order of first appearance. The games have
  /// different columns, so each one needs its own table.
  Map<GameDefinition, List<MatchReport>> group(Iterable<MatchReport> reports) {
    final groups = <String, List<MatchReport>>{};
    for (final report in reports) {
      final id = report.gameId.isEmpty ? ofReport(report).id : report.gameId;
      (groups[id] ??= []).add(report);
    }
    return {for (final group in groups.values) _ofReports(group): group};
  }
}
