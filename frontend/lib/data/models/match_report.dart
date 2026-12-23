import 'package:cloud_firestore/cloud_firestore.dart';

// These read a stored value and never throw. One report that throws stops the
// match list for the whole team. The app writes the right types, but an edit in
// the Firebase console can store "12" for 12.

num? _asNum(Object? value) {
  final number = value is String ? num.tryParse(value) : value;
  return number is num && number.isFinite ? number : null;
}

int? _asInt(Object? value) => _asNum(value)?.toInt();

bool _asBool(Object? value) =>
    value == true || (value is String && value.toLowerCase() == 'true');

String? _asString(Object? value) =>
    value is String || value is num || value is bool ? '$value' : null;

class MatchReport {
  final String id;
  final String matchId; // e.g. "qm1_4198"
  final int matchNumber;
  final int teamNumber;
  final String alliance; // 'Red' or 'Blue'
  final String scouterName;
  final Map<String, dynamic>
  gameData; // Includes robot_died, auto_fuel, teleop_fuel, etc.
  final String comments;
  final DateTime createdAt;
  final bool isSynced;
  final bool isDeleted;
  final String eventId;
  final String teamId;
  final String programType; // 'FRC' or 'FTC'

  // Common
  bool get robotDied => _asBool(gameData['robot_died']);

  /// True for an FTC report. The key checks catch a report whose
  /// programType was never set: `hive_tips_auto` marks a BIOBUZZ report,
  /// and `artifacts_auto` marks a legacy DECODE report still in Firestore.
  bool get isFtc =>
      programType == 'FTC' ||
      gameData.containsKey('hive_tips_auto') ||
      gameData.containsKey('artifacts_auto');
  int? get diedAtSeconds => _asInt(gameData['died_at_seconds']);
  String get diedReason => _asString(gameData['died_reason']) ?? '';

  // FRC getters
  int get autoFuel => _asInt(gameData['auto_fuel']) ?? 0;
  bool get autoTowerL1 => _asBool(gameData['auto_tower_l1']);
  int get teleopFuel => _asInt(gameData['teleop_fuel']) ?? 0;
  int get teleopTowerLevel => _asInt(gameData['teleop_tower_level']) ?? 0;
  int get defenseRating => _asInt(gameData['defense_rating']) ?? 0;
  int get driverSkill => _asInt(gameData['driver_skill']) ?? 0;
  int get drivetrainSpeed => _asInt(gameData['drivetrain_speed']) ?? 0;
  int get intakeSpeed => _asInt(gameData['intake_speed']) ?? 0;
  int get shooterSpeed => _asInt(gameData['shooter_speed']) ?? 0;
  String? get defenseCause => _asString(gameData['defense_cause']);
  bool get trenchTraverse => _asBool(gameData['trench_traverse']);
  bool get bumpTraverse => _asBool(gameData['bump_traverse']);
  bool get shootingRangeClose => _asBool(gameData['shooting_range_close']);
  bool get shootingRangeMid => _asBool(gameData['shooting_range_mid']);
  bool get shootingRangeFar => _asBool(gameData['shooting_range_far']);

  // FTC getters (2026-27 BIOBUZZ)
  bool get leave => _asBool(gameData['leave']);
  int get hiveTipsAuto => _asInt(gameData['hive_tips_auto']) ?? 0;
  int get hiveTipsTeleop => _asInt(gameData['hive_tips_teleop']) ?? 0;
  bool get flowerScore => _asBool(gameData['flower_score']);
  bool get flowerDescore => _asBool(gameData['flower_descore']);
  bool get pollenShooter => _asBool(gameData['pollen_shooter']);
  bool get nectarShooter => _asBool(gameData['nectar_shooter']);
  bool get park => _asBool(gameData['park']);
  double get driverQuality =>
      _asNum(gameData['driver_quality'])?.toDouble() ?? 0;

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
  });

  factory MatchReport.fromFirestore(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>;
    final gameData = data['gameData'];
    final createdAt = data['createdAt'];
    return MatchReport(
      id: doc.id,
      matchId: _asString(data['matchId']) ?? '',
      matchNumber: _asInt(data['matchNumber']) ?? 0,
      teamNumber: _asInt(data['teamNumber']) ?? 0,
      alliance: _asString(data['alliance']) ?? 'Red',
      scouterName: _asString(data['scouterName']) ?? '',
      gameData: gameData is Map<String, dynamic> ? gameData : {},
      comments: _asString(data['comments']) ?? '',
      createdAt: createdAt is Timestamp
          ? createdAt.toDate()
          : DateTime.tryParse('$createdAt') ?? DateTime.now(),
      isSynced: !doc.metadata.hasPendingWrites,
      isDeleted: _asBool(data['isDeleted']),
      eventId: _asString(data['eventId']) ?? '',
      teamId: _asString(data['teamId']) ?? '',
      programType: _asString(data['programType']) ?? 'FRC',
    );
  }

  factory MatchReport.fromJson(Map<String, dynamic> json) {
    final gameData = json['gameData'] as Map<String, dynamic>? ?? {};
    return MatchReport(
      id: json['id'] ?? '',
      matchId: json['matchId'] ?? '',
      matchNumber: json['matchNumber'] ?? 0,
      teamNumber: json['teamNumber'] ?? 0,
      alliance: json['alliance'] ?? 'Red',
      scouterName: json['scouterName'] ?? '',
      gameData: gameData,
      comments: json['comments'] ?? '',
      createdAt: DateTime.parse(
        json['createdAt'] ?? DateTime.now().toIso8601String(),
      ),
      isSynced: json['isSynced'] ?? false,
      isDeleted: json['isDeleted'] ?? false,
      eventId: json['eventId'] ?? '',
      teamId: json['teamId'] ?? '',
      programType: json['programType'] ?? 'FRC',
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
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'matchId': matchId,
      'matchNumber': matchNumber,
      'teamNumber': teamNumber,
      'alliance': alliance,
      'scouterName': scouterName,
      'gameData': gameData,
      'comments': comments,
      'createdAt': createdAt.toIso8601String(),
      'isSynced': isSynced,
      'isDeleted': isDeleted,
      'eventId': eventId,
      'teamId': teamId,
      'programType': programType,
    };
  }
}
