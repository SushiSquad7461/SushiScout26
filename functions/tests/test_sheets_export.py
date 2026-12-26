"""Behavior of the Firestore -> Sheets export, against an in-memory Firestore and
spreadsheet. Each test runs the real trigger or callable and then looks at the
rows that are left in the sheet."""

import json
import ssl
import threading
import time
import unittest
from datetime import datetime
from unittest.mock import Mock, patch

from google.api_core.exceptions import Aborted, RetryError, ServiceUnavailable
from googleapiclient.errors import HttpError

with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

from services.sheet_lease import LEASE_SECONDS, LeaseLostError, TabBusyError, TabLease
from services import games
from services.sheets_service import SheetsService
from tests.fakes import (
    FakeDocument, FakeFirestore, FakeSheetsApi, FakeSpreadsheet, http_error)
from tests.test_games import with_starter

FRC, FTC = (games.bundled().games[i] for i in ('frc-2026', 'ftc-2026'))
FRC_HEADERS, FTC_HEADERS = FRC.headers, FTC.headers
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

    def backfill(self, event_id=EVENT):
        req = Mock(data={'eventId': event_id})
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
            svc.transform_match_report(self.report(m, t, comments=c), FRC)
            for m, t, c in reports])

    def summary(self, book=None):
        """(match #, team #, comment) of each row below the header."""
        header, *rows = (book or self.book).rows(TAB)
        self.assertEqual(header, FRC_HEADERS)
        return [(r[2], r[3], r[24]) for r in rows]


class TestExportBasics(ExportTestCase):

    def test_first_report_creates_the_tab_with_its_row(self):
        self.export(self.save(comments='hi'))

        self.assertEqual(self.summary(), [(1, 254, 'hi')])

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

    def test_the_first_row_does_not_get_the_look_of_the_header(self):
        """The fake refuses to insert a row under the header."""
        self.seed((1, 254, ''))
        self.new_service().sync_rows(BOOK, TAB, FRC, {
            f'{EVENT}_qm1_254': [],
            f'{EVENT}_qm2_118': [self.new_service().transform_match_report(self.report(2, 118), FRC)]})
        self.assertEqual(self.summary(), [(2, 118, '')])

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

    def test_event_program_type_decides_the_columns(self):
        self.db.collection('events').document(EVENT).set(
            {'teamId': TEAM, 'programType': 'FTC'})
        report = self.report(gameData={'hive_tips_auto': 7})
        del report['programType']
        self.export(self.write(f'{EVENT}_qm1_254', report))

        header, row = self.book.rows(TAB)
        self.assertEqual(header, FTC_HEADERS)
        self.assertEqual(row[header.index('Auto Hive Tips')], 7)

    def test_a_new_game_needs_no_new_code(self):
        self.db.collection('config').document('games').set({'json': json.dumps(with_starter())})
        self.db.collection('events').document(EVENT).set(
            {'teamId': TEAM, 'programType': 'FRC', 'gameId': 'frc-2099'})
        self.export(self.save(gameId='frc-2099', gameData={'auto_scored': 7, 'endgame_result': 2}))

        header, row = self.book.rows(TAB)
        row = dict(zip(header, row))
        self.assertEqual([row[h] for h in ('Team #', 'Auto Scored', 'Endgame', 'Leave')],
                         [254, 7, 'Climb', 'No'])
        self.assertIn(f'{TAB} Stats', self.book.tabs)

    def test_each_team_exports_to_its_own_spreadsheet(self):
        """Both teams scout the same competition, so both tabs have one name."""
        other = self.sheets.books['book2'] = FakeSpreadsheet()
        self.db.collection('events').document('t2_evt').set({'teamId': 't2', 'programType': 'FRC'})
        self.db.collection('teamSettings').document('t2').set({'googleSheetId': 'book2'})
        theirs = self.report(comments='theirs', eventId='t2_evt', teamId='t2', matchId='t2_evt_qm1')
        self.export(self.save(comments='ours'))
        self.export(self.write('t2_evt_qm1_254', theirs))
        self.assertEqual(self.summary(), [(1, 254, 'ours')])
        self.assertEqual(self.summary(other), [(1, 254, 'theirs')])

        self.export(self.trash('t2_evt_qm1_254'))
        self.assertEqual(self.summary(), [(1, 254, 'ours')])
        self.assertEqual(self.summary(other), [])

    def test_a_report_without_a_team_belongs_to_the_team_of_its_event(self):
        report = self.report()
        del report['teamId']
        self.export(self.write(f'{EVENT}_qm1_254', report))
        self.assertEqual(self.summary(), [(1, 254, '')])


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

        with self.assertRaises(HttpError):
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

    def test_a_number_format_does_not_hide_a_row(self):
        """A person can format the team column, so that 1678 shows as 1,678."""
        self.seed((1, 1678, 'old'))
        self.export(self.save(1, 1678, comments='new'))

        self.assertEqual(self.summary(), [(1, 1678, 'new')])

    def test_a_tab_from_before_the_current_layout(self):
        """The first styling adds the "(/5)" labels, but it must not put new
        labels over columns that hold something else."""
        unlabelled = [h.replace(' (/5)', '') for h in FRC_HEADERS]
        other = ['Timestamp', 'Match ID', 'Match #', 'Team #', 'Notes']
        old_row = self.new_service().transform_match_report(self.report(1, 254), FRC)
        for before, after in ((unlabelled, FRC_HEADERS), (other, other)):
            with self.subTest(before=before[4:7]):
                self.instance = threading.local()
                self.book.add_tab(TAB, [before, old_row], styled=False, columns=len(before) - 1)
                self.export(self.save(2, 118))

                header, *rows = self.book.rows(TAB)
                self.assertEqual(header, after)
                self.assertEqual([r[1:4] for r in rows], [
                    [f'{EVENT}_qm1', 1, 254], [f'{EVENT}_qm2', 2, 118]])
                # The rows of the current layout did not fit in the old grid.
                self.assertEqual(self.book.tabs[TAB]['columns'], len(FRC_HEADERS))

    NEW = ('Trench Traverse', 'Defense Cause', 'Died At')

    def _old_tab(self, *own_headers):
        """A styled tab from before the NEW columns, with one report. A person
        added `own_headers` after our columns, and wrote in them."""
        self.instance = threading.local()  # a deploy starts new instances
        row = self.new_service().transform_match_report(self.report(1, 254, comments='fast'), FRC)
        kept = [i for i, h in enumerate(FRC_HEADERS) if h not in self.NEW]
        header = [FRC_HEADERS[i] for i in kept]
        self.book.add_tab(TAB, [[*header, *own_headers], [*(row[i] for i in kept), *map(str.lower, own_headers)]],
                          columns=len(kept) + len(own_headers))
        return header

    def test_a_tab_from_before_a_new_column_gets_that_column(self):
        """New rows once used the new layout under the old headers: "Robot
        Broke" stood under "Comments"."""
        # A team can have its own column with the name of our new one.
        for own in ((), ('Our Pick', 'Rank'), ('Our Pick', 'Trench Traverse')):
            with self.subTest(own=own):
                self._old_tab(*own)
                self.book.calls.clear()
                self.export(self.save(2, 118, comments='slow', gameData={
                    'auto_fuel': 7, 'defense_cause': 'broke', 'died_at_seconds': 65}))
                self.assertLessEqual(self.book.count(reads=True), 2)

                header, old, new = self.book.rows(TAB)
                self.assertEqual(header, [*FRC_HEADERS, *own])
                self.assertEqual(old[len(FRC_HEADERS):], [h.lower() for h in own])
                n = len(FRC_HEADERS)
                old, new = dict(zip(header[:n], old)), dict(zip(header[:n], new))
                self.assertEqual([old[h] for h in ('Team #', 'Auto Fuel', 'Comments', *self.NEW)],
                                 [254, 1, 'fast', '', '', ''])
                self.assertEqual([new[h] for h in ('Team #', 'Auto Fuel', 'Comments', *self.NEW)],
                                 [118, 7, 'slow', 'No', 'Robot Broke', '1:05'])

    def test_headers_that_a_person_changed_stay(self):
        """A renamed column still holds our data, so nothing is missing."""
        renamed = [*FRC_HEADERS[:-1], 'Notes']
        middle = ['Fuel' if h == 'Auto Fuel' else h for h in FRC_HEADERS]
        moved = [*FRC_HEADERS[:4], FRC_HEADERS[5], FRC_HEADERS[4], *FRC_HEADERS[6:]]
        for header in (renamed, middle, moved, [*FRC_HEADERS, 'Our Pick']):
            with self.subTest(header=header):
                self.instance = threading.local()
                self.book.add_tab(TAB, [header], columns=len(header))
                self.export(self.save(2, 118))
                self.assertEqual(self.book.rows(TAB)[0], header)

    def test_a_cleared_last_header_comes_back_over_its_own_data(self):
        self.seed((1, 254, 'fast'))
        self.book.rows(TAB)[0][-1] = ''
        self.export(self.save(2, 118, comments='slow'))

        self.assertEqual(self.book.rows(TAB)[0], FRC_HEADERS)
        self.assertEqual(self.summary(), [(1, 254, 'fast'), (2, 118, 'slow')])

    def test_a_protected_header_row_does_not_stop_the_export(self):
        """Google refuses the whole batch with a 400. A row under old headers is
        better than no row, and a backfill can repair it later."""
        header = self._old_tab()
        self.book.tabs[TAB]['header_is_protected'] = True
        self.export(self.save(2, 118))

        self.assertEqual(self.book.rows(TAB)[0], header)
        self.assertEqual([row[3] for row in self.book.rows(TAB)[1:]], [254, 118])

    def test_new_columns_need_the_lease(self):
        header = self._old_tab()
        with self.assertRaises(LeaseLostError):
            self.new_service().sync_rows(BOOK, TAB, FRC, {'x_1': [['row']]},
                                         Mock(side_effect=LeaseLostError('gone')))
        self.assertEqual(self.book.rows(TAB)[0], header)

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
        # Once per event: create the tab, color it, add the stats tab and its charts.
        self.assertLessEqual(self.book.count(reads=False), 4 + 2)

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
        """It looked up its row numbers, and then another instance deleted a row.
        With the old numbers it would overwrite, delete, or repeat another one."""
        clock = self.use_fake_clock()

        def stall():
            clock.now += 200
            other = self.trash(self.RID)
            t = threading.Thread(target=self.export, args=(other,))
            t.start()
            t.join(timeout=20)

        for name, change, expected in (
                ('update', lambda: self.save(2, 254, comments='b2'),
                 [(2, 254, 'b2'), (3, 254, 'c'), (4, 254, 'd')]),
                ('delete', lambda: self.trash(f'{EVENT}_qm2_254'),
                 [(3, 254, 'c'), (4, 254, 'd')]),
                ('append', lambda: self.save(5, 254, comments='e'),
                 [(2, 254, 'b'), (3, 254, 'c'), (4, 254, 'd'), (5, 254, 'e')])):
            with self.subTest(name):
                self.instance = threading.local()
                self.seed(*((match, 254, c) for match, c in enumerate('abcd', start=1)))
                for match, comment in enumerate('abcd', start=1):
                    self.save(match, 254, comments=comment)
                event = change()
                self.once(self.book.after, 'values.get', stall)
                self.export(event)
                self.finish()
                self.assertEqual(self.summary(), expected)

    def test_gives_up_in_time_and_keeps_the_mark(self):
        clock = self.use_fake_clock()
        self._hold(10_000)
        started = clock.now
        with self.assertRaises(TabBusyError):
            self.export(self.save(1, 254))
        self.assertLess(clock.now - started, 540)
        self.assertIn(self.RID, self._lease_doc().get().to_dict()['pending'])

        self._lease_doc().set({'holder': None}, merge=True)
        self.export(self.save(2, 118))
        self.assertEqual(sorted(self.summary()), [(1, 254, ''), (2, 118, '')])

    def test_an_outage_delays_a_report_but_does_not_lose_it(self):
        clock = self.use_fake_clock()
        started = clock.now
        self.seed()
        self.book.before['values.get'] = Mock(side_effect=http_error(503))
        with self.assertRaises(HttpError):
            self.export(self.save(1, 254))
        # The function stops after 540 s, and then it cannot release the lease.
        self.assertLess(clock.now - started, 540)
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
            with self.assertRaises(HttpError):
                self.export(self.save(9, 9))
        self.finish()

    def test_a_failed_settings_read_is_not_taken_for_no_sheet(self):
        with patch.object(main, '_get_team_sheet_id',
                          side_effect=[ServiceUnavailable('blip'), BOOK, BOOK]):
            self.export(self.save())

        self.assertEqual(self.summary(), [(1, 254, '')])

    def test_an_export_that_waits_does_not_delete_the_rows_of_a_deleted_team(self):
        """delete_team disconnects the sheet and then deletes the reports. An
        export that read the sheet id before that finds no report."""
        self.export(self.save(1, 254))
        event = self.save(1, 254, comments='edited')
        load = main._load_reports

        def delete_team_first(ids):
            self.db.collection('teamSettings').document(TEAM).delete()
            self.db.collection('matches').document(f'{EVENT}_qm1_254').delete()
            return load(ids)
        with patch.object(main, '_load_reports', delete_team_first):
            self.export(event)
        self.assertEqual(self.summary(), [(1, 254, '')])

        # The same for a backfill, also for the reports that wait for it.
        self.db.collection('teamSettings').document(TEAM).set({'googleSheetId': BOOK})
        self._lease_doc().set({'pending': {f'{EVENT}_qm1_254': 'waits'}})
        with patch.object(main, '_load_reports', delete_team_first):
            self.backfill()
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

    def test_a_long_export_keeps_its_lease(self):
        clock = self.use_fake_clock()
        lease = TabLease(self.db, BOOK, TAB)
        lease.acquire(deadline=clock.now)
        for _ in range(5):
            clock.now += LEASE_SECONDS - 20
            lease.check()
            with self.assertRaises(TabBusyError):
                TabLease(self.db, BOOK, TAB).acquire(deadline=clock.now)

    def test_a_renewal_that_never_succeeds_is_an_error(self):
        """Without it, this instance would go on after its lease expired."""
        clock = self.use_fake_clock()
        lease = TabLease(self.db, BOOK, TAB)
        lease.acquire(deadline=clock.now)
        clock.now += LEASE_SECONDS - 20
        with patch.object(TabLease, '_swap', return_value=False):
            with self.assertRaises(Aborted):
                lease.check()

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

    def test_a_whole_event_costs_a_few_calls(self):
        """540 reports, so that one write call cannot hold them all."""
        def reports(comment):
            return {(match, team, comment) for match in range(1, 91)
                    for team in (254, 118, 1678, 7461, 4198, 1323)}

        for comment, reads, writes in (
                ('first', 2, 6),     # makes and colors the tab, two appends, adds its stats and charts
                ('edited', 1, 2)):   # two updates
            with self.subTest(comment=comment):
                for match, team, _ in reports(comment):
                    self.save(match, team, comments=comment)
                self.book.calls.clear()
                result = self.backfill()

                self.assertEqual((result['syncedCount'], result['failedCount']), (540, 0))
                self.assertEqual(len(self.summary()), 540)
                self.assertEqual(set(self.summary()), reports(comment))
                self.assertLessEqual(self.book.count(reads=True), reads)
                self.assertLessEqual(self.book.count(reads=False), writes)

    def test_a_document_of_another_team_is_not_exported(self):
        """The rules stop such a document, but an old one can exist."""
        self.save(1, 254, comments='ours')
        self.save(2, 118, comments='theirs', teamId='t2')
        self.assertEqual(self.backfill()['syncedCount'], 1)
        self.assertEqual(self.summary(), [(1, 254, 'ours')])

    def test_an_event_id_without_a_team_prefix(self):
        """Only the event document says which team owns it."""
        self.db.collection('events').document(TAB).set({'teamId': TEAM, 'programType': 'FRC'})
        self.write('evt_qm5_33', self.report(5, 33, eventId=TAB, matchId='evt_qm5'))
        self.assertEqual(self.backfill(TAB)['syncedCount'], 1)
        self.assertEqual(self.summary(), [(5, 33, '')])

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
        self.assertEqual((rows[2][5], rows[2][24]), ('', "['a', 'list']"))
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

    def test_only_a_sheet_we_cannot_open_names_the_service_account(self):
        self.save()
        for status, code, names_account in (
                (403, 'FAILED_PRECONDITION', True), (404, 'FAILED_PRECONDITION', True),
                (400, 'INTERNAL', False)):
            with self.subTest(status=status):
                self.book.before['get'] = Mock(side_effect=http_error(status))
                with self.assertRaises(main.https_fn.HttpsError) as ctx:
                    self.backfill()
                self.assertEqual(ctx.exception.code, main.https_fn.FunctionsErrorCode[code])
                self.assertEqual('bot@x.iam' in ctx.exception.message, names_account)


if __name__ == '__main__':
    unittest.main()
