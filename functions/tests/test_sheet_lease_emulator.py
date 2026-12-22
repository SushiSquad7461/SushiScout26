"""The lease and the export against the real Firestore client library.

Skipped unless the emulator runs. From the repo root:

    firebase emulators:exec --only firestore --project demo-sushiscout \\
        "cd functions && ./venv/bin/python -m pytest tests/test_sheet_lease_emulator.py"
"""

import os
import threading
import time
import unittest
import uuid
from datetime import datetime
from unittest.mock import patch

with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

from services.sheet_lease import LeaseLostError, TabBusyError, TabLease
from services.sheets_service import SheetsService
from tests.fakes import FakeSpreadsheet


@unittest.skipUnless(os.environ.get('FIRESTORE_EMULATOR_HOST'), 'needs the Firestore emulator')
class TestLeaseOnEmulator(unittest.TestCase):

    def setUp(self):
        from google.auth.credentials import AnonymousCredentials
        from google.cloud import firestore

        def client():
            return firestore.Client(project='demo-sushiscout', credentials=AnonymousCredentials())
        self.db, self.new_client = client(), client
        self.book_id = uuid.uuid4().hex

    def test_only_one_writer_at_a_time(self):
        inside, most, errors = [], [], []

        def work(n):
            try:
                lease = TabLease(self.new_client(), self.book_id, 'evt/1')
                main._retry_transient(lambda: lease.mark(f'r{n}'))
                waiting = lease.acquire(time.time() + 40, f'r{n}')
                if waiting is None:
                    return
                inside.append(n)
                most.append(len(inside))
                time.sleep(0.05)
                lease.check()
                inside.remove(n)
                main._retry_transient(lambda: lease.release(waiting))
            except Exception as e:  # noqa: BLE001 — a thread cannot fail the test itself
                errors.append(e)

        threads = [threading.Thread(target=work, args=(n,)) for n in range(20)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=50)
        self.assertEqual(errors, [])
        self.assertEqual(max(most), 1)
        self.assertFalse(self.db.collection('sheet_leases').document(f'{self.book_id}_evt%2F1').get().exists)

    def test_expiry_and_ownership(self):
        slow, fast = (TabLease(self.db, self.book_id, 'evt') for _ in range(2))
        with patch('services.sheet_lease.LEASE_SECONDS', 1):
            slow.acquire(time.time())
        with self.assertRaises(TabBusyError):
            fast.acquire(time.time())
        fast.acquire(time.time() + 10)
        with self.assertRaises(LeaseLostError):
            slow.check()
        slow.release({})
        with self.assertRaises(TabBusyError):
            TabLease(self.db, self.book_id, 'evt').acquire(time.time())
        fast.release({})

    def test_exports_and_backfills_an_event(self):
        event, book = f't1_{self.book_id}', FakeSpreadsheet()
        self.db.collection('events').document(event).set({'teamId': 't1', 'programType': 'FRC'})
        self.db.collection('teamSettings').document('t1').set({'googleSheetId': self.book_id})
        for team in (254, 118, 33):
            self.db.collection('matches').document(f'{event}_qm1_0{team}').set({
                'eventId': event, 'teamId': 't1', 'matchId': f'{event}_qm1', 'matchNumber': 1,
                'teamNumber': team, 'scouterName': 'sam', 'gameData': {},
                'createdAt': datetime(2026, 3, 1), 'isDeleted': team == 33})
        with patch('services.sheets_service.build', return_value=book), \
                patch('services.sheets_service.service_account.Credentials'):
            service = SheetsService('{}')
        with patch.object(main, 'get_db', return_value=self.db), \
                patch('services.sheets_service.get_sheets_service', return_value=service):
            for team in (254, 118, 33, 254):
                main.sync_report_to_sheets(event, f'{event}_qm1_0{team}', {'teamId': 't1'})
            req = unittest.mock.Mock(data={'eventId': event})
            req.auth.token = {'teams': {'t1': 'member'}}
            result = main.backfill_event_to_sheets.__wrapped__.__wrapped__(req)

        self.assertEqual([r[3] for r in book.rows(self.book_id)], ['Team #', 254, 118])
        self.assertEqual((result['syncedCount'], result['failedCount']), (2, 0))


if __name__ == '__main__':
    unittest.main()
