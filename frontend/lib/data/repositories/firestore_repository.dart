import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import '../../core/logger.dart';
import '../../core/sync_version.dart';
import '../models/event.dart';
import '../models/match_report.dart';
import 'rejected_writes.dart';
import 'scouting_repository.dart';

/// A snapshot of an event's matches plus whether it came from the local cache.
///
/// `isFromCache` is Firestore's own answer to "am I reaching the server?" — it
/// is true when the stream is not live, including on a captive-portal network
/// where the device is associated with wifi but nothing gets through.
class MatchesView {
  final List<MatchReport> matches;
  final bool isFromCache;

  const MatchesView({required this.matches, required this.isFromCache});
}

class FirestoreRepository implements ScoutingRepository {
  final FirebaseFirestore _firestore;
  final String? teamId;
  final Logger _logger = const Logger('FIRESTORE');

  final void Function(RejectedWrite write)? _onWriteRejected;
  final void Function(String matchId, MatchWriteKind kind)? _onMatchWrite;

  FirestoreRepository(
    this._firestore, {
    this.teamId,
    void Function(RejectedWrite write)? onWriteRejected,
    void Function(String matchId, MatchWriteKind kind)? onMatchWrite,
  }) : _onWriteRejected = onWriteRejected,
       _onMatchWrite = onMatchWrite;

  /// Issues a Firestore write WITHOUT blocking on the server acknowledgement.
  ///
  /// Firestore applies a mutation to its on-disk cache synchronously, so the
  /// data is durable the instant `set`/`delete` is called and local listeners
  /// fire right away. The returned Future only completes when the SERVER acks
  /// the write — which never happens while offline — so `await`-ing it hangs
  /// the UI forever (the scouting form's "Saving…" spinner never stops at a
  /// venue with no connectivity). We fire the write and report any eventual
  /// failure later instead. This is the offline-first contract the deleted
  /// SyncManager used to provide with its local queue; without it, collapsing
  /// to Firestore-only would regress offline saves. Verified on-device
  /// (airplane mode) because no mock can reproduce the offline-never-resolves
  /// behaviour — fake_cloud_firestore always resolves writes immediately.
  ///
  /// Firestore retries connection problems by itself, so an error here means
  /// the server refused the write and the local copy is already rolled back.
  /// [onRejected] runs then. Omit it for writes that lose no scouting data.
  void _fireWrite(
    Future<void> Function() write, {
    void Function()? onRejected,
  }) {
    unawaited(
      write().catchError((Object e) {
        _logger.e('Firestore rejected a write', error: e);
        onRejected?.call();
      }),
    );
  }

  /// Fires a save or an edit of a match report. [failure] is what to tell the
  /// scout if the server refuses it.
  void _fireReportWrite(
    String matchId,
    MatchWriteKind kind,
    Future<void> Function() write, {
    required String failure,
  }) {
    // A retry calls only `send`: it repeats an old write, so it must not
    // replace other rejected writes.
    void send() => _fireWrite(
      write,
      onRejected: () => _onWriteRejected?.call(
        RejectedWrite(
          matchId: matchId,
          kind: kind,
          message: failure,
          retry: send,
        ),
      ),
    );
    send();
    _onMatchWrite?.call(matchId, kind);
  }

  static String _reportLabel(MatchReport match) =>
      'Match ${match.matchNumber} · Team ${match.teamNumber}';

  /// Builds a base query on the matches collection, filtered by eventId and
  /// optionally by teamId if one was provided at construction time.
  Query<Map<String, dynamic>> _matchesQuery(
    String eventId, {
    required bool isDeleted,
  }) {
    Query<Map<String, dynamic>> query = _firestore
        .collection('matches')
        .where('eventId', isEqualTo: eventId)
        .where('isDeleted', isEqualTo: isDeleted);
    if (teamId != null && teamId!.isNotEmpty) {
      query = query.where('teamId', isEqualTo: teamId);
    }
    return query.orderBy('createdAt', descending: true);
  }

  /// Watches matches along with the snapshot metadata needed for connection
  /// status. Uses `includeMetadataChanges` so an online/offline transition
  /// emits even when no document changed.
  Stream<MatchesView> watchMatchesView(String eventId) {
    return _matchesQuery(eventId, isDeleted: false)
        .snapshots(includeMetadataChanges: true)
        .map(
          (snapshot) => MatchesView(
            matches: snapshot.docs
                .map((doc) => MatchReport.fromFirestore(doc))
                .toList(),
            isFromCache: snapshot.metadata.isFromCache,
          ),
        );
  }

  @override
  Stream<List<MatchReport>> watchMatches(String eventId) {
    return watchMatchesView(eventId).map((view) => view.matches);
  }

  @override
  Stream<List<MatchReport>> watchTrash(String eventId) {
    return _matchesQuery(eventId, isDeleted: true).snapshots().map(
      (snapshot) =>
          snapshot.docs.map((doc) => MatchReport.fromFirestore(doc)).toList(),
    );
  }

  @override
  Future<List<MatchReport>> getMatches(String eventId) async {
    final snapshot = await _matchesQuery(eventId, isDeleted: false).get();
    return snapshot.docs.map((doc) => MatchReport.fromFirestore(doc)).toList();
  }

  /// [newEventGameId] is the game for the event, if this report creates it. It can
  /// differ from the game of the report: a scout who opened the form offline can
  /// have the form of last season, and the event must not keep that for everyone.
  @override
  Future<void> createMatch(
    String eventId,
    MatchReport match, {
    String? newEventGameId,
  }) async {
    _logger.d('Writing match to: matches/${match.id}');

    final programType = await _getOrCreateEvent(
      eventId,
      fallbackProgramType: match.programType,
      gameId: newEventGameId ?? match.gameId,
      teamId: teamId,
    );

    final prepared = _prepareForFirestore(
      match,
      eventId,
      programType,
      teamId: teamId,
    );
    final payload = _stamped(prepared.toFirestore());
    _fireReportWrite(
      match.id,
      MatchWriteKind.create,
      () => _firestore
          .collection('matches')
          .doc(match.id)
          .set(payload, SetOptions(merge: true)),
      failure: '${_reportLabel(match)} was not saved',
    );
  }

  /// Adds the sync stamp, so send every match payload through this. Adds the
  /// teamId too, if the payload has none (trash and restore).
  ///
  /// The teamId does not let a trash or a restore bring back a report that
  /// another device deleted for good. That write is then a create, and the
  /// create rule refuses it, because it has no eventId.
  Map<String, dynamic> _stamped(Map<String, dynamic> data) {
    final stamped = <String, dynamic>{...data, ...syncStamp()};
    if (!stamped.containsKey('teamId') &&
        teamId != null &&
        teamId!.isNotEmpty) {
      stamped['teamId'] = teamId;
    }
    return stamped;
  }

  /// Prepares a match for Firestore by merging robot_died into gameData
  /// and setting eventId + programType + teamId.
  MatchReport _prepareForFirestore(
    MatchReport match,
    String eventId,
    String programType, {
    String? teamId,
  }) {
    final gameData = Map<String, dynamic>.from(match.gameData)
      ..['robot_died'] = match.robotDied;
    return match.copyWith(
      gameData: gameData,
      eventId: eventId,
      programType: programType,
      teamId: teamId ?? match.teamId,
    );
  }

  /// Gets the event's programType, creating the event document if needed.
  /// Combines getEvent + ensureEventExists into a single read to avoid double-reads.
  Future<String> _getOrCreateEvent(
    String eventId, {
    String fallbackProgramType = 'FRC',
    String gameId = '',
    String? teamId,
  }) async {
    final eventDoc = _firestore.collection('events').doc(eventId);
    DocumentSnapshot<Map<String, dynamic>> docSnapshot;
    try {
      // Bounded to match the caller-side read in match_details.dart's
      // _openEditForm — a captive-portal network can leave a `.get()`
      // pending indefinitely rather than throwing `unavailable`, and this
      // ancillary read must not be allowed to block a save longer than that.
      docSnapshot = await eventDoc.get().timeout(const Duration(seconds: 5));
    } on TimeoutException {
      _logger.w(
        'Event read timed out; using fallback programType',
        data: {'eventId': eventId},
      );
      return fallbackProgramType;
    } on FirebaseException catch (e, stackTrace) {
      // This read exists only to double-check a programType the caller
      // already supplies, and to opportunistically auto-create the event doc.
      // Firestore's own write queue already makes match writes durable and
      // offline-safe (see firestore_repository_offline_write_test.dart) — an
      // ancillary read must not be allowed to override that guarantee. The
      // matches stream (not the events collection) is what usually populates
      // a device's cache, so a device can be offline with this match cached
      // but its parent event doc not: that cache miss makes Firestore throw
      // `unavailable` here. Fall back to the caller's programType and skip
      // auto-create (we can't tell offline whether the event already exists
      // remotely, and a wrong guess would risk clobbering its real fields).
      if (e.code == 'unavailable') {
        _logger.w(
          'Event not cached and client is offline; using fallback programType',
          error: e,
          data: {'eventId': eventId},
        );
        return fallbackProgramType;
      }
      _logger.e(
        'Failed to get or create event',
        error: e,
        stackTrace: stackTrace,
      );
      rethrow;
    }

    if (docSnapshot.exists) {
      return Event.fromFirestore(docSnapshot).programType;
    }

    _logger.i('Auto-creating an event', data: {'eventId': eventId});
    final rawCode = Event.rawCodeFromComposite(eventId, teamId);
    _fireWrite(
      () => eventDoc.set({
        'name': rawCode,
        'programType': fallbackProgramType,
        // Decides the columns of the event's sheet, and the form of the next
        // scouts.
        if (gameId.isNotEmpty) 'gameId': gameId,
        'tbaKey': rawCode,
        'startDate': Timestamp.fromDate(DateTime.now()),
        'createdAt': Timestamp.fromDate(DateTime.now()),
        'teamId': teamId ?? '',
        'autoCreated': true,
        ...syncStamp(),
      }, SetOptions(merge: true)),
    );
    return fallbackProgramType;
  }

  @override
  Future<void> updateMatch(String eventId, MatchReport match) async {
    _logger.d('Updating match at: matches/${match.id}');

    final programType = await _getOrCreateEvent(
      eventId,
      fallbackProgramType: match.programType,
      gameId: match.gameId,
      teamId: teamId,
    );

    final prepared = _prepareForFirestore(
      match,
      eventId,
      programType,
      teamId: teamId,
    );
    // Editing a match only ever carries a frozen isDeleted snapshot from
    // whenever the scout opened the wizard (see match_details.dart's
    // _openEditForm doc comment). Omitting it from the write payload — with
    // an update leaving the field untouched server-side — stops a slow
    // edit from silently resurrecting a match another scout trashed in the
    // meantime; trashMatch/restoreMatch remain the only writers of isDeleted.
    final payload = _stamped(prepared.toFirestore()..remove('isDeleted'));
    // An update, not a set with merge. If another device deleted the report for
    // good, the server refuses the update and the scout gets a warning. A set
    // would make a new document without isDeleted, which no list shows.
    //
    // An update replaces the whole gameData map. So the forms copy the keys
    // that they do not know from the stored report.
    _fireReportWrite(
      match.id,
      MatchWriteKind.update,
      () => _firestore.collection('matches').doc(match.id).update(payload),
      failure: 'Changes to ${_reportLabel(match)} were not saved',
    );
  }

  /// [onRejected] runs if the server refuses the write.
  @override
  Future<void> trashMatch(
    String eventId,
    String matchId, {
    void Function()? onRejected,
  }) async {
    _logger.d('Trashing match: $matchId');
    // If another device just deleted the report for good, the rules refuse
    // this write, and the report stays deleted (see _stamped).
    _fireWrite(
      () => _firestore
          .collection('matches')
          .doc(matchId)
          .set(_stamped({'isDeleted': true}), SetOptions(merge: true)),
      onRejected: onRejected,
    );
  }

  /// [onRejected] runs if the server refuses the write.
  @override
  Future<void> restoreMatch(
    String eventId,
    String matchId, {
    void Function()? onRejected,
  }) async {
    _fireWrite(
      () => _firestore
          .collection('matches')
          .doc(matchId)
          .set(_stamped({'isDeleted': false}), SetOptions(merge: true)),
      onRejected: onRejected,
    );
  }

  @override
  Future<void> deleteMatch(String eventId, String matchId) async {
    _fireWrite(() => _firestore.collection('matches').doc(matchId).delete());
    _onMatchWrite?.call(matchId, MatchWriteKind.delete);
  }

  @override
  Future<Event?> getEvent(String eventId) async {
    final doc = await _firestore.collection('events').doc(eventId).get();
    if (doc.exists) {
      return Event.fromFirestore(doc);
    }
    return null;
  }

  @override
  Stream<Event?> watchEvent(String eventId) => _firestore
      .collection('events')
      .doc(eventId)
      .snapshots()
      .map((doc) => doc.exists ? Event.fromFirestore(doc) : null);

  @override
  Future<List<Event>> getEvents() async {
    Query<Map<String, dynamic>> query = _firestore.collection('events');
    if (teamId != null && teamId!.isNotEmpty) {
      query = query.where('teamId', isEqualTo: teamId);
    }
    final snapshot = await query.get();
    return snapshot.docs.map((doc) => Event.fromFirestore(doc)).toList();
  }
}
