"""Tests for services/sheets_service.py: the cells of a report, the write probe,
and the styling. How rows get into a tab is in test_sheets_export.py."""

import json
import re
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import MagicMock, Mock, patch

from google.auth.exceptions import RefreshError, TransportError
from googleapiclient.errors import HttpError

import services.sheets_service as sheets_service
from services.sheets_service import (
    SheetsCredentialsError, SheetsService, get_sheets_service, FRC_HEADERS, FTC_HEADERS,
    ids_with_same_key, report_key, _a1, _cell, _col_letter, _rating, _row_keys)
from tests.fakes import http_error


def _service():
    """A SheetsService without credentials, whose API is a mock."""
    svc = SheetsService.__new__(SheetsService)
    svc.service = MagicMock()
    return svc


class TestRanges(unittest.TestCase):

    def test_single_letters(self):
        self.assertEqual(_col_letter(1), 'A')
        self.assertEqual(_col_letter(19), 'S')
        self.assertEqual(_col_letter(26), 'Z')

    def test_double_letters(self):
        self.assertEqual(_col_letter(27), 'AA')
        self.assertEqual(_col_letter(28), 'AB')

    def test_a_quote_in_a_tab_name_is_doubled(self):
        self.assertEqual(_a1("sam's", 'A:D'), "'sam''s'!A:D")


class TestInit(unittest.TestCase):

    def test_reads_the_service_account(self):
        account = {'client_email': 'bot@x.iam', 'private_key': 'k'}
        with patch('services.sheets_service.build') as build, \
                patch('services.sheets_service.service_account.Credentials') as credentials:
            service = SheetsService(json.dumps(account))

        load = credentials.from_service_account_info
        load.assert_called_once_with(
            account, scopes=['https://www.googleapis.com/auth/spreadsheets'])
        build.assert_called_once_with('sheets', 'v4', credentials=load.return_value)
        self.assertEqual(service.service_account_email, 'bot@x.iam')


class TestReportRow(unittest.TestCase):
    """The row of a report. A value under the wrong header is a wrong number that
    nobody notices, so these tests change one field at a time and look at the
    whole row."""

    REPORT = {
        'matchId': 't1_evt_qm1', 'matchNumber': 1, 'teamNumber': 254, 'alliance': 'Red',
        'scouterName': 'Sam', 'comments': 'ok', 'createdAt': datetime(2026, 3, 1, 14, 5, 9),
    }
    FIRST_COLUMNS = {
        'Timestamp': '2026-03-01 14:05:09', 'Match ID': 't1_evt_qm1', 'Match #': 1,
        'Team #': 254, 'Alliance': 'Red', 'Scouter': 'Sam',
    }
    # Header: (the app's gameData key, a stored value, its cell, the cell without a
    # value). A rating without a value is blank, so that it does not lower an average.
    FRC = {
        'Auto Fuel': ('auto_fuel', 5, 5, 0),
        'Auto L1 Hang': ('auto_tower_l1', True, 'Yes', 'No'),
        'Teleop Fuel': ('teleop_fuel', 15, 15, 0),
        'Climb Level': ('teleop_tower_level', 3, 'Level 3', 'No Climb'),
        'Defense Rating (/5)': ('defense_rating', 3, 3, ''),
        'Driver Skill (/5)': ('driver_skill', 4, 4, ''),
        'Robot Died': ('robot_died', True, 'Yes', 'No'),
        'Trench Traverse': ('trench_traverse', True, 'Yes', 'No'),
        'Bump Traverse': ('bump_traverse', True, 'Yes', 'No'),
        'Shooting Close': ('shooting_range_close', True, 'Yes', 'No'),
        'Shooting Mid': ('shooting_range_mid', True, 'Yes', 'No'),
        'Shooting Far': ('shooting_range_far', True, 'Yes', 'No'),
        'Drivetrain Speed (/5)': ('drivetrain_speed', 4, 4, ''),
        'Intake Speed (/5)': ('intake_speed', 2, 2, ''),
        'Shooter Speed (/5)': ('shooter_speed', 5, 5, ''),
        'Defense Cause': ('defense_cause', 'broke', 'Robot Broke', ''),
        'Died At': ('died_at_seconds', 65, '1:05', ''),
        'Died Reason': ('died_reason', 'tipped over', 'tipped over', ''),
    }
    FTC = {
        'Leave': ('leave', True, 'Yes', 'No'),
        'Auto Hive Tips': ('hive_tips_auto', 3, 3, 0),
        'Teleop Hive Tips': ('hive_tips_teleop', 8, 8, 0),
        'Flower Score': ('flower_score', True, 'Yes', 'No'),
        'Flower Descore': ('flower_descore', True, 'Yes', 'No'),
        'Pollen Shooter': ('pollen_shooter', True, 'Yes', 'No'),
        'Nectar Shooter': ('nectar_shooter', True, 'Yes', 'No'),
        'Park': ('park', True, 'Yes', 'No'),
        'Driver Quality (/5)': ('driver_quality', 4.0, 4, ''),
        'Robot Died': ('robot_died', True, 'Yes', 'No'),
        'Defense Rating (/5)': ('defense_rating', 2, 2, ''),
        'Drivetrain Speed (/5)': ('drivetrain_speed', 3, 3, ''),
        'Intake Speed (/5)': ('intake_speed', 3, 3, ''),
        'Shooter Speed (/5)': ('shooter_speed', 3, 3, ''),
        'Defense Cause': ('defense_cause', 'strategic', 'Strategic', ''),
        'Died At': ('died_at_seconds', 5, '0:05', ''),
        'Died Reason': ('died_reason', 'no battery', 'no battery', ''),
    }

    def cells(self, program, game_data, **fields):
        """The row as header -> cell."""
        headers = _service().get_headers(program)
        row = _service().transform_match_report(
            {**self.REPORT, 'programType': program, 'gameData': game_data, **fields})
        self.assertEqual(len(row), len(headers))
        return dict(zip(headers, row))

    def test_the_columns_and_their_order(self):
        for headers, columns in ((FRC_HEADERS, self.FRC), (FTC_HEADERS, self.FTC)):
            self.assertEqual(headers, [*self.FIRST_COLUMNS, *columns, 'Comments'])

    def test_each_game_field_changes_only_the_cell_under_its_header(self):
        for program, columns in (('FRC', self.FRC), ('FTC', self.FTC)):
            empty = {**self.FIRST_COLUMNS, 'Comments': 'ok',
                     **{header: column[3] for header, column in columns.items()}}
            self.assertEqual(self.cells(program, {}), empty)
            for header, (key, value, cell, _) in columns.items():
                with self.subTest(program=program, key=key):
                    self.assertEqual(self.cells(program, {key: value}), {**empty, header: cell})

    def test_each_report_field_changes_only_the_cell_under_its_header(self):
        for program in ('FRC', 'FTC'):
            before = self.cells(program, {})
            for header, key, value in (
                    ('Match ID', 'matchId', 't1_evt_qm2'), ('Match #', 'matchNumber', 2),
                    ('Team #', 'teamNumber', 118), ('Alliance', 'alliance', 'Blue'),
                    ('Scouter', 'scouterName', 'Alex'), ('Comments', 'comments', '=1+1')):
                with self.subTest(program=program, key=key):
                    self.assertEqual(self.cells(program, {}, **{key: value}),
                                     {**before, header: value})

    def test_the_app_saves_the_fields_that_the_sheet_shows(self):
        """Nothing else ties the two together. If the app renames a field, the
        sheet shows 0, "No", or a blank cell for every report, with no error."""
        screens = Path(__file__).parents[2] / 'frontend/lib/presentation/screens'
        for form, columns in (('frc_rebuilt_form.dart', self.FRC),
                              ('ftc_biobuzz_form.dart', self.FTC)):
            with self.subTest(form=form):
                source = (screens / form).read_text(encoding='utf-8')
                game_data = re.search(r'final gameData = \{(.*?)\};', source, re.DOTALL)
                self.assertIsNotNone(game_data, 'the form changed, so find its fields again')
                self.assertEqual(set(re.findall(r"^\s*'(\w+)':", game_data[1], re.MULTILINE)),
                                 {key for key, *_ in columns.values()})

    def test_values_that_need_a_label(self):
        for header, key, labels in (
                ('Climb Level', 'teleop_tower_level', {0: 'No Climb', 1: 'Level 1', 2: 'Level 2'}),
                ('Died At', 'died_at_seconds', {0: '0:00', 59: '0:59', 60: '1:00', 150: '2:30'}),
                ('Defense Cause', 'defense_cause', {'strategic': 'Strategic', 'new': '', None: ''})):
            for value, label in labels.items():
                with self.subTest(key=key, value=value):
                    self.assertEqual(self.cells('FRC', {key: value})[header], label)


class TestReportKeys(unittest.TestCase):
    """A row is tied to a report by its Match ID and team number columns."""

    def test_only_the_team_number_loses_its_leading_zeros(self):
        for report_id, key in (
            ('t1_evt_qm1_254', 't1_evt_qm1_254'),
            ('t1_evt_qm1_0254', 't1_evt_qm1_254'),
            ('t1_evt_qm01_254', 't1_evt_qm01_254'),
            ('t1_evt_qm1_2540', 't1_evt_qm1_2540'),
            ('t1_evt_00_7', 't1_evt_00_7'),
            ('t1_evt_qm1_000', 't1_evt_qm1_0'),
            ('t1_evt_qm1_0a', 't1_evt_qm1_0a'),
        ):
            self.assertEqual(report_key(report_id), key)

    def test_ids_with_same_key(self):
        self.assertEqual(ids_with_same_key('e_qm1_0254'),
                         {'e_qm1_254', 'e_qm1_0254', 'e_qm1_00254'})
        self.assertEqual(ids_with_same_key('e_qm1_12345'), {'e_qm1_12345'})
        self.assertEqual(ids_with_same_key('no-number'), {'no-number'})

    def test_row_keys(self):
        for row, key in (
            (['', '2026waore_qm2', 2, 118], '2026waore_qm2_118'),
            (['', '2026waore_qm2', 2, 118.0], '2026waore_qm2_118'),
            (['', '2026waore_qm2', '2', '0118'], '2026waore_qm2_118'),
            (['', 'legacy_qm1_254', '1', '254'], 'legacy_qm1_254'),
        ):
            self.assertIn(key, _row_keys(row))

    def test_a_row_without_a_match_id_belongs_to_no_report(self):
        for row in ([], ['note'], ['', '', 1, 254], ['', None, 1, 254]):
            self.assertEqual(_row_keys(row), set())


@patch.object(sheets_service, '_sheets_service', None)
class TestGetSheetsService(unittest.TestCase):

    @patch.dict('os.environ', {'GOOGLE_SHEETS_CREDENTIALS': '{"test": "credentials"}'})
    @patch('services.sheets_service.SheetsService')
    def test_one_instance_is_reused(self, service_class):
        """A new one for each report would build a client and a connection."""
        self.assertIs(get_sheets_service(), service_class.return_value)
        self.assertIs(get_sheets_service(), service_class.return_value)
        service_class.assert_called_once_with('{"test": "credentials"}')

    @patch.dict('os.environ', {}, clear=True)
    def test_missing_credentials(self):
        with self.assertRaisesRegex(ValueError, 'GOOGLE_SHEETS_CREDENTIALS not set'):
            get_sheets_service()


class TestVerifyWriteAccess(unittest.TestCase):
    """The write probe is what turns a competition-day mystery into an
    actionable 'share the sheet' message at configure time."""

    def setUp(self):
        self.svc = _service()
        api = self.svc.service.spreadsheets.return_value
        self.read, self.write = api.get, api.batchUpdate
        self.read.return_value.execute.return_value = {'properties': {'title': 'Scouting'}}

    def probe(self):
        return self.svc.verify_write_access('sheet-abc')

    def test_writes_the_current_title_back_and_nothing_else(self):
        self.assertTrue(self.probe())
        self.read.assert_called_once_with(spreadsheetId='sheet-abc', fields='properties.title')
        self.write.assert_called_once_with(spreadsheetId='sheet-abc', body={'requests': [
            {'updateSpreadsheetProperties': {
                'properties': {'title': 'Scouting'}, 'fields': 'title'}}]})
        self.write.return_value.execute.assert_called_once_with()

    def test_a_viewer_can_read_but_has_no_write_access(self):
        self.write.return_value.execute.side_effect = http_error(403)
        self.assertFalse(self.probe())

    def test_only_no_access_and_not_found_mean_false(self):
        """To share the sheet again fixes these two, and no other error."""
        execute = self.read.return_value.execute
        for status in (403, 404):
            execute.side_effect = http_error(status)
            self.assertFalse(self.probe())
        self.write.assert_not_called()
        for error in (http_error(429), http_error(500), http_error(503), http_error(400),
                      http_error(403, reason='rateLimitExceeded')):
            execute.side_effect = error
            with self.assertRaises(HttpError):
                self.probe()

    def test_a_bad_key_is_not_a_sharing_problem(self):
        """It is the operator's to fix. "Share your sheet" sends the admin to a
        setting that is right already."""
        for call in (self.write, self.read):
            call.return_value.execute.side_effect = RefreshError('invalid_grant')
            with self.assertRaises(SheetsCredentialsError):
                self.probe()

    def test_a_network_error_is_not_a_bad_key(self):
        for error in (TransportError('connection reset'), RefreshError('busy', retryable=True)):
            self.read.return_value.execute.side_effect = error
            with self.assertRaises(type(error)):
                self.probe()


class TestCell(unittest.TestCase):
    """The API rejects a whole batch for one value that it cannot read."""

    def test_only_values_that_the_api_accepts(self):
        for value, cell in ((None, ''), (float('nan'), ''), (float('inf'), ''), (1.5, 1.5),
                            (0, 0), (False, False), ('=1+1', '=1+1'), ({'a': 1}, "{'a': 1}")):
            with self.subTest(value=value):
                self.assertEqual(_cell(value), cell)
        self.assertEqual(len(_cell('x' * 60_000)), 50_000)


class TestRating(unittest.TestCase):
    def test_numbers_not_strings(self):
        self.assertEqual(_rating(4), 4)
        self.assertIsInstance(_rating(4.0), int)
        self.assertEqual(_rating(3.5), 3.5)

    def test_missing_or_bad_is_blank_but_zero_is_zero(self):
        for v in (None, '', 'x', float('nan'), float('inf')):
            self.assertEqual(_rating(v), '')
        self.assertEqual(_rating(0), 0)


class TestSheetStyling(unittest.TestCase):
    """_style_sheet is formatting only and must never break a sync."""

    def _requests(self, svc):
        return svc.service.spreadsheets().batchUpdate.call_args.kwargs['body']['requests']

    def test_freezes_header_filters_and_bands_in_one_batch(self):
        svc = _service()
        svc._style_sheet('sid', 7, 'FRC')
        self.assertEqual(svc.service.spreadsheets().batchUpdate.call_count, 1)
        kinds = [next(iter(r)) for r in self._requests(svc)]
        for kind in ('updateSheetProperties', 'setBasicFilter', 'addBanding'):
            self.assertIn(kind, kinds)

    def test_never_writes_cell_values(self):
        svc = _service()
        svc._style_sheet('sid', 7, 'FTC')
        self.assertFalse(svc.service.spreadsheets().values.called)
        for r in self._requests(svc):
            self.assertNotIn('updateCells', r)

    def test_sets_a_width_for_every_column(self):
        for program, headers in (('FRC', FRC_HEADERS), ('FTC', FTC_HEADERS)):
            svc = _service()
            svc._style_sheet('sid', 7, program)
            widths = [r for r in self._requests(svc)
                      if r.get('updateDimensionProperties', {}).get('range', {}).get('dimension') == 'COLUMNS']
            self.assertEqual(len(widths), len(headers))

    def test_highlight_rules_point_at_the_right_columns(self):
        svc = _service()
        svc._style_sheet('sid', 7, 'FRC')
        rules = [r['addConditionalFormatRule']['rule'] for r in self._requests(svc)
                 if 'addConditionalFormatRule' in r]
        died_col = _col_letter(FRC_HEADERS.index('Robot Died') + 1)
        alliance_col = _col_letter(FRC_HEADERS.index('Alliance') + 1)
        formulas = [r['booleanRule']['condition']['values'][0]['userEnteredValue'] for r in rules]
        self.assertIn(f'=${died_col}2="Yes"', formulas)
        self.assertIn(f'=LOWER(${alliance_col}2)="red"', formulas)

    def test_styling_failure_is_swallowed(self):
        svc = _service()
        svc.service.spreadsheets().batchUpdate().execute.side_effect = Exception('boom')
        svc._style_sheet('sid', 7, 'FRC')  # must not raise

    def test_existing_unstyled_tab_gets_styled_once(self):
        svc = _service()
        svc._style_existing_sheet = Mock()
        get = svc.service.spreadsheets().get
        get().execute.return_value = {'sheets': [{'properties': {
            'title': 'evt', 'sheetId': 3, 'gridProperties': {'columnCount': 25}}}]}
        svc.get_or_create_sheet('sid', 'evt', 'FRC')
        svc._style_existing_sheet.assert_called_once_with('sid', 'evt', 3, 'FRC', [])

        svc._style_existing_sheet.reset_mock()
        get().execute.return_value = {'sheets': [{'properties': {
            'title': 'evt', 'sheetId': 3,
            'gridProperties': {'columnCount': 25, 'frozenRowCount': 1}}}]}
        svc.get_or_create_sheet('sid', 'evt', 'FRC')
        svc._style_existing_sheet.assert_not_called()

    def test_highlights_need_the_current_layout(self):
        """They address columns by letter. test_sheets_export.py checks what
        happens to the headers of such a tab."""
        for row1, highlight in ((FRC_HEADERS, True), (['Timestamp', 'Match ID', 'Match #'], False)):
            svc = _service()
            svc._style_sheet = Mock()
            svc.service.spreadsheets().values().get().execute.return_value = {'values': [row1]}
            svc._style_existing_sheet('sid', 'evt', 3, 'FRC', [11])
            svc._style_sheet.assert_called_once_with('sid', 3, 'FRC', [11], highlight=highlight)

    def test_existing_banding_is_deleted_before_adding(self):
        svc = _service()
        svc._style_sheet('sid', 3, 'FRC', existing_banding_ids=[11])
        kinds = [next(iter(r)) for r in self._requests(svc)]
        self.assertLess(kinds.index('deleteBanding'), kinds.index('addBanding'))

    def test_match_id_is_hidden_not_removed(self):
        for program, headers in (('FRC', FRC_HEADERS), ('FTC', FTC_HEADERS)):
            svc = _service()
            svc._style_sheet('sid', 7, program)
            col = headers.index('Match ID')
            self.assertEqual(col, 1)  # _row_keys reads column B
            hidden = [r['updateDimensionProperties'] for r in self._requests(svc)
                      if r.get('updateDimensionProperties', {}).get('properties', {}).get('hiddenByUser')]
            self.assertEqual([h['range']['startIndex'] for h in hidden], [col])

    def test_unfrozen_tab_with_our_color_is_not_restyled(self):
        svc = _service()
        svc._style_existing_sheet = Mock()
        svc.service.spreadsheets().get().execute.return_value = {'sheets': [{'properties': {
            'title': 'evt', 'sheetId': 3,
            'gridProperties': {'columnCount': 25},  # user unfroze the header
            'tabColorStyle': {'rgbColor': {'red': 0.122, 'green': 0.161, 'blue': 0.216}},
        }}]}
        svc.get_or_create_sheet('sid', 'evt', 'FRC')
        svc._style_existing_sheet.assert_not_called()

    def test_a_foreign_tab_color_does_not_count_as_styled(self):
        svc = _service()
        svc._style_existing_sheet = Mock()
        svc.service.spreadsheets().get().execute.return_value = {'sheets': [{'properties': {
            'title': 'evt', 'sheetId': 3,
            'gridProperties': {'columnCount': 25},
            'tabColorStyle': {'rgbColor': {'red': 1.0}},
        }}]}
        svc.get_or_create_sheet('sid', 'evt', 'FRC')
        svc._style_existing_sheet.assert_called_once()

    def test_styling_sets_the_tab_color_marker(self):
        svc = _service()
        svc._style_sheet('sid', 7, 'FRC')
        props = [r['updateSheetProperties'] for r in self._requests(svc)
                 if 'updateSheetProperties' in r][0]
        self.assertIn('tabColorStyle', props['properties'])
        self.assertIn('tabColorStyle', props['fields'])


if __name__ == '__main__':
    unittest.main()
