import 'package:cloud_firestore/cloud_firestore.dart';

import 'stored_values.dart';

class MatchReport {
  final String id;
  final String matchId; // e.g. "qm1_4198"
  final int matchNumber;
  final int teamNumber;
  final String alliance; // 'Red' or 'Blue'
  final String scouterName;
  final Map<String, dynamic>
  gameData; // The fields of the game (data/games), and robot_died etc.
  final String comments;
  final DateTime createdAt;
  final bool isSynced;
  final bool isDeleted;
  final String eventId;
  final String teamId;
  final String programType; // 'FRC' or 'FTC'

  /// The game that the report was made with. Empty for a report from before
  /// 1.1.0. Use `GameCatalog.ofReport` to read it.
  final String gameId;

  // Common
  bool get robotDied => asBool(gameData['robot_died']);

  /// True for an FTC report with no [gameId]. The key checks catch a report whose
  /// programType was never set: `hive_tips_auto` marks a BIOBUZZ report,
  /// and `artifacts_auto` marks a legacy DECODE report still in Firestore.
  bool get isFtc =>
      programType == 'FTC' ||
      gameData.containsKey('hive_tips_auto') ||
      gameData.containsKey('artifacts_auto');
  int? get diedAtSeconds => asInt(gameData['died_at_seconds']);
  String get diedReason => asString(gameData['died_reason']) ?? '';

  String? get defenseCause => asString(gameData['defense_cause']);

  MatchReport({
    required this.id,
    required this.matchId,
    required this.matchNumber,
    required this.teamNumber,
    required this.alliance,
    required this.scouterName,
    required this.gameData,
    this.comments = '',
    required this.createdAt,
    this.isSynced = false,
    this.isDeleted = false,
    this.eventId = '',
    this.teamId = '',
    this.programType = 'FRC',
    this.gameId = '',
  });

  factory MatchReport.fromFirestore(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>;
    final gameData = data['gameData'];
    final createdAt = data['createdAt'];
    return MatchReport(
      id: doc.id,
      matchId: asString(data['matchId']) ?? '',
      matchNumber: asInt(data['matchNumber']) ?? 0,
      teamNumber: asInt(data['teamNumber']) ?? 0,
      alliance: asString(data['alliance']) ?? 'Red',
      scouterName: asString(data['scouterName']) ?? '',
      gameData: gameData is Map<String, dynamic> ? gameData : {},
      comments: asString(data['comments']) ?? '',
      createdAt: createdAt is Timestamp
          ? createdAt.toDate()
          : DateTime.tryParse('$createdAt') ?? DateTime.now(),
      isSynced: !doc.metadata.hasPendingWrites,
      isDeleted: asBool(data['isDeleted']),
      eventId: asString(data['eventId']) ?? '',
      teamId: asString(data['teamId']) ?? '',
      programType: asString(data['programType']) ?? 'FRC',
      gameId: asString(data['gameId']) ?? '',
    );
  }

  Map<String, dynamic> toFirestore() {
    return {
      'matchId': matchId,
      'matchNumber': matchNumber,
      'teamNumber': teamNumber,
      'alliance': alliance,
      'scouterName': scouterName,
      'gameData': gameData,
      'comments': comments,
      'createdAt': Timestamp.fromDate(createdAt),
      'isDeleted': isDeleted,
      'eventId': eventId,
      'teamId': teamId,
      'programType': programType,
      if (gameId.isNotEmpty) 'gameId': gameId,
    };
  }

  MatchReport copyWith({
    String? id,
    String? matchId,
    int? matchNumber,
    int? teamNumber,
    String? alliance,
    String? scouterName,
    Map<String, dynamic>? gameData,
    String? comments,
    DateTime? createdAt,
    bool? isSynced,
    bool? isDeleted,
    String? eventId,
    String? teamId,
    String? programType,
    String? gameId,
  }) {
    return MatchReport(
      id: id ?? this.id,
      matchId: matchId ?? this.matchId,
      matchNumber: matchNumber ?? this.matchNumber,
      teamNumber: teamNumber ?? this.teamNumber,
      alliance: alliance ?? this.alliance,
      scouterName: scouterName ?? this.scouterName,
      gameData: gameData ?? this.gameData,
      comments: comments ?? this.comments,
      createdAt: createdAt ?? this.createdAt,
      isSynced: isSynced ?? this.isSynced,
      isDeleted: isDeleted ?? this.isDeleted,
      eventId: eventId ?? this.eventId,
      teamId: teamId ?? this.teamId,
      programType: programType ?? this.programType,
      gameId: gameId ?? this.gameId,
    );
  }
}
