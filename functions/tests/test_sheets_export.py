"""Behavior of the Firestore -> Sheets export, against an in-memory Firestore and
spreadsheet. Each test runs the real trigger or callable and then looks at the
rows that are left in the sheet."""

import ssl
import threading
import time
import unittest
from datetime import datetime
from unittest.mock import Mock, patch

from google.api_core.exceptions import Aborted, RetryError, ServiceUnavailable

with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

from services.sheet_lease import LEASE_SECONDS, LeaseLostError, TabBusyError, TabLease
from services.sheets_service import FRC_HEADERS, SheetsService
from tests.fakes import (
    FakeDocument, FakeFirestore, FakeSheetsApi, FakeSpreadsheet, http_error)

TEAM, EVENT, TAB, BOOK = 't1', 't1_evt', 'evt', 'book1'
_real_sleep = time.sleep


class Clock:
    """Time that moves only when the code sleeps."""

    def __init__(self):
        self.now = 1_000_000.0

    def time(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class ExportTestCase(unittest.TestCase):

    def setUp(self):
        self.db, self.book = FakeFirestore(), FakeSpreadsheet()
        self.sheets = FakeSheetsApi({BOOK: self.book})
        self.db.collection('events').document(EVENT).set(
            {'teamId': TEAM, 'programType': 'FRC'})
        self.db.collection('teamSettings').document(TEAM).set({'googleSheetId': BOOK})
        self.instance = threading.local()
        self.sleepers, self.threads = set(), []
        for target, name, new in (
            (main, 'get_db', lambda: self.db),
            (main.logger, 'warn', Mock()), (main.logger, 'error', Mock()),
            (main.logger, 'info', Mock()), (main.logger, 'debug', Mock()),
        ):
            self._patch(patch.object(target, name, new))
        # Patched here, not in new_service: patching is not thread-safe.
        self._patch(patch('services.sheets_service.build', lambda *a, **k: self.sheets))
        self._patch(patch('services.sheets_service.service_account.Credentials'))
        self._patch(patch('services.sheets_service.get_sheets_service', self._service))
        self._patch(patch('time.sleep', self._sleep))

    def _patch(self, patcher):
        patcher.start()
        self.addCleanup(patcher.stop)

    def _service(self):
        """One SheetsService per thread: each thread stands for one instance."""
        if not hasattr(self.instance, 'service'):
            self.instance.service = self.new_service()
        return self.instance.service

    @staticmethod
    def new_service():
        return SheetsService('{"client_email": "bot@x.iam"}')

    def _sleep(self, _seconds):
        """Do not sleep: continue as soon as any document changes."""
        self.sleepers.add(threading.get_ident())
        with self.db.changed:
            self.db.changed.wait(timeout=0.01)

    def use_fake_clock(self):
        clock = Clock()
        self._patch(patch('time.time', clock.time))
        self._patch(patch('time.sleep', clock.sleep))
        return clock

    # --- Match documents and trigger events ---

    def report(self, match=1, team=254, **fields):
        return {
            'eventId': EVENT, 'teamId': TEAM, 'programType': 'FRC',
            'matchId': f'{EVENT}_qm{match}', 'matchNumber': match,
            'teamNumber': team, 'alliance': 'Red', 'scouterName': 'sam',
            'gameData': {'auto_fuel': 1}, 'comments': '',
            'createdAt': datetime(2026, 3, 1, 10, 0, 0), 'isDeleted': False,
            **fields,
        }

    def write(self, report_id, data):
        """Write (or, with None, delete) a match document. Returns its event."""
        ref = self.db.collection('matches').document(report_id)
        before = ref.get().to_dict()
        ref.delete() if data is None else ref.set(data)
        event = Mock(params={'reportId': report_id})
        event.data.before = Mock(to_dict=lambda: before) if before else None
        event.data.after = Mock(to_dict=lambda: data) if data else None
        return event

    def save(self, match=1, team=254, report_id=None, **fields):
        return self.write(report_id or f'{EVENT}_qm{match}_{team}',
                          self.report(match, team, **fields))

    def trash(self, report_id):
        data = self.db.collection('matches').document(report_id).get().to_dict()
        return self.write(report_id, {**data, 'isDeleted': True})

    def export(self, event):
        main.on_match_written.__wrapped__(event)

    def backfill(self):
        req = Mock(data={'eventId': EVENT})
        req.auth.token = {'teams': {TEAM: 'admin'}}
        return main.backfill_event_to_sheets.__wrapped__.__wrapped__(req)

    # --- Interleaving ---

    def start(self, *events):
        """Run each event on its own instance. Returns when every instance has
        finished or waits for the lease."""
        threads = [threading.Thread(target=self.export, args=(e,), daemon=True)
                   for e in events]
        self.threads += threads
        for t in threads:
            t.start()
        while any(t.is_alive() and t.ident not in self.sleepers for t in threads):
            _real_sleep(0)

    def finish(self):
        """Wait for the instances that `start` left running."""
        for t in self.threads:
            t.join(timeout=20)
            self.assertFalse(t.is_alive(), 'an instance is stuck')
        self.assertEqual(self.db.ids('sheet_leases'), [], 'a lease or a mark was left behind')

    def once(self, hooks, kind, action):
        """Run `action` at the first call of `kind`, and never again."""
        def hook():
            del hooks[kind]
            action()
        hooks[kind] = hook

    # --- Sheet contents ---

    def seed(self, *reports):
        """A styled tab that already holds these (match, team, comment) rows."""
        svc = self.new_service()
        self.book.add_tab(TAB, [FRC_HEADERS] + [
            svc.transform_match_report(self.report(m, t, comments=c))
            for m, t, c in reports])

    def summary(self):
        """(match #, team #, comment) of each row below the header."""
        header, *rows = self.book.rows(TAB)
        self.assertEqual(header, FRC_HEADERS)
        return [(r[2], r[3], r[24]) for r in rows]


class TestExportBasics(ExportTestCase):

    def test_first_report_creates_a_styled_tab_with_its_row(self):
        self.export(self.save(comments='hi'))

        self.assertEqual(self.summary(), [(1, 254, 'hi')])
        self.assertEqual(self.book.tabs[TAB]['frozen'], 1)

    def test_edit_updates_the_row_in_place(self):
        self.export(self.save(comments='old'))
        self.export(self.save(comments='new'))

        self.assertEqual(self.summary(), [(1, 254, 'new')])

    def test_trash_restore_and_hard_delete(self):
        rid = f'{EVENT}_qm1_254'
        self.export(self.save())
        self.export(self.trash(rid))
        self.assertEqual(self.summary(), [])

        self.export(self.save(comments='restored'))
        self.assertEqual(self.summary(), [(1, 254, 'restored')])

        self.export(self.write(rid, None))
        self.assertEqual(self.summary(), [])

    def test_delete_never_creates_the_tab(self):
        """A team can connect a sheet mid-competition, then trash a match that
        predates the tab."""
        self.save()
        self.export(self.trash(f'{EVENT}_qm1_254'))

        self.assertEqual(self.book.tabs, {})

    def test_team_without_a_sheet_is_a_silent_noop(self):
        self.db.collection('teamSettings').document(TEAM).delete()
        self.export(self.save())

        self.assertEqual(self.book.calls, [])
        self.assertEqual(self.db.ids('sheet_leases'), [])

    def test_a_styling_failure_never_drops_the_row(self):
        style = SheetsService._style_sheet

        def broken(svc, *args, **kwargs):
            self.once(self.book.before, 'batchUpdate', Mock(side_effect=http_error(500)))
            return style(svc, *args, **kwargs)

        with patch.object(SheetsService, '_style_sheet', broken):
            self.export(self.save())

        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_event_program_type_decides_the_columns(self):
        self.db.collection('events').document(EVENT).set(
            {'teamId': TEAM, 'programType': 'FTC'})
        report = self.report()
        del report['programType']
        self.export(self.write(f'{EVENT}_qm1_254', report))

        header, row = self.book.rows(TAB)
        self.assertEqual(len(row), len(header))


class TestTransientErrors(ExportTestCase):

    def test_first_sheets_call_is_retried(self):
        """get_or_create_sheet used to hide the HttpError in a bare Exception."""
        for status in (429, 500, 503):
            with self.subTest(status=status):
                self.book.tabs.clear()
                self.instance = threading.local()
                self.once(self.book.before, 'get', Mock(side_effect=http_error(status)))
                self.export(self.save())
                self.assertEqual(self.summary(), [(1, 254, '')])

    def test_export_survives_minutes_without_quota(self):
        """One project-wide quota serves all teams, so a busy event can use it
        up for more than the one minute that it takes to refill."""
        clock = self.use_fake_clock()
        quota_back = clock.now + 300

        def check_quota():
            if clock.now < quota_back:
                raise http_error(429, 'Quota exceeded')

        self.book.before = {kind: check_quota for kind in (
            'get', 'values.get', 'batchUpdate', 'values.append')}
        self.export(self.save())

        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_delete_is_retried(self):
        for kind in ('values.get', 'batchUpdate'):
            with self.subTest(kind=kind):
                self.seed((1, 254, ''))
                self.save()
                self.once(self.book.before, kind, Mock(side_effect=http_error(503)))
                self.export(self.trash(f'{EVENT}_qm1_254'))
                self.assertEqual(self.summary(), [])

    def test_a_broken_connection_is_retried(self):
        self.seed()
        self.once(self.book.before, 'values.append',
                  Mock(side_effect=ssl.SSLError('bad record mac')))
        self.export(self.save())
        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_a_write_that_landed_although_it_failed_is_not_repeated(self):
        self.seed()
        self.once(self.book.after, 'values.append', Mock(side_effect=TimeoutError))
        self.export(self.save())
        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_deleting_an_absent_row_is_not_an_error(self):
        self.seed((2, 118, ''))
        self.save()
        self.export(self.trash(f'{EVENT}_qm1_254'))
        self.assertEqual(self.summary(), [(2, 118, '')])

    def test_delete_failure_is_not_swallowed(self):
        self.seed((1, 254, ''))
        self.save()
        self.book.before['batchUpdate'] = Mock(side_effect=http_error(403))

        with self.assertRaises(Exception):
            self.export(self.trash(f'{EVENT}_qm1_254'))


class TestQuotaCost(ExportTestCase):

    def test_reads_per_report(self):
        self.seed((1, 254, ''))
        self.export(self.save(1, 254))
        cold = self.book.count(reads=True)
        self.export(self.save(2, 254))
        self.export(self.trash(f'{EVENT}_qm2_254'))
        warm = self.book.count(reads=True) - cold

        self.assertLessEqual(cold, 2)
        self.assertLessEqual(warm, 2)  # two reports
        self.assertEqual(self.book.count(reads=False), 3)

    def test_recovers_when_the_tab_was_deleted_meanwhile(self):
        self.export(self.save(1, 254))
        self.book.tabs.clear()
        self.export(self.save(2, 254))

        self.assertEqual(self.summary(), [(2, 254, '')])

    def test_recovers_when_the_tab_was_deleted_and_made_again(self):
        self.export(self.save(1, 254))
        self.seed((1, 254, ''), (2, 118, ''))
        self.book.tabs[TAB]['id'] = 999
        self.export(self.trash(f'{EVENT}_qm1_254'))

        self.assertEqual(self.summary(), [(2, 118, '')])

    def test_recovers_when_a_person_makes_the_tab_at_the_same_moment(self):
        self.once(self.book.after, 'get', lambda: self.book.add_tab(TAB, []))
        self.export(self.save())

        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_a_blank_tab_gets_headers(self):
        self.book.add_tab(TAB, [])
        self.export(self.save())

        self.assertEqual(self.summary(), [(1, 254, '')])


class TestLeadingZeroIds(ExportTestCase):
    """A scout who typed "0254" made a document id that ends in _0254, but the
    sheet holds the number 254."""
    ZERO = f'{EVENT}_qm1_0254'

    def test_edit_updates_and_trash_deletes(self):
        self.export(self.save(report_id=self.ZERO, comments='old'))
        self.export(self.save(report_id=self.ZERO, comments='new'))
        self.assertEqual(self.summary(), [(1, 254, 'new')])

        self.export(self.trash(self.ZERO))
        self.assertEqual(self.summary(), [])

    def test_other_reports_stay_untouched(self):
        self.seed((1, 254, 'a'), (10, 254, 'b'), (1, 2540, 'c'), (1, 25, 'd'))
        self.save(report_id=self.ZERO)
        self.export(self.trash(self.ZERO))

        self.assertEqual(self.summary(), [(10, 254, 'b'), (1, 2540, 'c'), (1, 25, 'd')])

    def test_two_live_reports_that_differ_only_by_the_zero(self):
        """Both are real reports. Trashing one must not remove the other."""
        self.export(self.save(report_id=self.ZERO, comments='zero'))
        self.export(self.save(comments='plain'))
        self.assertEqual(sorted(self.summary()), [(1, 254, 'plain'), (1, 254, 'zero')])

        self.export(self.trash(self.ZERO))
        self.assertEqual(self.summary(), [(1, 254, 'plain')])


class TestRaces(ExportTestCase):

    def test_two_first_reports_of_a_new_event(self):
        first, second = self.save(1, 254), self.save(1, 118)
        self.once(self.book.after, 'get', lambda: self.start(second))
        self.export(first)
        self.finish()

        self.assertEqual(sorted(self.summary()), [(1, 118, ''), (1, 254, '')])

    def test_headers_never_overwrite_a_row(self):
        first, second = self.save(1, 254), self.save(1, 118)
        self.once(self.book.after, 'batchUpdate', lambda: self.start(second))
        self.export(first)
        self.finish()

        self.assertEqual(sorted(self.summary()), [(1, 118, ''), (1, 254, '')])

    def test_save_and_quick_edit_make_one_row(self):
        self.seed()
        created = self.save(comments='first')
        self.once(self.book.after, 'values.get',
                  lambda: self.start(self.save(comments='edited')))
        self.export(created)
        self.finish()

        self.assertEqual(self.summary(), [(1, 254, 'edited')])

    def test_events_out_of_order_keep_the_newest_data(self):
        self.seed()
        created = self.save(comments='first')
        edited = self.save(comments='edited')
        self.export(edited)
        self.export(created)
        self.assertEqual(self.summary(), [(1, 254, 'edited')])

        trashed = self.trash(f'{EVENT}_qm1_254')
        self.export(trashed)
        self.export(edited)
        self.assertEqual(self.summary(), [])

    def test_trash_does_not_shift_another_update(self):
        for match, comment in ((1, 'x'), (2, 'y'), (3, 'z')):
            self.save(match, 254, comments=comment)
        self.seed((1, 254, 'x'), (2, 254, 'y'), (3, 254, 'z'))
        edit = self.save(2, 254, comments='y2')
        self.once(self.book.after, 'values.get',
                  lambda: self.start(self.trash(f'{EVENT}_qm1_254')))
        self.export(edit)
        self.finish()

        self.assertEqual(self.summary(), [(2, 254, 'y2'), (3, 254, 'z')])

    def test_backfill_and_trigger_do_not_duplicate(self):
        self.seed()
        self.save(1, 254)
        self.once(self.book.after, 'values.get',
                  lambda: self.start(self.save(2, 254), self.save(1, 254, comments='edited')))
        self.backfill()
        self.finish()

        self.assertEqual(sorted(self.summary()), [(1, 254, 'edited'), (2, 254, '')])


class TestLease(ExportTestCase):
    RID = f'{EVENT}_qm1_254'

    def _lease_doc(self):
        return self.db.collection('sheet_leases').document(f'{BOOK}_{TAB}')

    def _hold(self, seconds, **pending):
        self._lease_doc().set({
            'holder': 'other', 'expiresAt': time.time() + seconds, 'pending': pending})

    def test_a_burst_is_exported_in_one_batch(self):
        """An offline phone that comes back sends all its reports at once."""
        first = self.save(1, 254)
        burst = [self.save(match, 118) for match in range(2, 32)]
        self.once(self.book.after, 'values.get', lambda: self.start(*burst))
        self.export(first)
        self.finish()

        self.assertEqual(len(set(self.summary())), 31)
        # The first report also creates the tab. Its lookups, then the batch's.
        self.assertLessEqual(self.book.count(reads=True), 4)
        self.assertLessEqual(self.book.count(reads=False), 4)

    def test_a_firestore_blip_does_not_stop_the_wait(self):
        self.seed()
        event = self.save()
        get, blips = FakeDocument.get, [
            ServiceUnavailable('blip'), RetryError('timeout', None), Aborted('contention')]

        def flaky(ref):
            if ref.path.startswith('sheet_leases/') and blips:
                raise blips.pop()
            return get(ref)

        with patch.object(FakeDocument, 'get', flaky):
            self.export(event)
        self.assertEqual(blips, [])
        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_waits_out_the_lease_of_a_crashed_instance(self):
        clock = self.use_fake_clock()
        self.save(2, 118)
        self._hold(120, **{f'{EVENT}_qm2_118': 'crashed'})
        started = clock.now
        self.export(self.save(1, 254))

        self.assertGreaterEqual(clock.now - started, 120)
        self.assertLess(clock.now - started, 140)
        # The report of the crashed instance is not lost either.
        self.assertEqual(sorted(self.summary()), [(1, 254, ''), (2, 118, '')])
        self.finish()

    def test_an_instance_that_lost_its_lease_does_not_write(self):
        clock = self.use_fake_clock()
        self.seed((1, 254, 'x'), (2, 254, 'y'), (3, 254, 'z'))
        for match in (1, 2, 3):
            self.save(match, 254)
        edit = self.save(2, 254, comments='y2')

        def stall():
            clock.now += 200
            other = self.trash(self.RID)
            t = threading.Thread(target=self.export, args=(other,))
            t.start()
            t.join(timeout=20)

        self.once(self.book.after, 'values.get', stall)
        self.export(edit)
        self.finish()

        self.assertEqual(self.summary(), [(2, 254, 'y2'), (3, 254, 'z')])

    def test_gives_up_in_time_and_keeps_the_mark(self):
        clock = self.use_fake_clock()
        self._hold(10_000)
        started = clock.now
        with self.assertRaises(Exception):
            self.export(self.save(1, 254))
        self.assertLess(clock.now - started, 540)
        self.assertIn(self.RID, self._lease_doc().get().to_dict()['pending'])

        self._lease_doc().set({'holder': None}, merge=True)
        self.export(self.save(2, 118))
        self.assertEqual(sorted(self.summary()), [(1, 254, ''), (2, 118, '')])

    def test_an_outage_delays_a_report_but_does_not_lose_it(self):
        self.use_fake_clock()
        self.seed()
        self.book.before['values.get'] = Mock(side_effect=http_error(503))
        with self.assertRaises(Exception):
            self.export(self.save(1, 254))
        self.book.before.clear()
        self.export(self.save(2, 118))

        self.assertEqual(sorted(self.summary()), [(1, 254, ''), (2, 118, '')])
        self.finish()

    def test_a_report_that_sheets_refuses_does_not_block_the_others(self):
        self.seed()
        bad = f'{EVENT}_qm9_9'
        self.save(9, 9)
        self._lease_doc().set({'pending': {bad: 'abandoned'}})
        sync_rows = SheetsService.sync_rows

        def refuse(svc, book, tab, program, rows, check):
            if rows.get(bad):
                raise http_error(400)
            return sync_rows(svc, book, tab, program, rows, check)

        with patch.object(SheetsService, 'sync_rows', refuse):
            self.export(self.save(1, 254))
            self.assertEqual(self.summary(), [(1, 254, '')])
            with self.assertRaises(Exception):
                self.export(self.save(9, 9))
        self.finish()

    def test_a_failed_settings_read_is_not_taken_for_no_sheet(self):
        with patch.object(main, '_get_team_sheet_id',
                          side_effect=[ServiceUnavailable('blip'), BOOK]):
            self.export(self.save())

        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_two_events_with_one_tab_keep_each_others_rows(self):
        """Legacy event ids have no team prefix, so `evt` and `t1_evt` map to
        the same tab."""
        self.db.collection('events').document(TAB).set({'teamId': TEAM, 'programType': 'FRC'})
        legacy = self.write('evt_qm5_33', self.report(5, 33, eventId=TAB, matchId='evt_qm5'))
        self._lease_doc().set({'pending': {'evt_qm5_33': 'abandoned'}})
        self.export(self.save(1, 254))
        self.export(legacy)

        self.assertEqual(sorted(self.summary()), [(1, 254, ''), (5, 33, '')])

    def test_a_late_event_of_a_document_that_moved_to_another_event(self):
        self.seed()
        late = self.save(1, 254)
        self.save(1, 254, eventId='t1_other')
        self.export(late)

        self.assertEqual(self.summary(), [])

    def test_only_the_holder_can_release(self):
        clock = self.use_fake_clock()
        slow, fast = (TabLease(self.db, BOOK, TAB) for _ in range(2))
        slow.acquire(deadline=clock.now)
        with self.assertRaises(TabBusyError):
            fast.acquire(deadline=clock.now)
        clock.now += LEASE_SECONDS
        fast.acquire(deadline=clock.now)
        slow.release({})

        with self.assertRaises(LeaseLostError):
            slow.check()
        with self.assertRaises(TabBusyError):
            TabLease(self.db, BOOK, TAB).acquire(deadline=clock.now)
        fast.release({})
        self.assertEqual(self.db.ids('sheet_leases'), [])

    @staticmethod
    def _after_next_read(lease, action):
        """Run `action` between the next read of a lease and its write."""
        read = lease._ref.get

        def get():
            snapshot = read()
            lease._ref.get = read
            action()
            return snapshot
        lease._ref.get = get

    def test_two_instances_that_see_a_free_lease_cannot_both_take_it(self):
        self.use_fake_clock()
        first, second = (TabLease(self.db, BOOK, TAB) for _ in range(2))
        first.mark('r1')
        self._after_next_read(second, lambda: first.acquire(deadline=0))

        with self.assertRaises(TabBusyError):
            second.acquire(deadline=0)
        first.check()

    def test_a_mark_that_arrives_during_a_release_is_kept(self):
        self.use_fake_clock()
        other = TabLease(self.db, BOOK, TAB)
        for left_behind in ({}, {'r0': 'abandoned'}):
            with self.subTest(left_behind=left_behind):
                self._lease_doc().set({'pending': left_behind})
                lease = TabLease(self.db, BOOK, TAB)
                lease.mark('r1')
                done = {'r1': lease.acquire(deadline=0)['r1']}
                self._after_next_read(lease, lambda: other.mark('r1'))
                lease.release(done)

                waiting = other.acquire(deadline=0, report_id='r1')
                self.assertEqual(waiting.keys(), {'r1', *left_behind})

    def test_a_document_of_another_team_never_reaches_the_tab(self):
        self.save(1, 254, teamId='t2')
        self._lease_doc().set({'pending': {self.RID: 'forged'}})
        self.export(self.save(2, 118))

        self.assertEqual(self.summary(), [(2, 118, '')])


class TestBackfill(ExportTestCase):

    def _save_event(self, matches=60):
        for match in range(1, matches + 1):
            for team in (254, 118, 1678, 7461, 4198, 1323):
                self.save(match, team)

    def test_a_whole_event_costs_a_constant_number_of_calls(self):
        self._save_event()
        result = self.backfill()

        self.assertEqual((result['syncedCount'], result['failedCount']), (360, 0))
        self.assertEqual(len(set(self.summary())), 360)
        self.assertLessEqual(self.book.count(reads=True), 2)
        self.assertLessEqual(self.book.count(reads=False), 3)

        self.book.calls.clear()
        self.assertEqual(self.backfill()['syncedCount'], 360)
        self.assertEqual(len(self.summary()), 360)
        self.assertLessEqual(len(self.book.calls), 3)

    def test_repairs_the_tab(self):
        self.seed((1, 254, 'stale'), (2, 118, 'trashed'), (1, 254, 'duplicate'), (3, 33, 'keep'))
        self.book.rows(TAB)[3:3] = [['our notes'], ['', '', '', 254, 'Red'], ['x', 'my own', 9, 9]]
        self.save(1, 254, comments='live')
        self.save(2, 118)
        self.trash(f'{EVENT}_qm2_118')
        self.save(4, 971, comments='missing')
        result = self.backfill()

        header, *rows = self.book.rows(TAB)
        self.assertEqual(header, FRC_HEADERS)
        self.assertEqual([r[:5] for r in rows if len(r) < 25],
                         [['our notes'], ['', '', '', 254, 'Red'], ['x', 'my own', 9, 9]])
        self.assertEqual([(r[2], r[3], r[24]) for r in rows if len(r) == 25],
                         [(1, 254, 'live'), (3, 33, 'keep'), (4, 971, 'missing')])
        self.assertEqual((result['syncedCount'], result['failedCount']), (2, 0))

    def test_one_bad_report_does_not_block_the_others(self):
        self.seed((1, 254, 'old'))
        self.save(1, 254, gameData={'died_at_seconds': 'not a number'})
        self.save(2, 118, gameData={'auto_fuel': float('nan')}, comments='x' * 60_000)
        self.save(3, 33, scouterName=None, comments=['a', 'list'])
        result = self.backfill()

        self.assertEqual((result['syncedCount'], result['failedCount']), (2, 1))
        rows = self.book.rows(TAB)[1:]
        self.assertEqual(rows[0][24], 'old')  # kept, not deleted
        self.assertEqual((rows[1][6], len(rows[1][24])), ('', 50_000))
        self.assertEqual(len(rows), 3)

    def test_legacy_schedule_documents_are_ignored(self):
        """Their id equals the Match ID of real rows."""
        self.seed((1, 254, 'real'))
        self.save(1, 254, comments='real')
        self.write(f'{EVENT}_qm1', {'eventId': EVENT, 'teamId': TEAM, 'compLevel': 'qm'})
        self.assertEqual(self.backfill()['syncedCount'], 1)

        self.assertEqual(self.summary(), [(1, 254, 'real')])

    def test_rows_of_documents_with_another_id_format_stay_unique(self):
        self.save(report_id='abc123')
        self.backfill()
        self.backfill()

        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_removes_the_row_of_a_deleted_report_that_still_waits(self):
        self.seed((1, 254, ''), (2, 118, ''))
        self.save(2, 118)
        self.db.collection('sheet_leases').document(f'{BOOK}_{TAB}').set(
            {'pending': {f'{EVENT}_qm1_254': 'waiting'}})
        self.assertEqual(self.backfill()['removedCount'], 1)

        self.assertEqual(self.summary(), [(2, 118, '')])
        self.finish()

    def test_works_before_the_event_document_names_a_team(self):
        """Event docs are created lazily, so the first backfill can come
        earlier. The team then comes from the caller's claim."""
        self.save()
        event = self.db.collection('events').document(EVENT)
        for change in (lambda: event.set({'programType': 'FRC'}), event.delete):
            change()
            self.assertEqual(self.backfill()['syncedCount'], 1)
            self.assertEqual(self.summary(), [(1, 254, '')])

    def test_a_busy_tab_tells_the_admin_to_try_again(self):
        self.use_fake_clock()
        self.db.collection('sheet_leases').document(f'{BOOK}_{TAB}').set(
            {'holder': 'other', 'expiresAt': time.time() + 10_000})
        with self.assertRaises(main.https_fn.HttpsError) as ctx:
            self.backfill()

        self.assertEqual(ctx.exception.code, main.https_fn.FunctionsErrorCode.RESOURCE_EXHAUSTED)

    def test_empty_event_does_not_create_a_tab(self):
        self.assertEqual(self.backfill()['syncedCount'], 0)
        self.assertEqual(self.book.tabs, {})

    def test_quota_failure_tells_the_admin_to_try_again(self):
        self.use_fake_clock()
        self.save()
        self.book.before['get'] = Mock(side_effect=http_error(429))
        with self.assertRaises(main.https_fn.HttpsError) as ctx:
            self.backfill()

        self.assertEqual(ctx.exception.code, main.https_fn.FunctionsErrorCode.RESOURCE_EXHAUSTED)

    def test_unshared_sheet_names_the_service_account(self):
        self.save()
        self.book.before['get'] = Mock(side_effect=http_error(403))
        with self.assertRaises(main.https_fn.HttpsError) as ctx:
            self.backfill()

        self.assertEqual(
            ctx.exception.code, main.https_fn.FunctionsErrorCode.FAILED_PRECONDITION)
        self.assertIn('bot@x.iam', ctx.exception.message)


if __name__ == '__main__':
    unittest.main()
