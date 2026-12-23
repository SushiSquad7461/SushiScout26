"""Main entry point for Firebase Cloud Functions."""

import http.client as _http_client
import json
import re
import secrets
import ssl
import time
from firebase_functions import https_fn, firestore_fn, logger, options
from firebase_admin import initialize_app, firestore, auth as fb_auth
from google.api_core.exceptions import FailedPrecondition, GoogleAPIError, NotFound
from googleapiclient.errors import HttpError

# Initialize Firebase Admin
initialize_app()

# Lower-level network failures that a retry usually clears. `retry=True` on the
# Firestore trigger would be the natural home for this, but firebase-functions
# 0.6.0 doesn't expose it for firestore_fn, so we self-heal in-code instead.
# Safe because every sheet operation is idempotent: row identity is resolved by
# looking the report id up in the sheet on each attempt, so a retry updates the
# existing row rather than appending a duplicate.
_TRANSIENT_EXCEPTIONS = (
    ssl.SSLError,
    ConnectionError,
    TimeoutError,
    _http_client.RemoteDisconnected,
    _http_client.IncompleteRead,
)
_RETRYABLE_HTTP_STATUS = {429, 500, 502, 503, 504}


def _is_transient(exc: Exception) -> bool:
    """True for network/SSL/5xx errors worth retrying (vs. a permanent failure
    like bad credentials or an unshared sheet, which a retry can't fix)."""
    if isinstance(exc, _TRANSIENT_EXCEPTIONS):
        return True
    if isinstance(exc, HttpError):
        return getattr(exc.resp, "status", None) in _RETRYABLE_HTTP_STATUS
    return False


def _retry_transient(fn, *, attempts: int = 3, base_delay: float = 0.5):
    """Run fn(), retrying on transient errors with exponential backoff.

    Re-raises immediately for non-transient errors and after the final attempt.
    """
    for attempt in range(1, attempts + 1):
        try:
            return fn()
        except Exception as e:  # noqa: BLE001 — classified by _is_transient
            if attempt >= attempts or not _is_transient(e):
                raise
            delay = base_delay * (2 ** (attempt - 1))
            logger.warn(
                f"Transient Sheets API error (attempt {attempt}/{attempts}), "
                f"retrying in {delay:.1f}s: {e}"
            )
            time.sleep(delay)

# Import tba_sync so its Cloud Functions are discoverable by the Firebase runtime
from tba_sync import fetch_event_schedule  # noqa: E402, F401
from ftc_api import fetch_ftc_schedule  # noqa: E402, F401

# Lazy initialization
_db = None

def get_db():
    """Get Firestore client with lazy initialization."""
    global _db
    if _db is None:
        _db = firestore.client()
    return _db


def _is_team_member(auth_token: dict | None, team_id: str) -> bool:
    """True if the caller's token carries `team_id` in its `teams` custom
    claim. Cloud Functions use the Admin SDK which bypasses Firestore
    rules, so callables must check membership themselves — but the claim
    (set by the membership callables: create_team/join_team/leave_team)
    makes it a free token read instead of a Firestore lookup."""
    if not auth_token or not team_id:
        return False
    return team_id in (auth_token.get('teams') or {})


def _resolve_event_program_type(event_id: str, report_data: dict | None = None) -> str:
    """Resolve programType for an event. The event doc is authoritative
    so the sheet schema doesn't get locked to FRC just because a match
    was written without programType."""
    try:
        event_doc = get_db().collection('events').document(event_id).get()
        if event_doc.exists:
            event_data = event_doc.to_dict() or {}
            program_type = event_data.get('programType')
            if program_type:
                return program_type
    except Exception as e:
        logger.warn(f"Failed to read event {event_id} for programType: {e}")

    if report_data:
        return report_data.get('programType') or 'FRC'
    return 'FRC'


def _resolve_team_id(event_id: str, report_data: dict | None = None) -> str:
    """Resolve the owning teamId for a match. The match doc normally
    carries it, but legacy and externally-written docs may not — fall back
    to the event doc, which Step 1 (team isolation) made authoritative."""
    if report_data and report_data.get('teamId'):
        return report_data['teamId']

    try:
        event_doc = get_db().collection('events').document(event_id).get()
        if event_doc.exists:
            return (event_doc.to_dict() or {}).get('teamId') or ''
    except Exception as e:
        logger.warn(f"Failed to read event {event_id} for teamId: {e}")

    return ''


def _team_id_from_claim(event_id: str, auth_token: dict | None) -> str:
    """Best-effort team id for an event that has no `events` doc yet.

    Event docs are created lazily on first match write, so a brand-new
    team can have a valid eventId with nothing in `events/` — resolving
    team-ness solely from that doc makes a legitimate first-run backfill
    look like "no sheet configured". Event ids are composite
    `{teamId}_{eventCode}`, so fall back to the prefix — but trust it only
    when it matches one of the CALLER's own claimed teams, never blindly,
    so an unresolvable event can't be used to read another team's data."""
    claimed_teams = (auth_token or {}).get('teams') or {}
    for team_id in claimed_teams:
        if event_id.startswith(f"{team_id}_"):
            return team_id
    return ''


def _get_team_sheet_id(team_id: str) -> str:
    """The team's own spreadsheet id, or '' when export isn't configured.

    Sheets export is opt-in: an unset id is a normal state, not an error."""
    if not team_id:
        return ''

    try:
        doc = get_db().collection('teamSettings').document(team_id).get()
        if doc.exists:
            return (doc.to_dict() or {}).get('googleSheetId') or ''
    except Exception as e:
        logger.warn(f"Failed to read teamSettings/{team_id}: {e}")

    return ''


def _event_tab_name(event_id: str, team_id: str) -> str:
    """Tab name for an event inside a team's workbook.

    Event ids are composite `{teamId}_{eventCode}`. The workbook already
    belongs to one team, so the prefix is redundant noise in the tab name."""
    prefix = f"{team_id}_"
    if team_id and event_id.startswith(prefix):
        return event_id[len(prefix):]
    return event_id


def _delete_sheet_row_for_report(
    event_id: str, report_id: str, report_data: dict | None = None
) -> None:
    """Remove a report's row from its team's sheet.
    Used for hard deletes and for soft-delete transitions."""
    from services.sheets_service import get_sheets_service

    team_id = _resolve_team_id(event_id, report_data)
    spreadsheet_id = _get_team_sheet_id(team_id)

    if not spreadsheet_id:
        logger.debug(
            f"No sheet configured for team {team_id!r}; skipping delete of {report_id}"
        )
        return

    tab = _event_tab_name(event_id, team_id)
    sheets_service = get_sheets_service()

    # A team that connects a sheet mid-competition can be asked to delete a
    # match that predates the tab's existence. Unlike sync_report_to_sheets,
    # this path must not create the tab just to look inside it — a missing
    # tab means there is nothing to delete, not an error.
    if not sheets_service.sheet_exists(spreadsheet_id, tab):
        logger.debug(
            f"Sheet tab {tab!r} does not exist; nothing to delete for {report_id}"
        )
        return

    row_number = sheets_service.find_row_by_report_id(spreadsheet_id, tab, report_id)

    if row_number is None:
        logger.info(f"Report {report_id} not present in sheet tab {tab}; nothing to delete")
        return

    if sheets_service.delete_row(spreadsheet_id, tab, row_number):
        logger.info(f"Deleted row {row_number} for report {report_id}")
    else:
        logger.warn(f"Failed to delete row {row_number} for report {report_id}")


def sync_report_to_sheets(event_id: str, report_id: str, report_data: dict) -> None:
    """Push a single match report to its team's spreadsheet.

    Row identity is resolved against the sheet itself rather than a tracker
    collection: the sheet is the only record of what is in the sheet, so
    there is no second store that can drift out of agreement with it."""
    from services.sheets_service import get_sheets_service

    team_id = _resolve_team_id(event_id, report_data)
    spreadsheet_id = _get_team_sheet_id(team_id)

    if not spreadsheet_id:
        logger.debug(
            f"No sheet configured for team {team_id!r}; skipping sync of {report_id}"
        )
        return

    tab = _event_tab_name(event_id, team_id)

    # The event doc is authoritative for programType — the match doc's field
    # may be missing (legacy writes, external admin writes) which used to
    # silently force the sheet to FRC columns on first sync of an FTC event.
    program_type = _resolve_event_program_type(event_id, report_data)

    def _do_sync():
        sheets_service = get_sheets_service()
        sheets_service.get_or_create_sheet(spreadsheet_id, tab, program_type)

        row_data = sheets_service.transform_match_report(report_data)
        row_number = sheets_service.find_row_by_report_id(spreadsheet_id, tab, report_id)

        if row_number is not None:
            sheets_service.update_row(spreadsheet_id, tab, row_number, row_data)
            logger.info(f"Updated report {report_id} in row {row_number}")
        else:
            row_number = sheets_service.append_row(spreadsheet_id, tab, row_data)
            logger.info(f"Appended report {report_id} to row {row_number}")

    try:
        _retry_transient(_do_sync)
    except Exception as e:
        logger.error(f"Failed to sync report {report_id}: {str(e)}")
        raise


@firestore_fn.on_document_written(
    document="matches/{reportId}",
    secrets=["GOOGLE_SHEETS_CREDENTIALS"],
    # The google-api-python-client Sheets stack peaks ~260-272 MiB, over the
    # 256 MiB gen2 default — so the container was OOM-killed mid-append,
    # especially when an offline batch flushed multiple writes onto one
    # instance at once (concurrency=80). 512 MiB gives headroom; still well
    # inside the free tier at scouting volumes.
    memory=options.MemoryOption.MB_512,
    # Serialize to one request per instance. The Sheets client is a module-
    # global singleton wrapping a single httplib2 connection, which is NOT
    # thread-safe. At the gen2 default concurrency (80), an offline batch
    # flush lands multiple triggers on one warm instance on separate threads;
    # their TLS streams interleave over the shared socket and corrupt each
    # other (observed: `SSL: DECRYPTION_FAILED_OR_BAD_RECORD_MAC`, dropping a
    # row from the sheet). concurrency=1 means only one thread ever touches
    # the connection; Firebase scales OUT to more instances for parallel load,
    # each with its own process and its own connection.
    concurrency=1,
)
def on_match_written(event: firestore_fn.Event):
    """Trigger when a match report is created, updated, or deleted in Firestore."""
    report_id = event.params['reportId']
    
    data_before = event.data.before.to_dict() if event.data and event.data.before else None
    data_after = event.data.after.to_dict() if event.data and event.data.after else None
    
    # Get eventId from the document data
    event_id = None
    if data_after and 'eventId' in data_after:
        event_id = data_after['eventId']
    elif data_before and 'eventId' in data_before:
        event_id = data_before['eventId']
    
    if not event_id:
        logger.warn(f"Match {report_id} has no eventId, skipping sync")
        return

    # Schedule docs from TBA/FTC sync now live in /schedules, but legacy
    # deploys may have left schedule entries (identified by compLevel and
    # no scouterName) in /matches. Don't push them to Sheets.
    payload = data_after or data_before or {}
    if payload.get('compLevel') and not payload.get('scouterName'):
        logger.info(
            f"Skipping schedule-shaped doc {report_id} in matches collection"
        )
        return

    if data_before and not data_after:
        logger.info(f"Processing hard-deleted match report: {report_id} for event {event_id}")
        try:
            _delete_sheet_row_for_report(event_id, report_id, data_before)
        except Exception as e:
            logger.error(f"Failed to sync delete for report {report_id}: {str(e)}")
    elif not data_before and data_after:
        # Newly created document. If it's created already-deleted (rare,
        # e.g. import of a soft-deleted record), skip pushing it to Sheets.
        if data_after.get('isDeleted'):
            logger.info(f"New match {report_id} is soft-deleted, skipping Sheets sync")
            return

        logger.info(f"Processing new match report: {report_id} for event {event_id}")
        sync_report_to_sheets(event_id, report_id, data_after)
    elif data_before and data_after:
        was_deleted = bool(data_before.get('isDeleted'))
        is_deleted = bool(data_after.get('isDeleted'))

        if is_deleted and not was_deleted:
            # Soft delete (trash): remove the row from Sheets so trashed
            # matches don't keep showing up in analysis views.
            logger.info(f"Processing soft-deleted match report: {report_id} for event {event_id}")
            try:
                _delete_sheet_row_for_report(event_id, report_id, data_after)
            except Exception as e:
                logger.error(f"Failed to sync soft delete for report {report_id}: {str(e)}")
            return

        if is_deleted:
            # Already soft-deleted; ignore further updates (e.g. metadata
            # edits on a trashed match) instead of re-appending the row.
            logger.info(f"Ignoring update to soft-deleted match {report_id}")
            return

        # Restore (was_deleted -> not is_deleted) lands here too: the row was
        # removed on trash, so find_row_by_report_id misses and re-appends.
        logger.info(f"Processing updated match report: {report_id} for event {event_id}")
        sync_report_to_sheets(event_id, report_id, data_after)


def _generate_invite_code() -> str:
    chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
    return ''.join(secrets.choice(chars) for _ in range(8))


_MAX_CLAIMS_LENGTH = 1000


def _set_team_claims(uid: str, memberships: dict) -> None:
    """Mirror a user's team memberships into their auth token. The claim is
    the ONLY membership signal Firestore rules trust, and it is written only
    here (server-side) — clients cannot forge it."""
    # Auth rejects a claim over 1000 characters, which is about 30 teams. Drop
    # the teams that do not fit instead of failing: otherwise a member could
    # create that many teams, and nobody could remove them from this one.
    memberships = dict(memberships)
    while len(json.dumps({'teams': memberships})) > _MAX_CLAIMS_LENGTH:
        dropped, _ = memberships.popitem()
        logger.warn(f"Claim for {uid} is full; left out team {dropped}")
    try:
        fb_auth.set_custom_user_claims(uid, {'teams': memberships})
    except fb_auth.UserNotFoundError:
        # The account was deleted, so it holds no claim. An admin must still
        # be able to remove that member from the team.
        logger.info(f"No account for {uid}; no claim to update")


def _require_room_in_claim(db, uid: str, team_id: str, role: str) -> None:
    """Refuse a create or join that would not fit in the user's claim.

    _set_team_claims drops teams from a claim that is too long, and the team
    it drops can be one the user relies on. Call this before the write."""
    memberships = {**_user_memberships(db, uid), team_id: role}
    if len(json.dumps({'teams': memberships})) > _MAX_CLAIMS_LENGTH:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.RESOURCE_EXHAUSTED,
            "You are in too many teams. Leave a team, then try again.")


def _user_memberships(db, uid: str) -> dict:
    snap = db.collection('users').document(uid).get()
    if not snap.exists:
        return {}
    return dict((snap.to_dict() or {}).get('teamMemberships') or {})


def _sync_team_claims(db, uid: str) -> None:
    """Set a user's claim to the memberships stored in their user document.

    Call this after the write commits. It reads the document again after it
    sets the claim, and repeats if the memberships changed in between. Without
    that check, a create or join that overlaps a removal could write its older
    list last, and give the removed team back."""
    memberships = _user_memberships(db, uid)
    for _ in range(5):
        _set_team_claims(uid, memberships)
        latest = _user_memberships(db, uid)
        if latest == memberships:
            return
        memberships = latest
    logger.warn(f"Memberships of {uid} kept changing while the claim was set")


@https_fn.on_call()
def create_team(req: https_fn.CallableRequest) -> dict:
    """Create a team, make the caller its admin, and set their claim."""
    if not req.auth:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.UNAUTHENTICATED, "Must be authenticated")
    data = req.data or {}
    name = str(data.get('name') or '').strip()
    if not re.fullmatch(r'[1-9][0-9]{0,4}', name):
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
            "Team number must be 1-5 digits")
    is_master = bool(data.get('isMasterTeam'))
    uid = req.auth.uid
    db = get_db()

    invite_code = _unique_invite_code(db)

    team_ref = db.collection('teams').document()
    team_id = team_ref.id
    _require_room_in_claim(db, uid, team_id, 'admin')
    now = firestore.SERVER_TIMESTAMP

    batch = db.batch()
    batch.set(team_ref, {
        'name': name, 'inviteCode': invite_code, 'createdBy': uid,
        'createdAt': now, 'isMasterTeam': is_master, 'memberCount': 1,
    })
    batch.set(team_ref.collection('members').document(uid),
              {'role': 'admin', 'userId': uid, 'joinedAt': now})
    # merge=True merges the nested map, so this adds one entry. Do not write
    # the whole map: a stale copy would restore a team the user just left.
    batch.set(db.collection('users').document(uid),
              {'currentTeamId': team_id, 'teamMemberships': {team_id: 'admin'}}, merge=True)
    batch.commit()

    _sync_team_claims(db, uid)
    return {'teamId': team_id, 'name': name, 'inviteCode': invite_code,
            'createdBy': uid, 'isMasterTeam': is_master, 'memberCount': 1}


@https_fn.on_call()
def join_team(req: https_fn.CallableRequest) -> dict:
    """Join a team by invite code. The code is verified server-side — it is
    the only proof of authorization, so this must never be a client write."""
    if not req.auth:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.UNAUTHENTICATED, "Must be authenticated")
    code = ((req.data or {}).get('inviteCode') or '').upper()
    if not code:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.INVALID_ARGUMENT, "Missing invite code")
    uid = req.auth.uid
    db = get_db()

    teams = list(db.collection('teams').where('inviteCode', '==', code).limit(1).get())
    if not teams:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.NOT_FOUND, "Invalid invite code")
    team_doc = teams[0]
    team_id = team_doc.id
    team = team_doc.to_dict() or {}

    team_ref = db.collection('teams').document(team_id)
    member_ref = team_ref.collection('members').document(uid)
    if member_ref.get().exists:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.ALREADY_EXISTS, "Already a member of this team")
    # Check the code again, after the member check. A removal deletes the
    # member document and changes the code in one commit. Without this, a
    # removed person whose request had already looked up the old code could
    # join again, and the batch below would delete their removal marker.
    team = team_ref.get().to_dict() or {}
    if team.get('inviteCode') != code:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.NOT_FOUND, "Invalid invite code")
    _require_room_in_claim(db, uid, team_id, 'member')

    batch = db.batch()
    batch.set(member_ref, {'role': 'member', 'userId': uid, 'joinedAt': firestore.SERVER_TIMESTAMP})
    batch.update(team_ref, {'memberCount': firestore.Increment(1)})
    # A removed member who has the new code was invited back.
    batch.delete(team_ref.collection('removedMembers').document(uid))
    batch.set(db.collection('users').document(uid),
              {'currentTeamId': team_id, 'teamMemberships': {team_id: 'member'}}, merge=True)
    batch.commit()

    _sync_team_claims(db, uid)
    return {'teamId': team_id, 'name': team.get('name'), 'inviteCode': code,
            'createdBy': team.get('createdBy'),
            'isMasterTeam': team.get('isMasterTeam', False),
            'memberCount': team.get('memberCount', 0) + 1}


def _user_without_team(user_snap, team_id: str) -> dict:
    """The write that takes one team out of a user document. Use merge=True.

    The team's entry needs an explicit DELETE_FIELD. A merge write combines
    nested maps, so writing back a map without the team keeps the stored
    entry, and the next create_team or join_team puts it in the claim again."""
    user = (user_snap.to_dict() or {}) if user_snap.exists else {}
    current = user.get('currentTeamId')
    if current == team_id:
        others = (t for t in user.get('teamMemberships') or {} if t != team_id)
        current = next(others, None)
    return {
        'currentTeamId': current,
        'teamMemberships': {team_id: firestore.DELETE_FIELD},
    }


@https_fn.on_call()
def leave_team(req: https_fn.CallableRequest) -> dict:
    """Leave a team. Blocks the last admin from orphaning the team."""
    if not req.auth:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.UNAUTHENTICATED, "Must be authenticated")
    team_id = (req.data or {}).get('teamId')
    if not team_id:
        raise https_fn.HttpsError(https_fn.FunctionsErrorCode.INVALID_ARGUMENT, "Missing teamId")
    uid = req.auth.uid
    db = get_db()

    team_ref = db.collection('teams').document(team_id)
    member_ref = team_ref.collection('members').document(uid)
    user_ref = db.collection('users').document(uid)

    for _ in range(5):
        # Read the team before the admins. See the precondition below.
        team_snap = team_ref.get()
        if not team_snap.exists:
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.NOT_FOUND, "Team not found")
        member_snap = member_ref.get()
        if not member_snap.exists:
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                                      "Not a member of this team")
        team_unchanged = None
        if _is_admin_record(member_snap):
            admins = list(team_ref.collection('members').where('role', '==', 'admin').get())
            if len(admins) <= 1:
                raise https_fn.HttpsError(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                                          "The last admin cannot leave the team")
            # Every departure changes the team document. If another admin left
            # after the read above, this commit fails, so both cannot leave.
            team_unchanged = db.write_option(last_update_time=team_snap.update_time)
        user_update = _user_without_team(user_ref.get(), team_id)

        batch = db.batch()
        # The precondition makes a double tap, or a removal that overlaps,
        # count once.
        batch.delete(member_ref, option=db.write_option(exists=True))
        batch.update(team_ref, {'memberCount': firestore.Increment(-1)}, option=team_unchanged)
        batch.set(user_ref, user_update, merge=True)
        try:
            batch.commit()
        except (FailedPrecondition, NotFound):
            continue  # another change came first, so check everything again
        _sync_team_claims(db, uid)
        return {'success': True, 'currentTeamId': user_update['currentTeamId']}

    raise https_fn.HttpsError(https_fn.FunctionsErrorCode.ABORTED,
                              "The team is busy. Try again in a moment.")


def _unique_invite_code(db) -> str:
    """A fresh code that no existing team is already using.

    Uniqueness matters beyond tidiness: join_team resolves a code with
    `where('inviteCode','==',code).limit(1)`, so two teams sharing a code
    means new scouts land in an arbitrary one of them."""
    code = _generate_invite_code()
    while list(db.collection('teams').where('inviteCode', '==', code).limit(1).get()):
        code = _generate_invite_code()
    return code


@https_fn.on_call()
def regenerate_invite_code(req: https_fn.CallableRequest) -> dict:
    """Rotate a team's invite code. Admin-only, server-side.

    This used to be a direct client transaction on teams/{teamId} whose only
    authorization was a client-side `createdBy == uid` check — against a field
    the client could also rewrite, since the rule was `update: if
    isTeamMember(teamId)` with no field allowlist. It also generated the code
    with dart:math Random() over 6 chars and skipped the uniqueness check.
    Rules now deny all client writes to the team doc; this is the only path."""
    if not req.auth:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.UNAUTHENTICATED, "Must be authenticated")

    team_id = (req.data or {}).get('teamId') or ''
    if not team_id:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.INVALID_ARGUMENT, "Missing teamId")

    if not _is_team_admin(req.auth.token, team_id):
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.PERMISSION_DENIED,
            "Only a team admin can regenerate the invite code")

    db = get_db()
    team_ref = db.collection('teams').document(team_id)
    if not team_ref.get().exists:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.NOT_FOUND, "Team not found")

    new_code = _unique_invite_code(db)
    team_ref.update({
        'inviteCode': new_code,
        'updatedAt': firestore.SERVER_TIMESTAMP,
    })

    logger.info(f"Invite code regenerated for team {team_id} by {req.auth.uid}")
    return {'inviteCode': new_code}


_SHEET_URL_RE = re.compile(r'/spreadsheets/d/([a-zA-Z0-9-_]+)')
_SHEET_ID_RE = re.compile(r'^[a-zA-Z0-9-_]+$')


def _extract_sheet_id(value: str) -> str:
    """Accept a full Sheets URL or a bare id; return '' if neither."""
    value = (value or '').strip()
    if not value:
        return ''

    url_match = _SHEET_URL_RE.search(value)
    if url_match:
        return url_match.group(1)

    if _SHEET_ID_RE.match(value):
        return value

    return ''


def _is_team_admin(auth_token: dict | None, team_id: str) -> bool:
    """True if the caller's `teams` claim marks them admin of `team_id`."""
    if not auth_token or not team_id:
        return False
    teams = auth_token.get('teams')
    if not isinstance(teams, dict):
        return False
    return teams.get(team_id) == 'admin'


def _is_admin_record(member_snap) -> bool:
    """True if a team member document names a current admin."""
    return member_snap.exists and (member_snap.to_dict() or {}).get('role') == 'admin'


def _require_admin_of_team(req: https_fn.CallableRequest) -> str:
    """The request's teamId, once the caller is proven to be its admin.

    A claim can be up to an hour older than the membership, so this checks
    the member document too."""
    if not req.auth:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.UNAUTHENTICATED, "Must be authenticated")

    team_id = (req.data or {}).get('teamId')
    if not isinstance(team_id, str) or not team_id:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.INVALID_ARGUMENT, "Missing teamId")

    if not _is_team_admin(req.auth.token, team_id) or not _is_admin_record(
            get_db().collection('teams').document(team_id)
            .collection('members').document(req.auth.uid).get()):
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.PERMISSION_DENIED,
            "Only a team admin can manage members")
    return team_id


@https_fn.on_call()
def list_team_members(req: https_fn.CallableRequest) -> dict:
    """List a team's members with names. Admin-only.

    Member documents hold only a user id and a role, and a client can read
    only its own user document. The names and email addresses come from
    Firebase Auth, so this must not be open to plain members."""
    team_id = _require_admin_of_team(req)
    docs = get_db().collection('teams').document(team_id).collection('members').get()
    roles = {doc.id: (doc.to_dict() or {}).get('role') or 'member' for doc in docs}

    accounts = {}
    uids = list(roles)
    for start in range(0, len(uids), 100):  # get_users accepts at most 100
        found = fb_auth.get_users(
            [fb_auth.UidIdentifier(uid) for uid in uids[start:start + 100]])
        accounts.update({user.uid: user for user in found.users})

    members = [{
        'userId': uid,
        'role': role,
        'displayName': getattr(accounts.get(uid), 'display_name', None) or '',
        'email': getattr(accounts.get(uid), 'email', None) or '',
    } for uid, role in roles.items()]
    members.sort(key=lambda m: (
        m['role'] != 'admin', (m['displayName'] or m['email']).lower()))
    return {'members': members}


@https_fn.on_call()
def remove_team_member(req: https_fn.CallableRequest) -> dict:
    """Remove another person from a team. Admin-only.

    Deleting the member document is not enough, because three things could
    let the person back in:
      - The invite code. They know it, so the same transaction changes it.
      - Their claim. It is updated here, but a token they already hold stays
        valid for up to an hour. The `removedMembers` marker makes the rules
        refuse that token's writes, and its reads of the new invite code.
      - The entry in their user document. See _user_without_team."""
    team_id = _require_admin_of_team(req)
    user_id = req.data.get('userId')
    if not isinstance(user_id, str) or not user_id or '/' in user_id:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.INVALID_ARGUMENT, "Missing or invalid userId")
    if user_id == req.auth.uid:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
            "You can't remove yourself from the team")

    db = get_db()
    team_ref = db.collection('teams').document(team_id)
    caller_ref = team_ref.collection('members').document(req.auth.uid)
    member_ref = team_ref.collection('members').document(user_id)
    user_ref = db.collection('users').document(user_id)
    new_code = _unique_invite_code(db)

    def check_removable(member_snap) -> None:
        if not member_snap.exists:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.NOT_FOUND,
                "That person is not in this team")
        if _is_admin_record(member_snap):
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                "A team admin can't be removed")

    @firestore.transactional
    def remove(transaction) -> None:
        # Read only the caller here. A transaction locks what it reads, so two
        # removals of one person that both read and then write the member
        # document wait for each other until both fail.
        if not _is_admin_record(caller_ref.get(transaction=transaction)):
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                "Only a team admin can manage members")

        now = firestore.SERVER_TIMESTAMP
        # Fails if the member document changed after check_removable read it.
        transaction.delete(member_ref, option=db.write_option(
            last_update_time=member_snap.update_time))
        transaction.set(team_ref.collection('removedMembers').document(user_id),
                        {'removedAt': now, 'removedBy': req.auth.uid})
        transaction.update(team_ref, {
            'memberCount': firestore.Increment(-1),
            'inviteCode': new_code,
            'updatedAt': now,
        })
        transaction.set(user_ref, _user_without_team(user_snap, team_id), merge=True)

    member_snap = member_ref.get()
    check_removable(member_snap)

    # Take the claim away first. If this call fails, nothing changed and the
    # admin can try again. In the other order, a failure would leave a person
    # who is no longer listed but still has access.
    remaining = _user_memberships(db, user_id)
    remaining.pop(team_id, None)
    _set_team_claims(user_id, remaining)
    try:
        user_snap = user_ref.get()
        remove(db.transaction())
    except (FailedPrecondition, NotFound):
        check_removable(member_ref.get())  # explains the usual causes
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.ABORTED,
            "This member just changed. Try again.")
    finally:
        _sync_team_claims(db, user_id)

    logger.info(f"User {user_id} removed from team {team_id} by {req.auth.uid}")
    return {'success': True, 'inviteCode': new_code}


def _claim_sheet_for_team(db, team_id: str, sheet_id: str) -> bool:
    """Store the team's sheet id, unless another team already uses that sheet.

    Every team shares its sheet with the same service account, so a write
    probe proves only that WE can write to a sheet, not that the caller owns
    it. Uniqueness stops an admin of one team from exporting into another
    team's connected sheet. The check and the write share one transaction, so
    two teams cannot claim the same sheet at the same moment."""
    settings = db.collection('teamSettings')

    @firestore.transactional
    def claim(transaction) -> bool:
        holders = settings.where('googleSheetId', '==', sheet_id).get(
            transaction=transaction)
        if any(doc.id != team_id for doc in holders):
            return False
        transaction.set(
            settings.document(team_id),
            {
                'googleSheetId': sheet_id,
                'updatedAt': firestore.SERVER_TIMESTAMP,
            },
            merge=True,
        )
        return True

    return claim(db.transaction())


@https_fn.on_call(secrets=["GOOGLE_SHEETS_CREDENTIALS"])
def set_team_sheet(req: https_fn.CallableRequest) -> dict:
    """Point a team's Sheets export at a spreadsheet the team owns.

    Validated server-side and stored with the Admin SDK: rules deny client
    writes to googleSheetId, the same server-authoritative pattern used for
    team membership."""
    if not req.auth:
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.UNAUTHENTICATED,
            message="Must be authenticated"
        )

    team_id = (req.data or {}).get('teamId') or ''
    raw_sheet = (req.data or {}).get('sheetId') or ''

    if not _is_team_admin(req.auth.token, team_id):
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.PERMISSION_DENIED,
            message="Only a team admin can configure the team's Google Sheet"
        )

    sheet_id = _extract_sheet_id(raw_sheet)
    if not sheet_id:
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
            message="That doesn't look like a Google Sheets link or id"
        )

    from services.sheets_service import (
        SheetsCredentialsError,
        get_sheets_service,
    )
    sheets_service = get_sheets_service()

    try:
        has_write_access = sheets_service.verify_write_access(sheet_id)
    except SheetsCredentialsError:
        # Our credentials, not their sheet. Saying "share it as Editor"
        # here would send the admin to re-check a setting that is fine.
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.INTERNAL,
            message=(
                "Sheets export is misconfigured on the server, so we couldn't "
                "check your sheet. This isn't a problem with your spreadsheet "
                "— contact whoever maintains this app."
            )
        )

    if not has_write_access:
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
            message=(
                "Can't open that sheet. Share it as Editor with "
                f"{sheets_service.service_account_email}, then try again."
            )
        )

    try:
        claimed = _claim_sheet_for_team(get_db(), team_id, sheet_id)
    except (GoogleAPIError, ValueError) as e:
        # Two teams that claim one sheet at the same moment can both fail:
        # Firestore raises Aborted from the read, or ValueError when it runs
        # out of commit attempts. Unhandled, either one reaches the admin as
        # the bare message "INTERNAL".
        logger.error(f"Failed to store the sheet for team {team_id}: {e}")
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.UNAVAILABLE,
            message="Couldn't save the sheet. Wait a moment, then try again."
        ) from e

    if not claimed:
        logger.warn(f"Team {team_id} tried to connect a sheet that another team uses")
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.ALREADY_EXISTS,
            message=(
                "Another team already uses that sheet. Create a separate "
                "spreadsheet for this team, then connect it."
            )
        )

    logger.info(f"Team {team_id} sheet set to {sheet_id} by {req.auth.uid}")
    return {'success': True, 'googleSheetId': sheet_id}


@https_fn.on_call(
    secrets=["GOOGLE_SHEETS_CREDENTIALS"],
    # Bulk-exports every match for an event through the same heavy
    # google-api-python-client Sheets stack that OOMs on_match_written at the
    # 256 MiB gen2 default — and this one processes many rows at once, so it is
    # more exposed. Match the 512 MiB bump.
    memory=options.MemoryOption.MB_512,
)
def backfill_event_to_sheets(req: https_fn.CallableRequest) -> dict:
    """Backfill all live match reports for an event into the team's sheet.

    Idempotent: sync_report_to_sheets updates a row in place when the report
    is already present, so re-running never duplicates rows."""
    try:
        if not req.auth:
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.UNAUTHENTICATED,
                message="Must be authenticated"
            )

        event_id = req.data.get('eventId')
        if not event_id:
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                message="Missing eventId parameter"
            )

        logger.info(f"Starting backfill for event: {event_id}")

        # Cloud Functions use the Admin SDK and bypass Firestore rules, so
        # we must enforce team isolation here.
        db = get_db()
        event_doc = db.collection('events').document(event_id).get()

        # The event doc is authoritative when it has a teamId. Otherwise
        # (no doc yet — created lazily on first match write — or a doc
        # missing teamId) resolve from the caller's own claim instead of
        # treating "team unknown" as "no sheet configured", which was
        # reported to the admin as a false diagnosis.
        event_team_id = ((event_doc.to_dict() or {}).get('teamId') if event_doc.exists else '') or ''
        if not event_team_id:
            event_team_id = _team_id_from_claim(event_id, req.auth.token)

        if not event_team_id:
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                message="Caller is not a member of the team that owns this event"
            )

        if not _is_team_member(req.auth.token, event_team_id):
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                message="Caller is not a member of the team that owns this event"
            )

        if not _get_team_sheet_id(event_team_id):
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                message="This team has no Google Sheet configured"
            )

        reports_ref = db.collection('matches').where('eventId', '==', event_id)
        if event_team_id:
            reports_ref = reports_ref.where('teamId', '==', event_team_id)

        synced_count = 0
        failed_count = 0

        for report_doc in reports_ref.stream():
            report_id = report_doc.id
            report_data = report_doc.to_dict()

            if report_data.get('isDeleted'):
                continue

            # Skip legacy schedule-shaped docs the same way on_match_written
            # does. TBA/FTC sync used to write schedule entries into /matches
            # (now /schedules); old data would otherwise appear as garbage rows.
            if report_data.get('compLevel') and not report_data.get('scouterName'):
                logger.info(f"Skipping schedule-shaped doc {report_id} during backfill")
                continue

            try:
                sync_report_to_sheets(event_id, report_id, report_data)
                synced_count += 1
            except Exception as e:
                failed_count += 1
                logger.error(f"Failed to sync report {report_id}: {str(e)}")

        logger.info(f"Backfill complete. Synced: {synced_count}, Failed: {failed_count}")

        return {
            'success': True,
            'eventId': event_id,
            'syncedCount': synced_count,
            'failedCount': failed_count
        }

    except https_fn.HttpsError:
        raise
    except Exception as e:
        logger.error(f"Backfill failed: {str(e)}")
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.INTERNAL,
            message=f"Backfill failed: {str(e)}"
        )
