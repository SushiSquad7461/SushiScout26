"""Tests for main.py: lookups, trigger routing, the sheet callables' refusals, and
the retry rules. The membership callables are in test_membership_callables.py,
and what the export writes is in test_sheets_export.py."""

import copy
import json
import ssl
import unittest
from unittest.mock import Mock, patch

from google.api_core.exceptions import Aborted, InvalidArgument
from google.auth.exceptions import RefreshError, TransportError
from google.cloud.firestore import Increment

from tests.fakes import FakeFirestore, http_error, transactional

# Patch initialize_app before importing main, since it runs at import time
# and would otherwise try to contact real Firebase services.
with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

from services.games import GameError  # noqa: E402
from services.sheets_service import SheetsCredentialsError  # noqa: E402
from tests.test_games import with_starter  # noqa: E402


class TestIsTeamMember(unittest.TestCase):
    """Membership comes from the token's `teams` custom claim."""

    def test_none_token_returns_false(self):
        self.assertFalse(main._is_team_member(None, 'team1'))

    def test_empty_team_returns_false(self):
        self.assertFalse(main._is_team_member({'teams': {'team1': 'admin'}}, ''))

    def test_true_when_team_in_claim(self):
        self.assertTrue(main._is_team_member({'teams': {'team1': 'admin'}}, 'team1'))

    def test_false_when_team_not_in_claim(self):
        self.assertFalse(main._is_team_member({'teams': {'team2': 'member'}}, 'team1'))

    def test_false_when_no_teams_claim(self):
        self.assertFalse(main._is_team_member({'email': 'a@b.c'}, 'team1'))


class TestLookups(unittest.TestCase):
    """What the export knows about an event and its team."""

    def setUp(self):
        self.db = FakeFirestore({
            'events/ftc': {'programType': 'FTC', 'teamId': 't1'},
            'events/bare': {},
            'events/new': {'programType': 'FRC', 'gameId': 'frc-2099'},
            'teamSettings/t1': {'googleSheetId': 'sheet-abc', 'defaultEventCode': 'waore'},
            'teamSettings/t2': {'defaultEventCode': 'waore'},
        })
        patcher = patch('main.get_db', return_value=self.db)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_the_event_decides_the_program_type(self):
        """A match that was written without a programType must not lock an FTC
        event's tab to FRC columns."""
        for event, report, expected in (
                ('ftc', {'programType': 'FRC'}, 'FTC'), ('ftc', None, 'FTC'),
                ('bare', {'programType': 'FTC'}, 'FTC'), ('none', {'programType': 'FTC'}, 'FTC'),
                ('none', {}, 'FRC'), ('none', None, 'FRC')):
            with self.subTest(event=event, report=report):
                self.assertEqual(main._resolve_game(event, report).program, expected)

    def test_the_event_decides_the_game(self):
        """All rows of a tab need one layout. An event from before the game files
        keeps the layout of its season."""
        self.db.docs['config/games'] = {'json': json.dumps(with_starter())}
        for event, report, expected in (
                ('new', {'gameId': 'frc-2026'}, 'frc-2099'), ('ftc', {'gameId': 'frc-2099'}, 'ftc-2026'),
                ('none', {'gameId': 'frc-2099'}, 'frc-2099'), ('none', {}, 'frc-2026')):
            with self.subTest(event=event, report=report):
                self.assertEqual(main._resolve_game(event, report).id, expected)

    def test_a_game_that_is_not_published_is_an_error(self):
        """Not the columns of another game: the numbers would look right."""
        with self.assertRaises(GameError):
            main._resolve_game('new')

    def test_a_published_text_that_is_broken_does_not_stop_the_export(self):
        for text in ('{', None, '{"format": 99}'):
            self.db.docs['config/games'] = {'json': text}
            with patch.object(main.logger, 'error') as log, patch('main.monitoring.report'):
                self.assertEqual(main._resolve_game('ftc').id, 'ftc-2026')
            log.assert_called_once()

    def test_the_report_names_its_team_and_the_event_is_the_fallback(self):
        for event, report, expected in (
                ('ftc', {'teamId': 't9'}, 't9'), ('ftc', {}, 't1'), ('ftc', None, 't1'),
                ('bare', {}, ''), ('none', {}, '')):
            with self.subTest(event=event, report=report):
                self.assertEqual(main._resolve_team_id(event, report), expected)

    def test_a_team_without_a_sheet_has_an_empty_id(self):
        for team, expected in (('t1', 'sheet-abc'), ('t2', ''), ('t3', ''), ('', '')):
            with self.subTest(team=team):
                self.assertEqual(main._get_team_sheet_id(team), expected)


@patch.object(main, 'sync_report_to_sheets')
class TestOnMatchWrittenRouting(unittest.TestCase):
    """The trigger only decides whether an event can matter to the sheet. The
    export itself then looks at the current document (test_sheets_export.py)."""

    def _run(self, before, after):
        evt = Mock(params={'reportId': 'rep1'})
        evt.data.before = Mock(to_dict=lambda: before) if before is not None else None
        evt.data.after = Mock(to_dict=lambda: after) if after is not None else None
        main.on_match_written.__wrapped__(evt)

    def test_create_edit_trash_and_restore_export_the_new_data(self, mock_sync):
        live = {'eventId': 'e1', 'teamId': 't1', 'isDeleted': False}
        trashed = {**live, 'isDeleted': True}
        for before, after in ((None, live), (live, live), (live, trashed), (trashed, live)):
            with self.subTest(before=before, after=after):
                mock_sync.reset_mock()
                self._run(before, after)
                mock_sync.assert_called_once_with('e1', 'rep1', after)

    def test_hard_delete_exports_with_the_old_data(self, mock_sync):
        """The old data is the only way left to resolve team -> spreadsheet."""
        before = {'eventId': 'e1', 'teamId': 't1', 'isDeleted': False}
        self._run(before, None)
        mock_sync.assert_called_once_with('e1', 'rep1', before)

    def test_events_that_cannot_matter_are_skipped(self, mock_sync):
        trashed = {'eventId': 'e1', 'scouterName': 'sam', 'isDeleted': True}
        for name, before, after in (
                ('an edit in the trash', trashed, {**trashed, 'comments': 'edited'}),
                ('created in the trash', None, trashed),
                # The TBA sync once wrote its schedule to /matches.
                ('a schedule entry', None, {'eventId': 'e1', 'compLevel': 'qm', 'matchNumber': 1}),
                ('no event', None, {'scouterName': 'sam'})):
            with self.subTest(name):
                self._run(before, after)
                mock_sync.assert_not_called()

    def test_real_report_with_complevel_still_syncs(self, mock_sync):
        # A genuine scouting report has scouterName set; compLevel alone
        # shouldn't disqualify it.
        self._run(None, {'eventId': 'e1', 'compLevel': 'qm', 'scouterName': 'Alice'})
        mock_sync.assert_called_once()


class TestEventTabName(unittest.TestCase):
    """The workbook is already team-scoped, so tabs use the bare event code."""

    def test_strips_team_prefix(self):
        self.assertEqual(main._event_tab_name('t1_2026waore', 't1'), '2026waore')

    def test_leaves_uncomposite_id_alone(self):
        self.assertEqual(main._event_tab_name('2026waore', 't1'), '2026waore')

    def test_leaves_id_alone_when_team_unknown(self):
        self.assertEqual(main._event_tab_name('t1_2026waore', ''), 't1_2026waore')

    def test_only_strips_first_occurrence(self):
        self.assertEqual(main._event_tab_name('t1_t1_evt', 't1'), 't1_evt')


class TestBackfillRefusals(unittest.TestCase):
    """Who may run a backfill. What it writes is in test_sheets_export.py."""

    def _refused(self, code, docs, data=None, teams=None):
        req = Mock(data={'eventId': 't1_evt'} if data is None else data)
        req.auth.token = {'teams': teams or {'t1': 'member'}}
        with patch('main.get_db', return_value=FakeFirestore(docs)), \
                patch('services.sheets_service.get_sheets_service') as sheets, \
                self.assertRaises(main.https_fn.HttpsError) as ctx:
            main.backfill_event_to_sheets.__wrapped__.__wrapped__(req)
        self.assertEqual(ctx.exception.code, main.https_fn.FunctionsErrorCode[code])
        sheets.assert_not_called()

    def test_only_a_member_of_the_team_that_owns_the_event(self):
        """Event docs are created lazily, so the team can come from the event
        id. That must only ever be one of the caller's own teams."""
        sheets = {'teamSettings/t1': {'googleSheetId': 's1'},
                  'teamSettings/t2': {'googleSheetId': 's2'}}
        for name, docs, event, teams in (
                ('event of another team', {'events/t1_evt': {'teamId': 't1'}}, 't1_evt', {'t2': 'admin'}),
                ('event without a team', {'events/t1_evt': {}}, 't1_evt', {'t2': 'admin'}),
                ('no event document', {}, 't1_evt', {'t2': 'admin'}),
                ('a team id that only starts the same', {}, 't10_evt', {'t1': 'admin'}),
                ('the event document outranks the id', {'events/t1_evt': {'teamId': 't2'}}, 't1_evt',
                 {'t1': 'admin'})):
            with self.subTest(name):
                self._refused('PERMISSION_DENIED', {**sheets, **docs}, {'eventId': event}, teams)

    def test_a_team_without_a_sheet_is_told_so(self):
        for docs in ({}, {'events/t1_evt': {'teamId': 't1'}}):
            with self.subTest(docs=docs):
                self._refused('FAILED_PRECONDITION', docs)

    def test_the_event_id_is_required(self):
        self._refused('INVALID_ARGUMENT', {}, data={})


class TestExtractSheetId(unittest.TestCase):
    """People paste the URL, not the id."""

    def test_extracts_from_full_url(self):
        url = 'https://docs.google.com/spreadsheets/d/1AbC-dEf_123/edit#gid=0'
        self.assertEqual(main._extract_sheet_id(url), '1AbC-dEf_123')

    def test_extracts_from_url_without_fragment(self):
        url = 'https://docs.google.com/spreadsheets/d/1AbC-dEf_123'
        self.assertEqual(main._extract_sheet_id(url), '1AbC-dEf_123')

    def test_extracts_from_the_url_of_a_second_google_account(self):
        url = 'https://docs.google.com/spreadsheets/u/1/d/1AbC-dEf_123/edit'
        self.assertEqual(main._extract_sheet_id(url), '1AbC-dEf_123')

    def test_a_publish_to_web_link_does_not_name_the_sheet(self):
        """Its id is another one, and "e" is not an id at all."""
        for account in ('', 'u/1/'):
            url = f'https://docs.google.com/spreadsheets/{account}d/e/2PACX-1vT/pubhtml'
            self.assertEqual(main._extract_sheet_id(url), '')

    def test_passes_through_bare_id(self):
        self.assertEqual(main._extract_sheet_id('1AbC-dEf_123'), '1AbC-dEf_123')

    def test_strips_surrounding_whitespace(self):
        self.assertEqual(main._extract_sheet_id('  1AbC-dEf_123  '), '1AbC-dEf_123')

    def test_returns_empty_for_garbage(self):
        self.assertEqual(main._extract_sheet_id('not a sheet!'), '')

    def test_returns_empty_for_empty_input(self):
        self.assertEqual(main._extract_sheet_id(''), '')


class TestSetTeamSheet(unittest.TestCase):
    """TestEveryCallable covers who may call it."""
    SHEET = '1AbC-dEf_123'

    def setUp(self):
        self.db = FakeFirestore({
            'teams/t1': {'ownerId': 'u1', 'inviteCode': 'CODE1234'},
            'teams/t1/members/u1': {'role': 'admin'},
            'teamSettings/t1': {'defaultEventCode': 'waore'},
        })
        self.before = copy.deepcopy(self.db.docs)
        self.service = Mock(service_account_email='scout@proj.iam.gserviceaccount.com')
        self.probe = self.service.verify_write_access
        self.probe.return_value = True
        self.waits = []
        for target, value in (
                ('main.get_db', Mock(return_value=self.db)),
                ('main.firestore.transactional', transactional),
                ('services.sheets_service.get_sheets_service', Mock(return_value=self.service)),
                ('main.time.sleep', self.waits.append),
                ('main.monitoring.report', Mock())):
            patcher = patch(target, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def _call(self, sheet=SHEET):
        req = Mock(data={'teamId': 't1', 'sheetId': sheet}, auth=Mock(uid='u1'))
        req.auth.token = {'teams': {'t1': 'admin'}}
        return main.set_team_sheet.__wrapped__.__wrapped__(req)

    def _refused(self, code, **kwargs):
        """Returns the message, which the app shows as it is."""
        with self.assertRaises(main.https_fn.HttpsError) as ctx:
            self._call(**kwargs)
        self.assertEqual(ctx.exception.code, main.https_fn.FunctionsErrorCode[code])
        self.assertEqual(self.db.docs, self.before)
        return ctx.exception.message

    def test_a_valid_sheet_is_stored_next_to_the_other_settings(self):
        result = self._call(f'https://docs.google.com/spreadsheets/d/{self.SHEET}/edit')

        self.assertEqual(result, {'success': True, 'googleSheetId': self.SHEET})
        self.probe.assert_called_once_with(self.SHEET)
        settings = self.db.docs['teamSettings/t1']
        self.assertEqual(settings['googleSheetId'], self.SHEET)
        self.assertEqual(settings['defaultEventCode'], 'waore')

    def test_text_that_is_not_a_sheet_is_rejected(self):
        for sheet in ('not a sheet!', '', None):
            with self.subTest(sheet=sheet):
                self._refused('INVALID_ARGUMENT', sheet=sheet)
        self.probe.assert_not_called()

    def test_an_unshared_sheet_names_the_service_account(self):
        self.probe.return_value = False
        self.assertIn(self.service.service_account_email, self._refused('FAILED_PRECONDITION'))

    def test_the_sheet_of_another_team_is_rejected(self):
        """Every team shares one service account, so the write probe alone
        cannot tell whose sheet it is. Without this check, any team admin who
        knew another team's sheet id could export rows into it."""
        self.db.docs['teamSettings/t2'] = {'googleSheetId': self.SHEET}
        self.before = copy.deepcopy(self.db.docs)
        self.assertNotIn('t2', self._refused('ALREADY_EXISTS'))

    def test_two_teams_cannot_connect_one_sheet_at_the_same_moment(self):
        """The other team commits between our check and our write."""
        ours = self.db.transaction()
        real_set = ours.set

        def set_after_the_other_team(*args, **kwargs):
            self.db.docs['teamSettings/t2'] = {'googleSheetId': self.SHEET}
            real_set(*args, **kwargs)
        ours.set = set_after_the_other_team
        self.db.transaction = lambda **_: ours
        self.before['teamSettings/t2'] = {'googleSheetId': self.SHEET}
        self._refused('ALREADY_EXISTS')

    def test_people_who_join_do_not_stop_the_connection(self):
        """Each join changes the team document. A whole team joins at the same
        time, so a join lands in each attempt."""
        ours = self.db.transaction()
        real_set = ours.set

        def set_after_a_join(*args, **kwargs):
            self.db.collection('teams').document('t1').update({'memberCount': Increment(1)})
            real_set(*args, **kwargs)
        ours.set = set_after_a_join
        self.db.transaction = lambda **_: ours
        self.assertTrue(self._call()['success'])
        self.assertEqual(self.db.docs['teamSettings/t1']['googleSheetId'], self.SHEET)
        self.assertEqual(self.waits, [])

    def _claim_with_contention(self, times):
        """Firestore stops the first `times` transactions, by turns at a read and
        at the commit. The client library reports those in two ways."""
        real, errors = self.db.transaction, []

        def transaction(**kwargs):
            ours = real(**kwargs)
            if len(errors) < times:
                errors.append(Aborted('contention'))
                if len(errors) % 2:
                    ours.set = Mock(side_effect=errors[-1])
                else:
                    ours.commit = Mock(return_value=False)
            return ours
        self.db.transaction = transaction
        return self._call()

    def test_two_connections_at_the_same_moment_do_not_stop_each_other(self):
        """Both lock the settings, and Firestore stops both. Without a random
        wait they start again together, until no attempt is left."""
        with patch('main.random.random', Mock(side_effect=[.1, .2, .3, .4])):
            self.assertTrue(self._claim_with_contention(times=4)['success'])
        self.assertEqual(len(set(self.waits)), 4)
        self.assertLess(sum(self.waits), 5)

    def test_a_transaction_that_expired_starts_again(self):
        """The client library rolls back after an abort. If Firestore refuses
        that, this error hides the abort."""
        real, expired = self.db.transaction, [InvalidArgument('no longer valid')]

        def transaction(**kwargs):
            ours = real(**kwargs)
            if expired:
                ours.commit = Mock(side_effect=expired.pop())
            return ours
        self.db.transaction = transaction
        self.assertTrue(self._call()['success'])
        self.assertEqual(len(self.waits), 1)

    def test_contention_that_does_not_end_tells_the_admin_to_retry(self):
        with self.assertRaises(main.https_fn.HttpsError) as ctx:
            self._claim_with_contention(times=99)
        self.assertEqual(ctx.exception.code, main.https_fn.FunctionsErrorCode.UNAVAILABLE)
        self.assertIn('try again', ctx.exception.message)
        self.assertLess(sum(self.waits), 10)
        self.assertEqual(self.db.docs, self.before)

    def test_a_team_that_is_being_deleted_cannot_connect_a_sheet(self):
        """delete_team disconnects the sheet first, so that its rows stay. A
        sheet that comes back would lose the row of each deleted report. After
        the delete, no other team could use that sheet."""
        for team in ({'ownerId': 'u1', 'inviteCode': ''}, None):
            with self.subTest(team=team):
                if team:
                    self.db.docs['teams/t1'] = team
                else:
                    self.db.docs.pop('teams/t1')
                self.before = copy.deepcopy(self.db.docs)
                self.assertIn('deleted', self._refused('FAILED_PRECONDITION'))

    def test_a_team_can_connect_its_own_sheet_again(self):
        self._call()
        self.assertTrue(self._call()['success'])

    def test_failed_transaction_tells_the_admin_to_retry(self):
        """An unhandled exception reaches the app as the bare word "INTERNAL".
        Firestore raises Aborted when contention stops the read, and ValueError
        when it runs out of commit attempts."""
        for error in (Aborted('contention'), ValueError('5 attempts')):
            with self.subTest(error=error), \
                    patch.object(main, '_claim_sheet_for_team', side_effect=error):
                self.assertIn('try again', self._refused('UNAVAILABLE'))

    def test_an_error_that_is_not_about_sharing_says_so(self):
        """A quota error used to tell the admin to share the sheet again."""
        for error, expected in (
            (http_error(429), 'UNAVAILABLE'),
            (http_error(503), 'UNAVAILABLE'),
            (TransportError('connection reset'), 'UNAVAILABLE'),
            (http_error(400, 'not supported for this document'), 'INVALID_ARGUMENT'),
            (SheetsCredentialsError('bad key'), 'INTERNAL'),
        ):
            with self.subTest(error=error):
                self.waits.clear()
                self.probe.side_effect = error
                self.assertNotIn('Share it as Editor', self._refused(expected))
                # The callable stops after 60 s, and an admin waits for it.
                self.assertLess(sum(self.waits), 20)
        # Google's refusals are normal. Only the bad key is a fault of ours.
        reported, = [call.args[0] for call in main.monitoring.report.call_args_list]
        self.assertEqual(reported.code, main.https_fn.FunctionsErrorCode.INTERNAL)

    def test_an_unexpected_failure_reaches_sentry(self):
        self.probe.side_effect = failure = AttributeError('a bug in the check')
        self._refused('INVALID_ARGUMENT')
        main.monitoring.report.assert_called_once_with(failure)

    def test_a_short_quota_error_is_retried(self):
        self.probe.side_effect = [http_error(429), True]
        self.assertTrue(self._call()['success'])


class TestSheetsFunctionLimits(unittest.TestCase):

    def test_every_function_with_the_sheets_client_has_its_limits(self):
        """The client needs more than 256 MiB, and its one connection is not
        thread-safe. A new function that binds the secret must set both."""
        endpoints = [f.__firebase_endpoint__ for f in vars(main).values()
                     if hasattr(f, '__firebase_endpoint__')]
        with_client = [e for e in endpoints if any(
            secret['key'] == 'GOOGLE_SHEETS_CREDENTIALS'
            for secret in e.secretEnvironmentVariables or [])]

        self.assertEqual(
            sorted(e.entryPoint for e in with_client),
            ['backfill_event_to_sheets', 'on_match_written', 'set_team_sheet'])
        for endpoint in with_client:
            with self.subTest(function=endpoint.entryPoint):
                self.assertEqual(endpoint.concurrency, 1)
                self.assertEqual(endpoint.availableMemoryMb, 512)

    def test_the_trigger_listens_to_the_reports(self):
        # The path is only text, and a wrong one exports nothing.
        trigger = main.on_match_written.__firebase_endpoint__.eventTrigger
        self.assertEqual(trigger['eventFilterPathPatterns'], {'document': 'matches/{reportId}'})

    def test_functions_outlast_their_own_budget(self):
        for fn, budget in ((main.on_match_written, main._TRIGGER_BUDGET_SECONDS),
                           (main.backfill_event_to_sheets, main._BACKFILL_BUDGET_SECONDS)):
            self.assertGreaterEqual(fn.__firebase_endpoint__.timeoutSeconds, budget + 60)


class TestTransientRetry(unittest.TestCase):
    """The Sheets export self-heals transient network/SSL/quota errors in-code
    (retry=True isn't available on Firestore triggers in firebase-functions
    0.7.0). Idempotency makes retrying safe."""

    def test_what_is_worth_a_retry(self):
        for error in (ssl.SSLError('bad record mac'), ConnectionResetError(), TimeoutError(),
                      TransportError('reset'), RefreshError('busy', retryable=True),
                      Aborted('contention'), http_error(403, reason='rateLimitExceeded'),
                      *map(http_error, (429, 500, 502, 503, 504))):
            with self.subTest(error=error):
                self.assertTrue(main._is_transient(error))
        # A retry cannot fix a sheet that is not shared, a revoked key, or a bug.
        for error in (http_error(400), http_error(403), http_error(404),
                      RefreshError('invalid_grant'), ValueError('nope')):
            with self.subTest(error=error):
                self.assertFalse(main._is_transient(error))

    @patch('main.time.sleep', return_value=None)
    def test_retry_returns_on_first_success(self, _sleep):
        fn = Mock(return_value='ok')
        self.assertEqual(main._retry_transient(fn), 'ok')
        fn.assert_called_once()
        _sleep.assert_not_called()

    @patch('main.time.sleep', return_value=None)
    def test_retry_recovers_after_transient_then_succeeds(self, _sleep):
        fn = Mock(side_effect=[ssl.SSLError('boom'), 'ok'])
        self.assertEqual(main._retry_transient(fn), 'ok')
        self.assertEqual(fn.call_count, 2)
        _sleep.assert_called_once()

    @patch('main.time.sleep', return_value=None)
    def test_retry_reraises_non_transient_immediately(self, _sleep):
        fn = Mock(side_effect=ValueError('permanent'))
        with self.assertRaises(ValueError):
            main._retry_transient(fn)
        fn.assert_called_once()  # no retry on a non-transient error
        _sleep.assert_not_called()

    @patch('main.time.sleep', return_value=None)
    def test_retry_gives_up_after_exhausting_attempts(self, _sleep):
        fn = Mock(side_effect=ssl.SSLError('always'))
        with self.assertRaises(ssl.SSLError):
            main._retry_transient(fn, attempts=3)
        self.assertEqual(fn.call_count, 3)

    @patch('main.time.sleep', return_value=None)
    def test_default_waits_outlast_the_per_minute_quota(self, sleep):
        with self.assertRaises(TimeoutError):
            main._retry_transient(Mock(side_effect=TimeoutError))
        waits = [call.args[0] for call in sleep.call_args_list]
        self.assertGreater(sum(waits), 60)
        self.assertLessEqual(max(waits), 33)

    @patch('main.time.sleep', return_value=None)
    def test_no_attempt_starts_after_the_deadline(self, sleep):
        fn = Mock(side_effect=TimeoutError)
        with self.assertRaises(TimeoutError):
            main._retry_transient(fn, deadline=main.time.time())
        fn.assert_called_once()
        sleep.assert_not_called()


if __name__ == '__main__':
    unittest.main()
