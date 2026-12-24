import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import '../../core/auth/auth_exceptions.dart';
import '../../core/sync_version.dart';
import '../../core/tracing.dart';
import '../models/team.dart';

class TeamRepository {
  final FirebaseFirestore _firestore;
  final FirebaseFunctions _functions;

  TeamRepository({FirebaseFirestore? firestore, FirebaseFunctions? functions})
    : _firestore = firestore ?? FirebaseFirestore.instance,
      _functions = functions ?? FirebaseFunctions.instance;

  /// Creates a team via the server-side `create_team` callable. Rules
  /// forbid clients from writing team/membership docs directly, and the
  /// callable is what sets the `teams` custom auth claim.
  Future<Team> createTeam({
    required String name,
    required String createdBy,
    bool isMasterTeam = false,
  }) async {
    try {
      final callable = _functions.httpsCallable('create_team');
      final result = await traced(
        'create_team',
        'function.call',
        () => callable.call<dynamic>({
          'name': name,
          'isMasterTeam': isMasterTeam,
          'syncVersion': syncVersion,
        }),
      );
      return _teamFromCallable(result.data);
    } on FirebaseFunctionsException catch (e) {
      _mapFunctionsError(e);
    }
  }

  /// Joins a team via the server-side `join_team` callable.
  Future<Team?> joinTeamByCode({
    required String inviteCode,
    required String userId,
  }) async {
    try {
      final callable = _functions.httpsCallable('join_team');
      final result = await traced(
        'join_team',
        'function.call',
        () => callable.call<dynamic>({
          'inviteCode': inviteCode,
          'syncVersion': syncVersion,
        }),
      );
      return _teamFromCallable(result.data);
    } on FirebaseFunctionsException catch (e) {
      _mapFunctionsError(e);
    }
  }

  /// Waits until every saved report has arrived. Call this before a leave: the
  /// server then refuses each report that this person saved offline, and the
  /// only copy is lost.
  Future<void> waitForUploads() async {
    try {
      await _firestore.waitForPendingWrites().timeout(
        const Duration(seconds: 10),
      );
    } on TimeoutException {
      throw const AuthException(
        'Some reports are still waiting to upload. Connect to the internet, '
        'wait for the upload, then leave the team.',
      );
    }
  }

  /// Leaves a team via the server-side `leave_team` callable.
  Future<void> leaveTeam({
    required String teamId,
    required String userId,
  }) async {
    try {
      final callable = _functions.httpsCallable('leave_team');
      await traced(
        'leave_team',
        'function.call',
        () => callable.call<dynamic>({'teamId': teamId}),
      );
    } on FirebaseFunctionsException catch (e) {
      _mapFunctionsError(e);
    }
  }

  Team _teamFromCallable(dynamic data) {
    final map = Map<String, dynamic>.from(data as Map);
    return Team(
      id: map['teamId'] as String,
      name: (map['name'] as String?) ?? '',
      inviteCode: (map['inviteCode'] as String?) ?? '',
      createdBy: (map['createdBy'] as String?) ?? '',
      ownerId: map['ownerId'] as String?,
      createdAt: DateTime.now(),
      isMasterTeam: (map['isMasterTeam'] as bool?) ?? false,
      memberCount: (map['memberCount'] as int?) ?? 1,
    );
  }

  /// Maps a callable error to the AuthException the UI already handles.
  Never _mapFunctionsError(FirebaseFunctionsException e) {
    switch (e.code) {
      case 'not-found':
        throw const AuthExceptionInvalidInviteCode();
      case 'already-exists':
        throw const AuthExceptionAlreadyInTeam();
      case 'failed-precondition':
        throw const AuthExceptionCannotLeaveTeam();
      default:
        throw AuthException(e.message ?? 'Team operation failed');
    }
  }

  Future<Team?> getTeam(String teamId) async {
    final doc = await _firestore.collection('teams').doc(teamId).get();
    if (doc.exists) {
      return Team.fromFirestore(doc);
    }
    return null;
  }

  Future<List<Team>> getUserTeams(String userId) async {
    final userDoc = await _firestore.collection('users').doc(userId).get();
    final userData = userDoc.data();
    if (userData == null || userData['teamMemberships'] == null) {
      return [];
    }

    final teamIds = (userData['teamMemberships'] as Map).keys.toList();
    if (teamIds.isEmpty) return [];

    final teams = <Team>[];
    FirebaseException? failure;
    for (final teamId in teamIds) {
      try {
        final teamDoc = await _firestore.collection('teams').doc(teamId).get();
        if (teamDoc.exists) {
          teams.add(Team.fromFirestore(teamDoc));
        }
      } on FirebaseException catch (e) {
        // Offline, a team that was never open on this device has no cached
        // document. The person can still switch between the others.
        failure = e;
      }
    }
    if (teams.isEmpty && failure != null) throw failure;
    return teams;
  }

  Future<TeamSettings?> getTeamSettings(String teamId) async {
    final doc = await _firestore.collection('teamSettings').doc(teamId).get();
    if (doc.exists) {
      return TeamSettings.fromFirestore(doc);
    }
    return null;
  }

  /// Point the team's Sheets export at [sheetId] (a full Sheets URL or a
  /// bare id). Server-side only: rules deny client writes to googleSheetId.
  ///
  /// Errors are intentionally left unmapped: `set_team_sheet`'s
  /// failed-precondition message names the exact service-account address
  /// the user must share the sheet with, and callers surface `e.toString()`
  /// verbatim. Routing this through `_mapFunctionsError` (written for the
  /// team create/join/leave flows) would replace that message with an
  /// unrelated generic one.
  Future<String> setTeamSheet({
    required String teamId,
    required String sheetId,
  }) async {
    final callable = _functions.httpsCallable('set_team_sheet');
    final result = await traced(
      'set_team_sheet',
      'function.call',
      () => callable.call<Map<String, dynamic>>({
        'teamId': teamId,
        'sheetId': sheetId,
      }),
    );
    return result.data['googleSheetId'] as String;
  }

  /// Triggers a one-time backfill of an event's existing matches into the
  /// team's connected sheet via the `backfill_event_to_sheets` callable.
  ///
  /// Returns `{success, eventId, syncedCount, failedCount}`.
  Future<Map<String, dynamic>> backfillEventToSheets({
    required String eventId,
  }) async {
    // A full event takes longer than the 60 second default.
    final callable = _functions.httpsCallable(
      'backfill_event_to_sheets',
      options: HttpsCallableOptions(timeout: const Duration(minutes: 9)),
    );
    final result = await traced(
      'backfill_event_to_sheets',
      'function.call',
      () => callable.call<Map<String, dynamic>>({'eventId': eventId}),
    );
    return result.data;
  }

  /// Rotates the team's invite code via the server-side
  /// `regenerate_invite_code` callable, and returns the new code.
  ///
  /// This was a direct client transaction on `teams/{teamId}` whose only
  /// authorization was a client-side `createdBy == requestingUserId` check —
  /// which the rules did not back, so any member could both bypass it and
  /// rewrite `createdBy` itself. The code was also generated with dart:math
  /// `Random()` (not a CSPRNG) over 6 characters, with no uniqueness check
  /// against other teams. All three are now the server's job.
  Future<String> regenerateInviteCode({
    required String teamId,
    required String requestingUserId,
  }) async {
    try {
      final callable = _functions.httpsCallable('regenerate_invite_code');
      final result = await traced(
        'regenerate_invite_code',
        'function.call',
        () => callable.call<Map<String, dynamic>>({'teamId': teamId}),
      );
      return result.data['inviteCode'] as String;
    } on FirebaseFunctionsException catch (e) {
      if (e.code == 'permission-denied') {
        throw const AuthException(
          'Only a team admin can regenerate the invite code',
        );
      }
      _mapFunctionsError(e);
    }
  }

  /// The people in a team. Admin-only: the server refuses plain members,
  /// because the list holds email addresses.
  Future<List<TeamMember>> listMembers(String teamId) async {
    try {
      final callable = _functions.httpsCallable('list_team_members');
      final result = await traced(
        'list_team_members',
        'function.call',
        () => callable.call<dynamic>({'teamId': teamId}),
      );
      final members = (result.data as Map)['members'] as List;
      return [
        for (final member in members)
          TeamMember.fromMap(Map<String, dynamic>.from(member as Map)),
      ];
    } on FirebaseFunctionsException catch (e) {
      throw AuthException(e.message ?? "Couldn't load the team's members");
    }
  }

  /// Removes another person from a team via the server-side
  /// `remove_team_member` callable. The callable also changes the invite
  /// code, because the removed person knows the current one.
  ///
  /// This does not use [_mapFunctionsError]: its messages describe the
  /// create, join, and leave flows.
  Future<void> removeMember({
    required String teamId,
    required String userId,
  }) async {
    try {
      final callable = _functions.httpsCallable('remove_team_member');
      await traced(
        'remove_team_member',
        'function.call',
        () => callable.call<dynamic>({'teamId': teamId, 'userId': userId}),
      );
    } on FirebaseFunctionsException catch (e) {
      throw AuthException(e.message ?? "Couldn't remove that person");
    }
  }

  /// Deletes a team for good, via the server-side `delete_team` callable.
  /// Owner-only. The server compares [typedNumber] with the team number.
  Future<void> deleteTeam({
    required String teamId,
    required String typedNumber,
  }) async {
    try {
      // A big team takes longer than the 60 second default.
      final callable = _functions.httpsCallable(
        'delete_team',
        options: HttpsCallableOptions(timeout: const Duration(minutes: 9)),
      );
      await traced(
        'delete_team',
        'function.call',
        () => callable.call<dynamic>({'teamId': teamId, 'name': typedNumber}),
      );
    } on FirebaseFunctionsException catch (e) {
      throw AuthException(e.message ?? "Couldn't delete the team");
    }
  }

  /// Makes another person an admin or a regular member, via the server-side
  /// `set_team_member_role` callable. Owner-only. [role] is `admin` or
  /// `member`.
  Future<void> setMemberRole({
    required String teamId,
    required String userId,
    required String role,
  }) async {
    try {
      final callable = _functions.httpsCallable('set_team_member_role');
      await traced(
        'set_team_member_role',
        'function.call',
        () => callable.call<dynamic>({
          'teamId': teamId,
          'userId': userId,
          'role': role,
        }),
      );
    } on FirebaseFunctionsException catch (e) {
      throw AuthException(e.message ?? "Couldn't change that person's role");
    }
  }

  /// Gives the team to another member, via the server-side
  /// `transfer_team_ownership` callable. Owner-only. The caller stays an admin.
  Future<void> transferOwnership({
    required String teamId,
    required String userId,
  }) async {
    try {
      final callable = _functions.httpsCallable('transfer_team_ownership');
      await traced(
        'transfer_team_ownership',
        'function.call',
        () => callable.call<dynamic>({'teamId': teamId, 'userId': userId}),
      );
    } on FirebaseFunctionsException catch (e) {
      throw AuthException(e.message ?? "Couldn't transfer the team");
    }
  }
}
