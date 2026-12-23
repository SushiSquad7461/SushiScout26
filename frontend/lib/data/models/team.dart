import 'package:cloud_firestore/cloud_firestore.dart';

class Team {
  final String id;
  final String name;
  final String inviteCode;
  final String createdBy;

  /// The only person who can choose the admins and transfer the team. A team
  /// from before the owner role has no such field, and its creator owns it.
  final String ownerId;
  final DateTime createdAt;
  final bool isMasterTeam;
  final int memberCount;
  final DateTime? updatedAt;

  const Team({
    required this.id,
    required this.name,
    required this.inviteCode,
    required this.createdBy,
    String? ownerId,
    required this.createdAt,
    this.isMasterTeam = false,
    this.memberCount = 0,
    this.updatedAt,
  }) : ownerId = ownerId ?? createdBy;

  factory Team.fromFirestore(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>;
    return Team(
      id: doc.id,
      name: data['name'] ?? '',
      inviteCode: data['inviteCode'] ?? '',
      createdBy: data['createdBy'] ?? '',
      ownerId: data['ownerId'],
      createdAt: (data['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
      isMasterTeam: data['isMasterTeam'] ?? false,
      memberCount: data['memberCount'] ?? 0,
      updatedAt: (data['updatedAt'] as Timestamp?)?.toDate(),
    );
  }

  Map<String, dynamic> toFirestore() {
    return {
      'name': name,
      'inviteCode': inviteCode,
      'createdBy': createdBy,
      'ownerId': ownerId,
      'createdAt': Timestamp.fromDate(createdAt),
      'isMasterTeam': isMasterTeam,
      'memberCount': memberCount,
      'updatedAt': Timestamp.fromDate(DateTime.now()),
    };
  }

  Team copyWith({
    String? id,
    String? name,
    String? inviteCode,
    String? createdBy,
    String? ownerId,
    DateTime? createdAt,
    bool? isMasterTeam,
    int? memberCount,
    DateTime? updatedAt,
  }) {
    return Team(
      id: id ?? this.id,
      name: name ?? this.name,
      inviteCode: inviteCode ?? this.inviteCode,
      createdBy: createdBy ?? this.createdBy,
      ownerId: ownerId ?? this.ownerId,
      createdAt: createdAt ?? this.createdAt,
      isMasterTeam: isMasterTeam ?? this.isMasterTeam,
      memberCount: memberCount ?? this.memberCount,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// One person in a team, as the admin-only `list_team_members` callable
/// returns them.
class TeamMember {
  final String userId;
  final String role;
  final String displayName;
  final String email;

  const TeamMember({
    required this.userId,
    required this.role,
    this.displayName = '',
    this.email = '',
  });

  factory TeamMember.fromMap(Map<String, dynamic> map) {
    return TeamMember(
      userId: map['userId'] as String,
      role: (map['role'] as String?) ?? 'member',
      displayName: (map['displayName'] as String?) ?? '',
      email: (map['email'] as String?) ?? '',
    );
  }

  bool get isAdmin => role == 'admin';

  /// An email/password account has no display name, and a deleted account has
  /// neither a name nor an email address.
  String get label {
    if (displayName.isNotEmpty) return displayName;
    if (email.isNotEmpty) return email;
    return 'deleted account';
  }
}

class TeamSettings {
  final String teamId;
  final String? googleSheetId;
  final String? defaultEventCode;
  final Map<String, dynamic>? customFormConfig;
  final String createdBy;
  final DateTime createdAt;
  final DateTime? updatedAt;

  const TeamSettings({
    required this.teamId,
    this.googleSheetId,
    this.defaultEventCode,
    this.customFormConfig,
    required this.createdBy,
    required this.createdAt,
    this.updatedAt,
  });

  factory TeamSettings.fromFirestore(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>;
    return TeamSettings(
      teamId: doc.id,
      googleSheetId: data['googleSheetId'],
      defaultEventCode: data['defaultEventCode'],
      customFormConfig: data['customFormConfig'],
      createdBy: data['createdBy'] ?? '',
      createdAt: (data['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
      updatedAt: (data['updatedAt'] as Timestamp?)?.toDate(),
    );
  }

  Map<String, dynamic> toFirestore() {
    // googleSheetId is deliberately NOT emitted here: it is server-authoritative
    // and written only by the set_team_sheet callable (Admin SDK). Emitting
    // it as `googleSheetId: null` here (when a client's own copy doesn't
    // have it) used to be a landmine — the teamSettings update rule denies
    // any write that even touches this key, and null vs. an existing string
    // still shows up in diff().affectedKeys(). Any future
    // `set(settings.toFirestore(), merge: true)` from a client would be
    // denied outright. Omitting the key entirely avoids that.
    return {
      'defaultEventCode': defaultEventCode,
      'customFormConfig': customFormConfig,
      'createdBy': createdBy,
      'updatedAt': Timestamp.fromDate(DateTime.now()),
    };
  }
}
