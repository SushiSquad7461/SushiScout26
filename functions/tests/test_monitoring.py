"""Tests for services/monitoring.py — what the functions send to Sentry."""

import os
import unittest
from unittest.mock import Mock, patch

import sentry_sdk
from firebase_functions import https_fn
from sentry_sdk.transport import Transport

from services import monitoring

with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

_DSN = 'https://key@example.invalid/1'
_CLOUD = {'SENTRY_FUNCTIONS_DSN': _DSN, 'K_SERVICE': 'join-team'}


def _reset_sentry():
    sentry_sdk.get_client().close()
    sentry_sdk.get_global_scope().set_client(None)


class _RecordingTransport(Transport):
    """Keeps what would go over the network."""

    def __init__(self):
        super().__init__({'dsn': _DSN})
        self.events = []
        self.sent = b''

    def capture_envelope(self, envelope):
        self.sent += envelope.serialize()
        event = envelope.get_event()
        if event:
            self.events.append(event)


class _SentryTest(unittest.TestCase):
    def setUp(self):
        self.transport = _RecordingTransport()
        with patch.dict(os.environ, _CLOUD):
            monitoring.init(transport=self.transport)

    def tearDown(self):
        _reset_sentry()


class TestInit(unittest.TestCase):
    def setUp(self):
        _reset_sentry()

    def tearDown(self):
        _reset_sentry()

    def _is_on(self, environ):
        with patch.dict(os.environ, environ, clear=True):
            monitoring.init(transport=_RecordingTransport())
        return sentry_sdk.get_client().is_active()

    def test_off_without_a_dsn(self):
        self.assertFalse(self._is_on({'K_SERVICE': 'join-team'}))

    def test_off_outside_functions(self):
        self.assertFalse(self._is_on({'SENTRY_FUNCTIONS_DSN': _DSN}))

    def test_the_dsn_of_the_app_is_not_used(self):
        # A developer saves SENTRY_DSN for app builds. A local emulator must
        # not send server errors to the project of the app.
        self.assertFalse(self._is_on({'SENTRY_DSN': _DSN, 'FUNCTIONS_EMULATOR': 'true'}))

    def test_on_in_the_cloud(self):
        self.assertTrue(self._is_on(_CLOUD))
        self.assertEqual(sentry_sdk.get_client().options['environment'], 'production')

    def test_no_integration_is_on(self):
        """An integration sends more than this module hands to the SDK. The one
        for logging can send the text of a crash, the one for Flask a request."""
        self.assertTrue(self._is_on(_CLOUD))
        self.assertEqual(sentry_sdk.get_client().integrations, {})

    def test_the_emulator_is_development(self):
        self.assertTrue(self._is_on(
            {'SENTRY_FUNCTIONS_DSN': _DSN, 'FUNCTIONS_EMULATOR': 'true'}))
        self.assertEqual(sentry_sdk.get_client().options['environment'], 'development')


class TestMonitored(_SentryTest):
    def test_a_crash_is_sent_and_raised_again(self):
        # Build the private values at run time. Sentry sends the source lines
        # around an error, so a literal here would be in the report.
        email = '@'.join(['scout', 'example.com'])
        code = 'WXYZ' + str(9876)

        @monitoring.monitored
        def join_team(req):
            invite_code = req.data['inviteCode']
            sentry_sdk.add_breadcrumb(message=email)
            raise RuntimeError(f'No account for {email} with {invite_code}')

        with self.assertRaises(RuntimeError):
            join_team(Mock(data={'inviteCode': code}))

        event, = self.transport.events
        exception, = event['exception']['values']
        self.assertEqual(exception['type'], 'RuntimeError')
        self.assertEqual(event['tags']['cloud_function'], 'join_team')
        self.assertTrue(exception['stacktrace']['frames'])
        for private in (email, code):
            self.assertNotIn(private.encode(), self.transport.sent)
        self.assertNotIn('breadcrumbs', event)
        for frame in exception['stacktrace']['frames']:
            self.assertNotIn('vars', frame)
        # In the emulator, the default is the name of the developer's computer.
        self.assertFalse(event.get('server_name'))
        self.assertTrue({'user', 'request', 'extra', 'logentry'}.isdisjoint(event))

    def test_log_lines_are_not_sent(self):
        import logging

        @monitoring.monitored
        def leave_team(req):
            logging.error('Unhandled error: %s', 'scout@example.com')

        with self.assertLogs(level='ERROR'):
            leave_team(Mock())
        sentry_sdk.flush()
        self.assertEqual(self.transport.events, [])

    def test_an_expected_refusal_is_not_sent(self):
        @monitoring.monitored
        def join_team(req):
            raise https_fn.HttpsError(https_fn.FunctionsErrorCode.NOT_FOUND, 'Invalid invite code')

        with self.assertRaises(https_fn.HttpsError):
            join_team(Mock())
        self.assertEqual(self.transport.events, [])

    def test_an_internal_error_is_sent_with_its_cause(self):
        @monitoring.monitored
        def backfill(req):
            try:
                raise KeyError('teamId')
            except KeyError:
                raise https_fn.HttpsError(https_fn.FunctionsErrorCode.INTERNAL, 'Backfill failed')

        with self.assertRaises(https_fn.HttpsError):
            backfill(Mock())
        event, = self.transport.events
        types = [value['type'] for value in event['exception']['values']]
        self.assertEqual(types, ['KeyError', 'HttpsError'])

    def test_a_google_api_error_keeps_its_status(self):
        from tests.fakes import http_error

        monitoring.report(http_error(403))
        event, = self.transport.events
        self.assertEqual(event['tags']['http_status'], '403')

    def test_a_report_from_a_function_that_succeeds_is_flushed(self):
        @monitoring.monitored
        def backfill(req):
            monitoring.report(ValueError('one bad row'))
            return 1

        with patch('sentry_sdk.flush') as flush:
            self.assertEqual(backfill(Mock()), 1)
        flush.assert_called_once()

    def test_the_wrapper_keeps_the_function_name(self):
        def create_team(req):
            return 1

        self.assertEqual(monitoring.monitored(create_team).__name__, 'create_team')


class TestEveryFunctionIsMonitored(unittest.TestCase):
    def test_each_deployed_function_is_wrapped(self):
        functions = {
            name: value for name, value in vars(main).items()
            if hasattr(value, '__firebase_endpoint__')
        }
        self.assertGreater(len(functions), 10)

        def is_wrapped(function):
            while function is not None:
                if getattr(function, 'is_monitored', False):
                    return True
                function = getattr(function, '__wrapped__', None)
            return False

        self.assertEqual(
            [name for name, value in functions.items() if not is_wrapped(value)], [])


class TestSwallowedExportFailure(unittest.TestCase):
    """A report that cannot be converted is skipped, so nothing raises."""

    @patch('main.monitoring.report')
    @patch('main._resolve_event_program_type', return_value='FRC')
    @patch('services.sheets_service.get_sheets_service')
    def test_is_reported(self, get_service, _program_type, report):
        failure = ValueError('bad value')
        service = get_service.return_value
        service.report_row.side_effect = failure
        service.sync_rows.return_value = 0

        result = main._export_documents(
            'sheet', 'casj', 'team1_casj', 'team1',
            {'r1': {'eventId': 'team1_casj', 'teamId': 'team1'}}, Mock())

        self.assertEqual(result['failed'], 1)
        report.assert_called_once_with(failure)


if __name__ == '__main__':
    unittest.main()
