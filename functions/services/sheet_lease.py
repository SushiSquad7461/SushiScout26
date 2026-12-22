"""A short lease on one sheet tab, held in a server-only Firestore document.

A sheet has no locks, and its rows are addressed by number. So two function
instances that read a tab and then write it can lose a row, duplicate it, or
overwrite another report. Every writer of a tab takes this lease first.

The document also lists the reports that wait for export. Whoever gets the
lease exports all of them in one batch, so a burst of saves costs a few Sheets
calls, not a few per report. The list only says what to look at next. The sheet
itself stays the only record of which rows exist.

Every change is a compare-and-swap: read the document, then write it only if its
update time is still the same. A transaction would be the usual choice, but it
keeps a lock between its read and its commit. In a burst, those locks block one
another until Firestore times them out, which takes seconds.

Clients cannot touch `sheet_leases`: firestore.rules has no match block for it,
and rules deny by default."""

import random
import time
import uuid
from typing import Any, Callable, Dict, Optional
from urllib.parse import quote

from firebase_admin import firestore
from google.api_core.exceptions import (
    Aborted, Conflict, FailedPrecondition, NotFound, RetryError, ServerError,
    TooManyRequests)

# An instance that crashed cannot release its lease, so a lease expires.
LEASE_SECONDS = 120
# A Sheets call can last 60 s (the googleapiclient socket timeout). No write may
# start with less than that left, or it could land after the lease expired.
_MIN_SECONDS_LEFT = 75
_MAX_POLL_SECONDS = 8.0
_EDIT_ATTEMPTS = 20


class LeaseLostError(Exception):
    """The lease expired, and another instance took it."""


class TabBusyError(Exception):
    """The lease did not come free in time."""


class TabLease:
    """One attempt to become the only writer of a tab."""

    def __init__(self, db, spreadsheet_id: str, tab: str):
        self._db = db
        # A tab name can hold characters that a document id cannot.
        self._ref = db.collection('sheet_leases').document(
            f"{spreadsheet_id}_{quote(tab, safe='')}")
        self._token = uuid.uuid4().hex
        self._expires_at = 0.0

    def mark(self, report_id: str) -> None:
        """Ask for the export of a report, by us or by whoever holds the lease."""
        self._ref.set({'pending': {report_id: self._token}}, merge=True)

    def acquire(self, deadline: float, report_id: Optional[str] = None) -> Optional[Dict[str, str]]:
        """Wait for the lease. Returns the marks of all reports that wait.

        Returns None when our own mark on `report_id` is gone: another instance
        exported the report, or a later event for it took over."""
        poll = 0.5
        while True:
            try:
                snapshot = self._ref.get()
                data = snapshot.to_dict() or {}
                pending = data.get('pending') or {}
                if report_id and pending.get(report_id) != self._token:
                    return None
                expires_at = time.time() + LEASE_SECONDS
                if not self._is_held(data) and self._swap(
                        snapshot, {'holder': self._token, 'expiresAt': expires_at}):
                    self._expires_at = expires_at
                    return pending
            except (Aborted, RetryError, ServerError, TooManyRequests):
                pass  # contention or a Firestore blip: the same as "not yet"
            if time.time() >= deadline:
                raise TabBusyError(f"No lease on {self._ref.id} in time")
            time.sleep(poll * random.uniform(0.5, 1))
            poll = min(poll * 1.5, _MAX_POLL_SECONDS)

    def check(self) -> None:
        """Prove that we still hold the lease, and renew it when it runs low.
        Call this before every write. Raises LeaseLostError."""
        if self._expires_at - time.time() < _MIN_SECONDS_LEFT:
            expires_at = time.time() + LEASE_SECONDS
            self._edit(lambda data: {'expiresAt': expires_at})
            self._expires_at = expires_at

    def release(self, done: Dict[str, str]) -> None:
        """Free the lease and remove the marks in `done`. A report that got a
        new mark in the meantime stays listed, because it changed again."""
        def without_done(data):
            pending = {
                report_id: token
                for report_id, token in (data.get('pending') or {}).items()
                if done.get(report_id) != token
            }
            return pending and {
                'pending': pending,
                'holder': firestore.DELETE_FIELD, 'expiresAt': firestore.DELETE_FIELD,
            }

        try:
            self._edit(without_done)
        except LeaseLostError:
            pass  # not ours to free any more

    def _is_held(self, data: Dict[str, Any]) -> bool:
        """True if another instance holds the lease. Our own token does not
        count: a claim can succeed although its reply got lost."""
        return (data.get('holder') not in (None, self._token)
                and data.get('expiresAt', 0) > time.time())

    def _edit(self, change: Callable[[Dict[str, Any]], Dict[str, Any]]) -> None:
        """Apply `change` to the document while we hold the lease."""
        for _ in range(_EDIT_ATTEMPTS):
            snapshot = self._ref.get()
            data = snapshot.to_dict() or {}
            if data.get('holder') != self._token:
                raise LeaseLostError(self._ref.id)
            if self._swap(snapshot, change(data)):
                return
            time.sleep(random.uniform(0, 0.25))  # another report got its mark
        raise Aborted(f"Too much contention on {self._ref.id}")

    def _swap(self, snapshot, fields: Dict[str, Any]) -> bool:
        """Update the document, or delete it if `fields` is empty. Returns False,
        and changes nothing, if someone wrote it after `snapshot`."""
        try:
            if not snapshot.exists:
                self._ref.create(fields)
                return True
            unchanged = self._db.write_option(last_update_time=snapshot.update_time)
            if fields:
                self._ref.update(fields, option=unchanged)
            else:
                self._ref.delete(option=unchanged)
            return True
        except (Conflict, FailedPrecondition, NotFound):
            return False
