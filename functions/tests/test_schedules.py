"""Tests for the TBA and FTC schedule callables. TestEveryCallable in
test_membership_callables.py covers the auth gate.

These two are not deployed yet, and the app does not call them. So the tests
cover what could do harm: the input check, the cache, and what gets written."""

import os
import unittest
from datetime import datetime, timedelta, timezone
from unittest.mock import Mock, patch

with patch('firebase_admin.initialize_app'):
    import tba_sync
    import ftc_api

from firebase_functions import https_fn

from tests.fakes import FakeFirestore

SECRETS = {'TBA_API_KEY': 'tba', 'FTC_API_USERNAME': 'user', 'FTC_API_KEY': 'key'}


class _ScheduleCase:
    """The rules that both callables share."""

    def setUp(self):
        self.db = FakeFirestore()
        self.get = Mock(return_value=Mock(status_code=200, json=lambda: self.RESPONSE))
        for patcher in (patch.object(self.MODULE, '_get_db', return_value=self.db),
                        patch('requests.get', self.get), patch.dict(os.environ, SECRETS)):
            patcher.start()
            self.addCleanup(patcher.stop)

    def call(self, code):
        req = Mock(auth=Mock(uid='u1'), data={self.ARGUMENT: code})
        return self.FUNCTION.__wrapped__.__wrapped__(req)

    def assertRefused(self, error, code):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self.call(code)
        self.assertEqual(cm.exception.code, https_fn.FunctionsErrorCode[error])

    def cache(self, age):
        path = f'{self.CACHE}/{self.CODE}'
        self.db.docs[path] = {'matches': [{'old': 1}] * 3,
                              'cachedAt': datetime.now(timezone.utc) - age}

    def test_a_code_that_is_not_plain_text_is_refused(self):
        """The code becomes a URL segment and a document id. A slash would send
        the write to a subcollection, and the request to another TBA path."""
        for code in (None, '', '2026casj/../evil', 'A/B', '2026 casj', 'x' * 33, '2026casj\n', ['2026casj']):
            with self.subTest(code=code):
                self.assertRefused('INVALID_ARGUMENT', code)
        self.get.assert_not_called()
        self.assertEqual(self.db.docs, {})

    def test_stores_the_schedule_and_the_cache(self):
        self.assertEqual(self.call(self.CODE), {'success': True, 'count': 1, 'cached': False})
        self.assertIn(self.CODE, self.get.call_args.args[0])
        # Not in `matches`. There, each entry would run the Sheets export.
        self.assertEqual({path.split('/')[0] for path in self.db.docs}, {'schedules', self.CACHE})
        self.assertEqual(self.db.docs[f'schedules/{self.STORED["matchId"]}'], self.STORED)

        self.get.reset_mock()
        self.assertEqual(self.call(self.CODE), {'success': True, 'count': 1, 'cached': True})
        self.get.assert_not_called()

    def test_the_cache_lasts_24_hours(self):
        self.cache(timedelta(hours=23, minutes=59))
        self.assertEqual(self.call(self.CODE)['count'], 3)
        self.cache(timedelta(hours=24, minutes=1))
        self.assertEqual(self.call(self.CODE)['count'], 1)

    def test_an_upstream_error_changes_nothing(self):
        self.cache(timedelta(days=2))
        before = dict(self.db.docs)
        for status in (401, 404, 500):
            with self.subTest(status=status):
                self.get.return_value = Mock(status_code=status)
                self.assertRefused('UNAVAILABLE', self.CODE)
        self.assertEqual(self.db.docs, before)

    def test_a_missing_secret_is_refused(self):
        with patch.dict(os.environ, clear=True):
            self.assertRefused('FAILED_PRECONDITION', self.CODE)
        self.get.assert_not_called()


class TestFetchEventSchedule(_ScheduleCase, unittest.TestCase):
    MODULE, FUNCTION, ARGUMENT = tba_sync, tba_sync.fetch_event_schedule, 'eventKey'
    CACHE, CODE = 'tba_cache', '2026casj'
    ALLIANCES = {'red': {'team_keys': ['frc254']}, 'blue': {'team_keys': ['frc1678']}}
    # TBA sends no time for a match that is not scheduled yet.
    RESPONSE = [{'key': '2026casj_qm1', 'match_number': 1, 'comp_level': 'qm',
                 'alliances': ALLIANCES, 'time': None}]
    STORED = {'matchId': '2026casj_qm1', 'matchNumber': 1, 'compLevel': 'qm',
              'alliances': ALLIANCES, 'startTime': None, 'programType': 'FRC',
              'eventId': '2026casj'}

    def test_a_schedule_longer_than_one_batch_is_complete(self):
        self.get.return_value.json = lambda: [
            {**self.RESPONSE[0], 'key': f'2026casj_qm{i}'} for i in range(401)]
        self.assertEqual(self.call(self.CODE)['count'], 401)
        self.assertEqual(len(self.db.ids('schedules')), 401)


class TestFetchFtcSchedule(_ScheduleCase, unittest.TestCase):
    MODULE, FUNCTION, ARGUMENT = ftc_api, ftc_api.fetch_ftc_schedule, 'eventCode'
    CACHE, CODE = 'ftc_cache', 'USNYEXCL'
    TEAMS = [{'teamNumber': 12345, 'station': 'Red1'}]
    RESPONSE = {'schedule': [{'matchNumber': 7, 'teams': TEAMS, 'startTime': '2026-12-05T10:00:00'}]}
    STORED = {'matchId': 'USNYEXCL_qm7', 'matchNumber': 7, 'compLevel': 'qm', 'teams': TEAMS,
              'startTime': '2026-12-05T10:00:00', 'programType': 'FTC', 'eventId': 'USNYEXCL'}

    def test_the_season_starts_in_september(self):
        for today, season in ((datetime(2026, 8, 31), 2025), (datetime(2026, 9, 1), 2026),
                              (datetime(2027, 1, 15), 2026)):
            with self.subTest(today=today), patch('ftc_api.datetime', Mock(now=lambda: today)):
                self.assertEqual(ftc_api._get_ftc_season(), season)


if __name__ == '__main__':
    unittest.main()
