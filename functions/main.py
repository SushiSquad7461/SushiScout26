"""Main entry point for Firebase Cloud Functions."""

import http.client as _http_client
import json
import random
import re
import secrets
import ssl
import time
from firebase_functions import https_fn, firestore_fn, logger, options
from firebase_admin import initialize_app, firestore, auth as fb_auth
from google.api_core.exceptions import (
    Aborted, AlreadyExists, FailedPrecondition, GoogleAPIError, InvalidArgument,
    NotFound, RetryError, ServerError, TooManyRequests)
from google.auth.exceptions import GoogleAuthError, TransportError
from googleapiclient.errors import HttpError
from httplib2 import ServerNotFoundError

from services import monitoring

# Initialize Firebase Admin
initialize_app()
monitoring.init()

# Failures that a retry usually clears. `retry=True` on the Firestore trigger
# would be the natural home for this, but firebase-functions 0.7.0 does not
# expose it for firestore_fn, so we self-heal in-code instead. Safe because
# every attempt reads the sheet again: it updates a row that an earlier attempt
# already wrote, and does not append a duplicate.
_TRANSIENT_EXCEPTIONS = (
    ssl.SSLError,
    ConnectionError,
    TimeoutError,
    _http_client.RemoteDisconnected,
    _http_client.IncompleteRead,
    ServerNotFoundError,  # DNS
    TransportError,       # the network, during a token refresh
    # Firestore, which the export reads between Sheets calls.
    Aborted,
    RetryError,
    ServerError,
    TooManyRequests,
)
_RETRYABLE_HTTP_STATUS = {429, 500, 502, 503, 504}

# A Firestore trigger can run for 540 s at most. Stop earlier, so that the
# failure is logged and the lease is released.
_TRIGGER_BUDGET_SECONDS = 450
_BACKFILL_BUDGET_SECONDS = 240


def _is_transient(exc: Exception) -> bool:
    """True for network/SSL/quota/5xx errors worth retrying (vs. a permanent
    failure like bad credentials or an unshared sheet, which a retry can't fix)."""
    if isinstance(exc, _TRANSIENT_EXCEPTIONS):
        return True
    if isinstance(exc, GoogleAuthError):
        return exc.retryable
    if isinstance(exc, HttpError):
        from services.sheets_service import is_rate_limit
        return exc.resp.status in _RETRYABLE_HTTP_STATUS or is_rate_limit(exc)
    return False


def _retry_transient(fn, *, attempts: int = 8, base_delay: float = 1.0,
                     max_delay: float = 32.0, deadline: float | None = None):
    """Run fn(), retrying on transient errors.

    Uses the truncated exponential backoff with jitter that Google documents
    for the Sheets quota. That quota refills once per minute, and the default
    attempts wait for about 95 seconds in total, so they outlast an empty one.

    Re-raises immediately for non-transient errors, after the final attempt,
    and when the next attempt would start after `deadline`.
    """
    for attempt in range(1, attempts + 1):
        try:
            return fn()
        except Exception as e:  # noqa: BLE001 — classified by _is_transient
            delay = min(base_delay * 2 ** (attempt - 1), max_delay) + random.random()
            too_late = deadline is not None and time.time() + delay > deadline
            if attempt >= attempts or too_late or not _is_transient(e):
                raise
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


def _load_games():
    """The published games, or the ones that came with this deploy."""
    from services import games

    snap = get_db().collection('config').document('games').get()
    if snap.exists:
        try:
            return games.published((snap.to_dict() or {}).get('json'))
        except games.GameError as e:
            # Only an edit by hand can cause this: scripts/games.py checks first.
            logger.error(f"config/games is not usable, using the bundled games: {e}")
            monitoring.report(e)
    return games.bundled()


def _resolve_game(event_id: str, report_data: dict | None = None):
    """The game of an event, which decides the columns of its tab. The event doc
    is authoritative, so the sheet doesn't get locked to FRC just because a
    match was written without programType, and all rows have one layout."""
    report = report_data or {}
    event_doc = get_db().collection('events').document(event_id).get()
    event = (event_doc.to_dict() or {}) if event_doc.exists else report
    program_type = event.get('programType') or report.get('programType') or 'FRC'
    return _load_games().resolve(program_type, event.get('gameId'))


def _resolve_team_id(event_id: str, report_data: dict | None = None) -> str:
    """Resolve the owning teamId for a match. The match doc normally
    carries it, but legacy and externally-written docs may not — fall back
    to the event doc, which Step 1 (team isolation) made authoritative."""
    if report_data and report_data.get('teamId'):
        return report_data['teamId']

    event_doc = get_db().collection('events').document(event_id).get()
    if event_doc.exists:
        return (event_doc.to_dict() or {}).get('teamId') or ''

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

    Sheets export is opt-in: an unset id is a normal state, not an error. A
    failed read is an error: to report it as "not configured" would skip the
    export without a trace."""
    if not team_id:
        return ''

    doc = get_db().collection('teamSettings').document(team_id).get()
    if doc.exists:
        return (doc.to_dict() or {}).get('googleSheetId') or ''

    return ''


def _event_tab_name(event_id: str, team_id: str) -> str:
    """Tab name for an event inside a team's workbook.

    Event ids are composite `{teamId}_{eventCode}`. The workbook already
    belongs to one team, so the prefix is redundant noise in the tab name."""
    prefix = f"{team_id}_"
    if team_id and event_id.startswith(prefix):
        return event_id[len(prefix):]
    return event_id


def _is_schedule_shaped(report_data: dict) -> bool:
    """True for a schedule entry in /matches. TBA/FTC sync used to write them
    there (now /schedules), and legacy deploys may have left some behind."""
    return bool(report_data.get('compLevel')) and not report_data.get('scouterName')


def _load_reports(report_ids) -> dict:
    """The current data of each report, by document id. None means no document.

    Includes the documents whose rows look the same as a requested one."""
    from services.sheets_service import ids_with_same_key

    db = get_db()
    ids = {same for report_id in report_ids for same in ids_with_same_key(report_id)}
    refs = [db.collection('matches').document(i) for i in sorted(ids)]
    return {snap.id: snap.to_dict() for snap in db.get_all(refs)} if refs else {}


def _export_documents(spreadsheet_id: str, tab: str, event_id: str, team_id: str,
                      docs: dict, check) -> dict:
    """Make a tab agree with `docs` (document id -> data, or None if deleted).

    A live report gets exactly one row. A trashed or deleted one gets none. The
    caller must hold the tab's lease; `check` raises if it is gone."""
    from services.sheets_service import get_sheets_service, report_key

    live = {
        report_id: data for report_id, data in docs.items()
        if data and not data.get('isDeleted') and not _is_schedule_shaped(data)
        and (data.get('teamId') or team_id) == team_id
        and _event_tab_name(data.get('eventId') or '', team_id) == tab
    }
    game = _resolve_game(event_id, next(iter(live.values()), None))
    service = get_sheets_service()

    rows, unreadable = {}, set()
    for report_id, data in sorted(docs.items()):
        # The id of a schedule entry can equal the Match ID of real rows.
        if data and _is_schedule_shaped(data):
            continue
        key = report_key(report_id)
        rows.setdefault(key, [])
        if report_id in live:
            try:
                rows[key].append(service.report_row(report_id, data, game))
            except Exception as e:
                logger.error(f"Failed to sync report {report_id}: {e}")
                monitoring.report(e)
                unreadable.add(key)
    # A report we cannot convert keeps the row it has.
    for key in unreadable:
        del rows[key]

    removed = service.sync_rows(spreadsheet_id, tab, game, rows, check)
    synced = sum(map(len, rows.values()))
    return {'synced': synced, 'failed': len(live) - synced, 'removed': removed}


def _export_in_lease(spreadsheet_id: str, tab: str, export, *, budget: float,
                     report_id: str | None = None) -> dict | None:
    """Run `export(waiting_report_ids, check)` as the only writer of a tab.

    With a `report_id`, returns None if another instance exported that report
    while we waited for the lease."""
    from services.sheet_lease import LeaseLostError, TabLease

    deadline = time.time() + budget
    lease = TabLease(get_db(), spreadsheet_id, tab)
    if report_id:
        _retry_transient(lambda: lease.mark(report_id), deadline=deadline)

    def run(report_ids):
        def attempt():
            lease.check()
            return export(report_ids, lease.check)
        # The deadline is the limit, not the number of attempts: no other event
        # may come to repeat this export.
        return _retry_transient(attempt, attempts=100, deadline=deadline)

    while True:
        waiting = lease.acquire(deadline, report_id)
        if waiting is None:
            return None
        # Marks that stay behind after a failure are exported with the next
        # report of this tab, so an outage delays rows but does not lose them.
        done = {}
        try:
            try:
                result = run(list(waiting))
                done = waiting
            except Exception as e:
                if (isinstance(e, LeaseLostError) or _is_transient(e)
                        or report_id not in waiting):
                    raise
                # Sheets refused the batch. That can be the fault of another
                # report, so try ours alone. Drop our mark either way: a report
                # that Sheets always refuses must not block the others.
                done = {report_id: waiting[report_id]}
                if len(waiting) == 1:
                    raise
                result = run([report_id])
            return result
        except LeaseLostError:
            logger.warn(f"Lost the lease on tab {tab}; waiting for it again")
        finally:
            try:
                _retry_transient(lambda: lease.release(done), attempts=4)
            except Exception as e:
                # The lease expires on its own, and a second export of the same
                # reports changes nothing.
                logger.warn(f"Could not release the lease on tab {tab}: {e}")


_NOTHING_EXPORTED = {'synced': 0, 'failed': 0, 'removed': 0}


def _sheet_changed(team_id: str, spreadsheet_id: str) -> bool:
    """True if the team disconnected the sheet while an export waited.

    Call this after you load the reports. delete_team disconnects the sheet
    first and then deletes the reports, so an export that finds no report also
    finds no sheet. Without this check, it would delete the rows."""
    return _get_team_sheet_id(team_id) != spreadsheet_id


def sync_report_to_sheets(event_id: str, report_id: str, report_data: dict) -> None:
    """Bring a report's row in its team's spreadsheet up to date.

    `report_data` only tells which team owns the report. What gets written is
    the document as it is NOW, because Firestore events can arrive late and out
    of order: a live report gets one row, a trashed or deleted one gets none.

    Row identity is resolved against the sheet itself rather than a tracker
    collection: the sheet is the only record of what is in the sheet, so
    there is no second store that can drift out of agreement with it."""
    team_id = _retry_transient(lambda: _resolve_team_id(event_id, report_data))
    spreadsheet_id = _retry_transient(lambda: _get_team_sheet_id(team_id))

    if not spreadsheet_id:
        logger.debug(
            f"No sheet configured for team {team_id!r}; skipping sync of {report_id}"
        )
        return

    tab = _event_tab_name(event_id, team_id)

    def export(report_ids, check):
        docs = _load_reports(report_ids)
        if _sheet_changed(team_id, spreadsheet_id):
            return _NOTHING_EXPORTED
        return _export_documents(
            spreadsheet_id, tab, event_id, team_id, docs, check)

    try:
        result = _export_in_lease(
            spreadsheet_id, tab, export,
            budget=_TRIGGER_BUDGET_SECONDS, report_id=report_id)
    except Exception as e:
        logger.error(f"Failed to sync report {report_id}: {str(e)}")
        raise
    logger.info(f"Report {report_id} is up to date in tab {tab}: "
                f"{result or 'exported by another instance'}")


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
    #
    # Do not cap max_instances to make the writers of a tab take turns: this
    # trigger has no redelivery, so an event that finds every instance busy can
    # be lost. The lease in services/sheet_lease.py makes them take turns.
    concurrency=1,
    # The maximum for a trigger. An instance can wait for the lease, and for
    # the Sheets quota, which refills once per minute.
    timeout_sec=540,
)
@monitoring.monitored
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

    payload = data_after or data_before or {}
    if _is_schedule_shaped(payload):
        logger.info(
            f"Skipping schedule-shaped doc {report_id} in matches collection"
        )
        return

    if data_after and data_after.get('isDeleted') and (
            not data_before or data_before.get('isDeleted')):
        # Created in the trash (rare, e.g. an import), or edited while in the
        # trash. The move to the trash removed the row already.
        logger.info(f"Match {report_id} is in the trash, skipping Sheets sync")
        return

    # Create, edit, trash, restore, and hard delete all end here: the export
    # looks at the document itself to decide whether it gets a row.
    logger.info(f"Processing match report: {report_id} for event {event_id}")
    sync_report_to_sheets(event_id, report_id, payload)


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


# The minimum when config/app does not set one. firestore.rules has the same
# default in minSyncVersion().
_DEFAULT_MIN_SYNC_VERSION = 1


def _callable_int(value) -> int | None:
    """An integer that the app sent to a callable, or None if it is not one.

    The Android SDK sends each int as a map with an `@type` and a string value.
    The Python SDK does not decode that map. The web SDK sends a plain number."""
    if (isinstance(value, dict) and value.get('@type')
            == 'type.googleapis.com/google.protobuf.Int64Value'):
        try:
            return int(value.get('value'))
        except (TypeError, ValueError):
            return None
    return value if isinstance(value, int) else None


def _require_compatible_app(db, data: dict) -> None:
    """Refuse a create or join from an app that is too old to sync.

    Without this, a person with an old app joins a team, scouts, and then the
    rules refuse each report."""
    config = db.collection('config').document('app').get().to_dict() or {}
    minimum = config.get('minSyncVersion')
    # Ignore a value that is not a number, as the app and the rules do. In
    # Python a bool is an int.
    if isinstance(minimum, bool) or not isinstance(minimum, (int, float)):
        minimum = _DEFAULT_MIN_SYNC_VERSION
    version = _callable_int(data.get('syncVersion'))
    if version is None or version < minimum:
        # Do not use FAILED_PRECONDITION. Installed apps show that code as
        # "can't leave the team" and hide this message.
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.UNIMPLEMENTED,
            "This version of SushiScout is too old. Install the latest version, "
            "then try again.")


def _require_room_in_claim(db, uid: str, team_id: str, role: str) -> None:
    """Refuse a create or join that would not fit in the user's claim.

    _set_team_claims drops teams from a claim that is too long, and the team
    it drops can be one the user relies on. Call this before the write."""
    memberships = {**_user_memberships(db, uid), team_id: role}
    if len(json.dumps({'teams': memberships})) > _MAX_CLAIMS_LENGTH:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.RESOURCE_EXHAUSTED,
            "You are in too many teams. Ask an admin of one to remove you, "
            "then try again.")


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
@monitoring.monitored
def create_team(req: https_fn.CallableRequest) -> dict:
    """Create a team, make the caller its owner, and set their claim."""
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
    _require_compatible_app(db, data)

    invite_code = _unique_invite_code(db)

    team_ref = db.collection('teams').document()
    team_id = team_ref.id
    _require_room_in_claim(db, uid, team_id, 'admin')
    now = firestore.SERVER_TIMESTAMP

    batch = db.batch()
    batch.set(team_ref, {
        'name': name, 'inviteCode': invite_code, 'createdBy': uid,
        'ownerId': uid, 'createdAt': now, 'isMasterTeam': is_master, 'memberCount': 1,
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
            'createdBy': uid, 'ownerId': uid, 'isMasterTeam': is_master,
            'memberCount': 1}


@https_fn.on_call()
@monitoring.monitored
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
    _require_compatible_app(db, req.data)

    invalid_code = https_fn.HttpsError(
        https_fn.FunctionsErrorCode.NOT_FOUND, "Invalid invite code")

    def already_member(team_id: str) -> https_fn.HttpsError:
        # An earlier call can commit the join and then fail to set the claim.
        # Repair the claim here, or that person can never use the team.
        if team_id in _user_memberships(db, uid):
            _sync_team_claims(db, uid)
        return https_fn.HttpsError(
            https_fn.FunctionsErrorCode.ALREADY_EXISTS, "Already a member of this team")

    def join() -> tuple[str, dict]:
        teams = list(db.collection('teams').where('inviteCode', '==', code).limit(1).get())
        if not teams:
            raise invalid_code
        team_id = teams[0].id
        team_ref = db.collection('teams').document(team_id)
        member_ref = team_ref.collection('members').document(uid)
        if member_ref.get().exists:
            raise already_member(team_id)
        marker_ref = team_ref.collection('removedMembers').document(uid)
        marker = marker_ref.get()
        # Check the code again, and keep this read after the member read.
        # remove_team_member deletes the member document and changes the code in
        # one commit. If that commit is what cleared the member document, this read
        # finds the new code, and the removed person does not get back in.
        team = team_ref.get().to_dict() or {}
        if team.get('inviteCode') != code:
            raise invalid_code
        _require_room_in_claim(db, uid, team_id, 'member')

        batch = db.batch()
        # `create` fails if the document exists, so a double tap counts once. Do
        # not use a transaction that reads the team: a whole team joins at the same
        # time, and the calls would block each other.
        batch.create(member_ref, {'role': 'member', 'userId': uid,
                                  'joinedAt': firestore.SERVER_TIMESTAMP})
        batch.update(team_ref, {'memberCount': firestore.Increment(1)})
        # A removed member who has the new code was invited back, so delete the
        # marker. It must be the one from above: if an admin removes this person
        # after the check of the code, this commit fails, and the next attempt
        # finds the new code.
        if marker.exists:
            batch.delete(marker_ref, option=db.write_option(
                last_update_time=marker.update_time))
        else:
            batch.create(marker_ref, {'removedBy': ''})
            batch.delete(marker_ref)
        batch.set(db.collection('users').document(uid),
                  {'currentTeamId': team_id, 'teamMemberships': {team_id: 'member'}}, merge=True)
        try:
            batch.commit()
        except AlreadyExists:
            if member_ref.get().exists:
                raise already_member(team_id)
            raise FailedPrecondition('This person was just removed')
        return team_id, team

    team_id, team = _retry_on_conflict(join)

    _sync_team_claims(db, uid)
    return {'teamId': team_id, 'name': team.get('name'), 'inviteCode': code,
            'createdBy': team.get('createdBy'), 'ownerId': _team_owner(team),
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


def _team_owner(team: dict) -> str | None:
    """The uid of the person who owns a team.

    The owner is also an admin, and only they can change who the admins are.
    A team from before the owner role has no ownerId. Its creator owns it: at
    that time only the creator could be an admin, and could not leave."""
    return team.get('ownerId') or team.get('createdBy')


def _retry_on_conflict(attempt):
    """Run `attempt`, and run it again if its write precondition fails, or if
    Firestore stops the write because another call locks the same documents.

    Another call can change a document after `attempt` read it, so `attempt`
    must read and check everything itself."""
    for _ in range(5):
        try:
            return attempt()
        except (Aborted, FailedPrecondition, NotFound):
            continue
    raise https_fn.HttpsError(https_fn.FunctionsErrorCode.ABORTED,
                              "The team is busy. Try again in a moment.")


@https_fn.on_call()
@monitoring.monitored
def leave_team(req: https_fn.CallableRequest) -> dict:
    """Leave a team. The owner must transfer the team first, so that a team
    always has somebody who can manage it."""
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

    def leave() -> str | None:
        # Read the member before the team. A transfer changes both in one
        # commit, so this either finds the new owner here or fails below.
        member_snap = member_ref.get()
        team_snap = team_ref.get()
        if not team_snap.exists:
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.NOT_FOUND, "Team not found")
        if not member_snap.exists:
            # An earlier call can commit the leave and then fail to set the
            # claim, which would keep this person's access to the team.
            _sync_team_claims(db, uid)
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                                      "Not a member of this team")
        if _team_owner(team_snap.to_dict() or {}) == uid:
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                                      "Transfer ownership before you leave the team")
        user_update = _user_without_team(user_ref.get(), team_id)

        batch = db.batch()
        # The precondition also makes a double tap count once.
        batch.delete(member_ref, option=db.write_option(
            last_update_time=member_snap.update_time))
        batch.update(team_ref, {'memberCount': firestore.Increment(-1)})
        # Another phone of this person keeps its old token for up to an hour. The
        # rules refuse it because of this marker. join_team deletes the marker.
        batch.set(team_ref.collection('removedMembers').document(uid),
                  {'removedAt': firestore.SERVER_TIMESTAMP, 'removedBy': uid})
        batch.set(user_ref, user_update, merge=True)
        batch.commit()
        return user_update['currentTeamId']

    current_team_id = _retry_on_conflict(leave)
    _sync_team_claims(db, uid)
    return {'success': True, 'currentTeamId': current_team_id}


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
@monitoring.monitored
def regenerate_invite_code(req: https_fn.CallableRequest) -> dict:
    """Rotate a team's invite code. Admin-only, server-side.

    This used to be a direct client transaction on teams/{teamId} whose only
    authorization was a client-side `createdBy == uid` check — against a field
    the client could also rewrite, since the rule was `update: if
    isTeamMember(teamId)` with no field allowlist. It also generated the code
    with dart:math Random() over 6 chars and skipped the uniqueness check.
    Rules now deny all client writes to the team doc; this is the only path."""
    team_id = _require_admin_of_team(req)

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


# A browser with more than one Google account puts "u/1/" in the link. A "publish
# to web" link (/d/e/...) does not hold the id of the sheet.
_SHEET_URL_RE = re.compile(r'/spreadsheets/(?:u/\d+/)?d/(?!e/)([a-zA-Z0-9-_]+)')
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

    Use this in every admin-only callable. A claim can be up to an hour older
    than the membership, and the owner may have demoted or removed the caller
    since, so this checks the member document too."""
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
            "Only a team admin can do that")
    return team_id


def _require_owner(team_ref, uid: str) -> None:
    """Refuse everybody except the team's owner.

    Read the target's member document before you call this. A transfer changes
    the team and the new owner's member document in one commit, so a write that
    requires an unchanged member document then cannot act on a new owner."""
    if _team_owner(team_ref.get().to_dict() or {}) != uid:
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.PERMISSION_DENIED,
            "Only the team owner can do that")


def _member_argument(req: https_fn.CallableRequest) -> str:
    """The request's userId. It becomes a document id and an Auth uid."""
    user_id = req.data.get('userId')
    if (not isinstance(user_id, str) or not user_id or '/' in user_id
            or len(user_id) > 128):
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.INVALID_ARGUMENT, "Missing or invalid userId")
    return user_id


@https_fn.on_call()
@monitoring.monitored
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
@monitoring.monitored
def remove_team_member(req: https_fn.CallableRequest) -> dict:
    """Remove another person from a team. Admin-only, and only the owner can
    remove an admin.

    Deleting the member document is not enough, because three things could
    let the person back in:
      - The invite code. They know it, so the same commit changes it.
      - Their claim. It is updated here, but a token they already hold stays
        valid for up to an hour. The `removedMembers` marker makes the rules
        refuse that token's writes, and its reads of the new invite code.
      - The entry in their user document. See _user_without_team."""
    team_id = _require_admin_of_team(req)
    user_id = _member_argument(req)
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

    def removable_member():
        """The person's member document, if the caller may remove them."""
        member_snap = member_ref.get()  # before the team, see _require_owner
        if not _is_admin_record(caller_ref.get()):
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                "Only a team admin can do that")
        if not member_snap.exists:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.NOT_FOUND,
                "That person is not in this team")
        # The owner is an admin too, and cannot pass this check for themselves,
        # because the caller is never the target. So nobody removes the owner.
        if _is_admin_record(member_snap) and _team_owner(
                team_ref.get().to_dict() or {}) != req.auth.uid:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                "Only the team owner can remove an admin")
        return member_snap

    def remove() -> None:
        member_snap = removable_member()
        user_update = _user_without_team(user_ref.get(), team_id)

        now = firestore.SERVER_TIMESTAMP
        batch = db.batch()
        # Do not use a transaction here. Two removals of the same person would
        # each lock the documents that the other one must write.
        batch.delete(member_ref, option=db.write_option(
            last_update_time=member_snap.update_time))
        batch.set(team_ref.collection('removedMembers').document(user_id),
                  {'removedAt': now, 'removedBy': req.auth.uid})
        batch.update(team_ref, {
            'memberCount': firestore.Increment(-1),
            'inviteCode': new_code,
            'updatedAt': now,
        })
        batch.set(user_ref, user_update, merge=True)
        batch.commit()

    removable_member()

    # Take the claim away first. If this call fails, nothing changed and the
    # admin can try again. In the other order, a failure would leave a person
    # who is no longer listed but still has access.
    remaining = _user_memberships(db, user_id)
    remaining.pop(team_id, None)
    _set_team_claims(user_id, remaining)
    try:
        _retry_on_conflict(remove)
    finally:
        _sync_team_claims(db, user_id)

    logger.info(f"User {user_id} removed from team {team_id} by {req.auth.uid}")
    return {'success': True, 'inviteCode': new_code}


@https_fn.on_call()
@monitoring.monitored
def set_team_member_role(req: https_fn.CallableRequest) -> dict:
    """Make a member an admin, or an admin a member. Owner-only.

    The claim changes after the commit. If that step fails, the caller can
    repeat the call. Until then a demoted person's claim still says admin, but
    each admin-only callable also checks the member document."""
    team_id = _require_admin_of_team(req)
    user_id = _member_argument(req)
    role = req.data.get('role')
    if role not in ('admin', 'member'):
        raise https_fn.HttpsError(
            https_fn.FunctionsErrorCode.INVALID_ARGUMENT, "Missing or invalid role")

    db = get_db()
    team_ref = db.collection('teams').document(team_id)
    member_ref = team_ref.collection('members').document(user_id)

    def change_role() -> None:
        member_snap = member_ref.get()
        _require_owner(team_ref, req.auth.uid)
        if user_id == req.auth.uid:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                "Transfer ownership before you change your own role")
        if not member_snap.exists:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.NOT_FOUND, "That person is not in this team")
        batch = db.batch()
        batch.update(member_ref, {'role': role}, option=db.write_option(
            last_update_time=member_snap.update_time))
        batch.set(db.collection('users').document(user_id),
                  {'teamMemberships': {team_id: role}}, merge=True)
        batch.commit()

    _retry_on_conflict(change_role)
    _sync_team_claims(db, user_id)

    logger.info(f"Role of {user_id} in team {team_id} set to {role} by {req.auth.uid}")
    return {'success': True}


@https_fn.on_call()
@monitoring.monitored
def transfer_team_ownership(req: https_fn.CallableRequest) -> dict:
    """Give a team to another member. Owner-only.

    The new owner becomes an admin. The old owner stays an admin, and only the
    new owner can change that.

    A plain member becomes an admin first, claim included, and the owner after
    that. An owner whose claim does not say admin can use no admin tool, and the
    old owner cannot repeat the transfer. In this order, a failure leaves the
    old owner in charge, and they can try again."""
    team_id = _require_admin_of_team(req)
    user_id = _member_argument(req)

    db = get_db()
    team_ref = db.collection('teams').document(team_id)
    member_ref = team_ref.collection('members').document(user_id)

    def checked_member():
        """The new owner's member document, if the caller may transfer to them."""
        member_snap = member_ref.get()
        _require_owner(team_ref, req.auth.uid)
        if user_id == req.auth.uid:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                "You already own this team")
        if not member_snap.exists:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.NOT_FOUND, "That person is not in this team")
        # Nobody could transfer the team back from a deleted account.
        try:
            fb_auth.get_user(user_id)
        except fb_auth.UserNotFoundError:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                "That account was deleted, so it can't own the team")
        return member_snap

    def promote() -> None:
        member_snap = checked_member()
        if _is_admin_record(member_snap):
            return
        batch = db.batch()
        batch.update(member_ref, {'role': 'admin'}, option=db.write_option(
            last_update_time=member_snap.update_time))
        batch.set(db.collection('users').document(user_id),
                  {'teamMemberships': {team_id: 'admin'}}, merge=True)
        batch.commit()

    def transfer() -> None:
        checked_member()
        now = firestore.SERVER_TIMESTAMP
        batch = db.batch()
        batch.update(team_ref, {'ownerId': user_id, 'updatedAt': now})
        # Keep ownerSince. Firestore ignores a write that changes nothing, so
        # without it, making an admin the owner would not change this document,
        # and leave_team at the same moment could not detect the transfer.
        batch.update(member_ref, {'role': 'admin', 'ownerSince': now})
        batch.set(db.collection('users').document(user_id),
                  {'teamMemberships': {team_id: 'admin'}}, merge=True)
        batch.commit()

    _retry_on_conflict(promote)
    _sync_team_claims(db, user_id)
    _retry_on_conflict(transfer)
    # Again, because a demotion can land between the two steps.
    _sync_team_claims(db, user_id)

    logger.info(f"Team {team_id} transferred from {req.auth.uid} to {user_id}")
    return {'success': True}


def _deletion_mark(db, team_id: str):
    """The document that delete_team writes in each commit that disconnects the
    sheet. No rule names it, so clients cannot read it or write it.

    A transaction that must not overlap a delete reads this document. It must not
    read the team: each join writes the team, so the two would block each other.
    The mark does not say if a delete runs. An empty invite code says that."""
    return (db.collection('teams').document(team_id)
            .collection('server').document('deletion'))


def _delete_team_data(db, team_id: str) -> None:
    """Delete every report and event of a team."""
    for name in ('matches', 'events'):
        # Only the ids: 400 full reports can need more memory than we have.
        query = db.collection(name).where('teamId', '==', team_id).select([]).limit(400)
        while docs := list(query.get()):
            batch = db.batch()
            for doc in docs:
                batch.delete(doc.reference)
            batch.commit()


# Two members take about a second. The rest is for a big team.
@https_fn.on_call(timeout_sec=540)
@monitoring.monitored
def delete_team(req: https_fn.CallableRequest) -> dict:
    """Delete a team with its members, reports, events and settings, for good.
    Owner-only, and the owner must type the team number.

    The team document and the owner's membership go last, in one commit. If a
    step before that fails, the owner still has the team and can call again.

    The rows in the team's Google Sheet stay."""
    team_id = _require_admin_of_team(req)
    uid = req.auth.uid
    db = get_db()
    team_ref = db.collection('teams').document(team_id)
    members = team_ref.collection('members')
    settings_ref = db.collection('teamSettings').document(team_id)
    mark_ref = _deletion_mark(db, team_id)

    def close() -> None:
        """Stop every join, and the export. Each deleted report runs
        on_match_written, which would delete its row from a connected sheet."""
        team_snap = team_ref.get()
        team = team_snap.to_dict() or {}
        # The owner can finish, even if they transferred the team while the first
        # call was running. A new invite code ends that: the team continues, and
        # a former owner must not delete it later.
        finishing = team.get('deletedBy') == uid and not team.get('inviteCode')
        if _team_owner(team) != uid and not finishing:
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                "Only the team owner can do that")
        if req.data.get('name') != team.get('name'):
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                "That is not the number of this team")
        batch = db.batch()
        batch.update(team_ref, {'inviteCode': '', 'deletedBy': uid,
                                'updatedAt': firestore.SERVER_TIMESTAMP},
                     option=db.write_option(last_update_time=team_snap.update_time))
        batch.delete(settings_ref)
        batch.set(mark_ref, {'closedAt': firestore.SERVER_TIMESTAMP})
        batch.commit()

    def close_again() -> None:
        """An admin can make a new code and connect the sheet again until they are
        removed. Call this after that, and before the reports go."""
        batch = db.batch()
        batch.update(team_ref, {'inviteCode': ''})
        batch.delete(settings_ref)
        batch.set(mark_ref, {'closedAt': firestore.SERVER_TIMESTAMP})
        try:
            batch.commit()
        except NotFound:
            pass  # a double tap was faster

    def remove(batch, user_id: str) -> None:
        """Add the writes that take one person out. The rules refuse their old
        token because of the marker, so it must outlive the team."""
        user_ref = db.collection('users').document(user_id)
        batch.delete(members.document(user_id))
        batch.set(team_ref.collection('removedMembers').document(user_id),
                  {'removedAt': firestore.SERVER_TIMESTAMP, 'removedBy': uid})
        batch.set(user_ref, _user_without_team(user_ref.get(), team_id), merge=True)

    def remove_other(user_id: str) -> None:
        batch = db.batch()
        remove(batch, user_id)
        batch.commit()

    def finish() -> bool:
        """Remove the owner and the team. False if somebody joined meanwhile:
        nobody could take that person out of a team that is gone."""
        # Before the members. Each join changes the team document, so a join
        # after this read makes the commit fail.
        team_snap = team_ref.get()
        if not team_snap.exists:
            return True  # a double tap was faster
        if any(doc.id != uid for doc in members.get()):
            return False
        batch = db.batch()
        remove(batch, uid)
        batch.delete(settings_ref)
        batch.delete(mark_ref)
        batch.delete(team_ref, option=db.write_option(
            last_update_time=team_snap.update_time))
        batch.commit()
        return True

    _retry_on_conflict(close)
    finished = False
    while not finished:
        for user_id in [doc.id for doc in members.get() if doc.id != uid]:
            # The claim first, as in remove_team_member. If this fails, the
            # person is still in the list, and the next call finds them.
            remaining = _user_memberships(db, user_id)
            remaining.pop(team_id, None)
            _set_team_claims(user_id, remaining)
            _retry_on_conflict(lambda: remove_other(user_id))
            _sync_team_claims(db, user_id)
        _retry_transient(close_again, attempts=3)
        _delete_team_data(db, team_id)
        finished = _retry_on_conflict(finish)
    _sync_team_claims(db, uid)
    # A phone of the owner could still upload until `finish`.
    _delete_team_data(db, team_id)

    logger.info(f"Team {team_id} deleted by {uid}")
    return {'success': True}


def _claim_sheet_for_team(db, team_id: str, sheet_id: str) -> bool:
    """Store the team's sheet id, unless another team already uses that sheet.

    Every team shares its sheet with the same service account, so a write
    probe proves only that WE can write to a sheet, not that the caller owns
    it. Uniqueness stops an admin of one team from exporting into another
    team's connected sheet. The check and the write share one transaction, so
    two teams cannot claim the same sheet at the same moment.

    Refuses a team that delete_team closed. With the sheet connected again, each
    deleted report would lose its row, and no other team could use that sheet."""
    settings = db.collection('teamSettings')

    @firestore.transactional
    def claim(transaction) -> bool:
        # The mark before the team. delete_team changes both in one commit, so
        # this either finds the closed team here or fails at the commit. Do not
        # read the team in the transaction (see _deletion_mark).
        _deletion_mark(db, team_id).get(transaction=transaction)
        team = db.collection('teams').document(team_id).get()
        if not (team.to_dict() or {}).get('inviteCode'):
            raise https_fn.HttpsError(
                https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                "This team is being deleted")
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

    def attempt() -> bool:
        try:
            return claim(db.transaction(max_attempts=1))
        except ValueError as e:
            # The client library's answer to a commit that Firestore aborted.
            raise e.__cause__ or e
        except InvalidArgument as e:
            # "The referenced transaction has expired or is no longer valid."
            # The commit can say that. So can the rollback that the client
            # library does after an abort, and that hides the abort.
            raise Aborted(e.message) from e

    # Two connections at the same moment can lock each other out. The client
    # library starts a transaction again without a wait, so both would meet
    # again. The random wait here lets one of them go first.
    return _retry_transient(attempt, attempts=5, base_delay=0.1)


@https_fn.on_call(
    secrets=["GOOGLE_SHEETS_CREDENTIALS"],
    # The same Sheets client as on_match_written, with the same two limits: it
    # needs more than 256 MiB, and its connection is not thread-safe.
    memory=options.MemoryOption.MB_512,
    concurrency=1,
)
@monitoring.monitored
def set_team_sheet(req: https_fn.CallableRequest) -> dict:
    """Point a team's Sheets export at a spreadsheet the team owns.

    Validated server-side and stored with the Admin SDK: rules deny client
    writes to googleSheetId, the same server-authoritative pattern used for
    team membership."""
    team_id = _require_admin_of_team(req)
    raw_sheet = req.data.get('sheetId') or ''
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
        # Few attempts, because an admin waits for the answer.
        has_write_access = _retry_transient(
            lambda: sheets_service.verify_write_access(sheet_id), attempts=4)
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
    except Exception as e:
        # Not a sharing problem, so do not say "share it as Editor".
        logger.error(f"Could not check sheet {sheet_id} for team {team_id}: {e}")
        # Google's refusal of a file is normal. Anything else can be our fault,
        # and the HttpsError below would hide it from Sentry.
        if not (isinstance(e, HttpError) or _is_transient(e)):
            monitoring.report(e)
        if _is_transient(e):
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.UNAVAILABLE,
                message="Google Sheets is busy. Wait a minute, then try again."
            ) from e
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
            message=(
                "Google Sheets can't use that file. If it is an Excel file, save "
                "it as a Google Sheet first, then connect the new link."
            )
        ) from e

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
        # Firestore still refuses after the last attempt. Unhandled, that
        # reaches the admin as the bare message "INTERNAL".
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
    # more exposed. Match the 512 MiB bump, and the concurrency for the reason
    # given there.
    memory=options.MemoryOption.MB_512,
    concurrency=1,
    # Normally a few seconds. The rest is for the lease and the Sheets quota.
    timeout_sec=300,
)
@monitoring.monitored
def backfill_event_to_sheets(req: https_fn.CallableRequest) -> dict:
    """Make the event's tab agree with Firestore, in one batch.

    This is the admin's repair tool. It updates or adds the row of each live
    report, removes the rows of trashed reports, and collapses duplicates. It
    leaves every row alone that it cannot tie to a report of this event.
    Idempotent: a second run changes nothing."""
    from services.sheet_lease import TabBusyError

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

        spreadsheet_id = _get_team_sheet_id(event_team_id)
        if not spreadsheet_id:
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                message="This team has no Google Sheet configured"
            )

        reports_ref = db.collection('matches').where('eventId', '==', event_id)
        reports_ref = reports_ref.where('teamId', '==', event_team_id)

        tab = _event_tab_name(event_id, event_team_id)

        def export(waiting, check):
            docs = {doc.id: doc.to_dict() for doc in reports_ref.stream()}
            # A waiting report can be deleted already, so the query misses it.
            # Its row must still go, because this export clears its mark.
            docs = {**_load_reports([i for i in waiting if i not in docs]), **docs}
            if _sheet_changed(event_team_id, spreadsheet_id):
                return _NOTHING_EXPORTED
            return _export_documents(
                spreadsheet_id, tab, event_id, event_team_id, docs, check)

        result = _export_in_lease(
            spreadsheet_id, tab, export, budget=_BACKFILL_BUDGET_SECONDS)
        logger.info(f"Backfill complete for {event_id}: {result}")

        return {
            'success': True,
            'eventId': event_id,
            'syncedCount': result['synced'],
            'failedCount': result['failed'],
            'removedCount': result['removed'],
        }

    except https_fn.HttpsError:
        raise
    except Exception as e:
        logger.error(f"Backfill failed: {str(e)}")
        if isinstance(e, TabBusyError) or _is_transient(e):
            # Not UNAVAILABLE: the app takes that for a problem with its own
            # connection, and would hide this message.
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.RESOURCE_EXHAUSTED,
                message="Google Sheets is busy. Wait a minute, then try again."
            ) from e
        if isinstance(e, HttpError) and e.resp.status in (403, 404):
            from services.sheets_service import get_sheets_service
            raise https_fn.HttpsError(
                code=https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                message=(
                    "Can't open the team's sheet. Share it as Editor with "
                    f"{get_sheets_service().service_account_email}, then try again."
                )
            ) from e
        raise https_fn.HttpsError(
            code=https_fn.FunctionsErrorCode.INTERNAL,
            message=f"Backfill failed: {str(e)}"
        )
