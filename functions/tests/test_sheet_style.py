"""Tests for services/sheet_style.py and for when the export uses it.

No test here runs Google Sheets. TestRequests checks the requests against the API
schema that googleapiclient ships, so a wrong field name fails. Whether a formula
computes the right number, or a chart looks right, only a real sheet can show."""

import json
import re
import unittest
from pathlib import Path

import googleapiclient
from googleapiclient.errors import HttpError

from services import sheet_style
from services.sheet_style import (
    STATS_KEY, STATS_TAB_KEY, STYLE_KEY, event_tab_requests,
    stats_chart_requests, stats_tab_requests)
from services import games
from services.games import Game, header_of
from tests.fakes import http_error
from tests.test_games import starter
from tests.test_sheets_export import EVENT, FRC, FRC_HEADERS, FTC, TAB, ExportTestCase


def many_fields():
    """A game with more fields that score than the stats tab first had room for."""
    data = starter()
    data['fields'] += [{'key': f'more_{i}', 'type': 'counter', 'page': 'teleop',
                        'label': f'More {i}', 'points': i} for i in range(12)]
    data['fields'] += [{'key': f'choice_{n}', 'type': 'select', 'page': 'auto', 'label': f'Choice {n}',
                        'options': [{'value': i, 'label': f'C{n} {i}', 'points': i} for i in range(n)]}
                       for n in range(2, 7)]
    return Game(data)


# Every game file, so that a new game gets these checks too.
PROGRAMS = {**games.bundled().games, 'starter': Game(starter()), 'many fields': many_fields()}
STATS = f'{TAB} Stats'
_SCHEMAS = json.loads((Path(googleapiclient.__file__).parent / 'discovery_cache' / 'documents'
                       / 'sheets.v4.json').read_text(encoding='utf-8'))['schemas']


def schema_errors(value, schema, path='body'):
    """What the API would reject: unknown fields, wrong types, unknown enum values."""
    if '$ref' in schema:
        known = _SCHEMAS[schema['$ref']].get('properties', {})
        for key, child in value.items():
            if key not in known:
                yield f'{path}.{key} does not exist'
            else:
                yield from schema_errors(child, known[key], f'{path}.{key}')
    elif schema['type'] == 'array':
        for i, child in enumerate(value):
            yield from schema_errors(child, schema['items'], f'{path}[{i}]')
    else:
        types = {'string': str, 'boolean': bool, 'integer': int, 'number': (int, float)}
        if not isinstance(value, types[schema['type']]):
            yield f'{path} is not a {schema["type"]}'
        elif value not in schema.get('enum', [value]):
            yield f'{path}: {value} is not in the enum'


def formulas(value):
    """Every formula in a request, for a cell or for a rule."""
    if isinstance(value, dict):
        for key, child in value.items():
            if key in ('formulaValue', 'userEnteredValue') and str(child).startswith('='):
                yield child
            else:
                yield from formulas(child)
    elif isinstance(value, list):
        for child in value:
            yield from formulas(child)


class TestRequests(unittest.TestCase):

    def each_batch(self):
        for program, game in PROGRAMS.items():
            for name, batch in (('event', event_tab_requests(7, game)),
                                ('stats', stats_tab_requests(8, "sam's", game, 1)
                                 + stats_chart_requests(8, "sam's", game))):
                with self.subTest(program=program, tab=name):
                    yield batch, game

    def test_the_api_knows_every_field(self):
        for batch, _ in self.each_batch():
            self.assertEqual(list(schema_errors(
                {'requests': batch}, {'$ref': 'BatchUpdateSpreadsheetRequest'})), [])

    def test_formulas_work_in_every_locale(self):
        for batch, _ in self.each_batch():
            found = list(formulas(batch))
            self.assertTrue(found)
            for formula in found:
                code = re.sub(r'"[^"]*"|\'[^\']*\'', '', formula)
                self.assertNotRegex(code, r'[,{}]|\d\.\d', formula)
                self.assertEqual(code.count('('), code.count(')'), formula)

    def test_stats_reference_whole_columns_of_the_event_tab_only(self):
        for batch, _ in self.each_batch():
            for tab, cells in re.findall(r"('(?:[^']|'')*')!([A-Z:0-9]+)", ' '.join(formulas(batch))):
                self.assertEqual(tab, "'sam''s'")
                self.assertRegex(cells, r'^([A-Z]+):\1$')

    def test_the_team_list_is_not_longer_than_the_rows_with_formulas(self):
        for game in PROGRAMS.values():
            teams = sheet_style._stats_columns('evt', game)[2]
            self.assertIn('ARRAY_CONSTRAIN(SORT(', teams)
            self.assertTrue(teams.endswith(f';{sheet_style.TEAM_ROWS};1));"")'), teams)

    def test_the_parts_of_the_stats_tab_do_not_overlap(self):
        for name, game in PROGRAMS.items():
            with self.subTest(name):
                table, helpers, _, charts = sheet_style._stats_columns('evt', game)
                first = sheet_style._first_helper(table)
                self.assertGreater(first, len(table))  # the charts start in the gap
                add = stats_tab_requests(8, 'evt', game)[0]['addSheet']['properties']['gridProperties']
                self.assertGreaterEqual(add['columnCount'], first + len(helpers))
                titles = [c[0] for c in table]
                self.assertEqual(len(titles), len(set(titles)))
                # Each chart column holds what its title says.
                rows = [title for title, _ in helpers]
                for _, _, series in charts[1:]:
                    labels = [rows[column - first] for column, _ in series]
                    self.assertIn(labels[::-1], [[o['label'] for o in f['options']]
                                                 for f in game.fields if 'options' in f])

    def test_an_event_tab_gets_no_cell_values(self):
        for game in PROGRAMS.values():
            for request in event_tab_requests(7, game):
                self.assertNotIn('updateCells', request)
                self.assertNotIn('userEnteredValue', request.get('repeatCell', {}).get('cell', {}))

    def test_only_match_id_is_hidden(self):
        for game in PROGRAMS.values():
            hidden = [r['updateDimensionProperties']['range']['startIndex']
                      for r in event_tab_requests(7, game)
                      if r.get('updateDimensionProperties', {}).get('properties', {}).get('hiddenByUser')]
            self.assertEqual(hidden, [game.headers.index('Match ID')])


class TestEventColors(unittest.TestCase):
    """What color a cell gets. The first rule that matches wins."""

    def color(self, game, header, value, died='No'):
        column = game.headers.index(header)
        for request in event_tab_requests(7, game):
            rule = request.get('addConditionalFormatRule', {}).get('rule')
            if not rule or not any(r['startColumnIndex'] <= column < r['endColumnIndex']
                                   for r in rule['ranges']):
                continue
            if 'gradientRule' in rule:
                return 'gradient'
            kind = rule['booleanRule']['condition']['type']
            wanted = rule['booleanRule']['condition']['values'][0]['userEnteredValue']
            if (kind == 'TEXT_EQ' and wanted == value
                    or kind == 'NUMBER_EQ' and str(value) == wanted
                    or kind == 'CUSTOM_FORMULA' and 'ISNUMBER' in wanted and value == 0
                    or kind == 'CUSTOM_FORMULA' and wanted.endswith('="Yes"') and died == 'Yes'):
                fill = rule['booleanRule']['format']
                return next(name for name, look in sheet_style._COLORS.items()
                            if sheet_style._format(*look) == fill)
        return None

    def test_every_rating_column_is_a_heatmap_and_zero_is_grey(self):
        for game in PROGRAMS.values():
            for header in (h for h in game.headers if '(/5)' in h):
                self.assertEqual([self.color(game, header, v) for v in range(6)],
                                 [f'rating {v}' for v in range(6)])

    def test_yes_is_good_except_for_a_dead_robot(self):
        for game, column in ((FRC, 'Auto L1 Hang'), (FTC, 'Park')):
            self.assertEqual(self.color(game, column, 'Yes'), 'yes')
            self.assertEqual(self.color(game, column, 'No'), 'no')
            self.assertEqual(self.color(game, 'Robot Died', 'Yes'), 'died')
            self.assertEqual(self.color(game, 'Robot Died', 'No'), 'alive')

    def test_a_dead_robot_colors_only_the_cells_without_a_color(self):
        self.assertEqual(self.color(FRC, 'Comments', 'x', died='Yes'), 'dead row')
        self.assertEqual(self.color(FRC, 'Comments', 'x'), None)
        self.assertEqual(self.color(FRC, 'Driver Skill (/5)', 5, died='Yes'), 'rating 5')
        self.assertEqual(self.color(FRC, 'Teleop Fuel', 9, died='Yes'), 'gradient')

    def test_each_option_has_its_own_color_from_worst_to_best(self):
        for game in PROGRAMS.values():
            for field in (f for f in game.fields if f['type'] == 'select'):
                colors = [self.color(game, header_of(field), o['label']) for o in field['options']]
                self.assertEqual(len(set(colors)), len(field['options']))
                # By the look, because a rating or a yes/no can have the same one.
                self.assertEqual([sheet_style._COLORS[c] for c in (colors[0], colors[-1])],
                                 [sheet_style._COLORS[c] for c in ('option 0', 'option 5')])

    def test_every_fill_has_readable_text(self):
        def luminance(color):
            parts = [int(color[i:i + 2], 16) / 255 for i in (1, 3, 5)]
            r, g, b = (c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in parts)
            return 0.2126 * r + 0.7152 * g + 0.0722 * b

        for name, look in {**sheet_style._COLORS, **sheet_style._GROUPS}.items():
            light, dark = sorted((luminance(look[0]), luminance(look[1])), reverse=True)
            self.assertGreaterEqual((light + 0.05) / (dark + 0.05), 4.5, name)


class TestWhenATabIsFormatted(ExportTestCase):

    def cold_export(self, *args, **kwargs):
        """An export on an instance that did not see the tab before."""
        self.instance = type(self.instance)()
        self.export(self.save(*args, **kwargs))

    def test_a_new_event_gets_colors_and_its_stats_tab_once(self):
        self.export(self.save())
        self.assertEqual(list(self.book.tabs), [TAB, STATS])
        event, stats = self.book.tabs[TAB], self.book.tabs[STATS]
        self.assertEqual(set(event['markers']), {STYLE_KEY, STATS_KEY})
        self.assertEqual(set(stats['markers']), {STATS_TAB_KEY})
        self.assertEqual(len(stats['charts']), 2)
        rules = len(event['rules'])
        self.assertGreater(rules, 0)

        self.book.calls.clear()
        self.cold_export(2)
        self.assertEqual(len(event['rules']), rules)
        self.assertEqual(self.book.calls, ['get', 'values.get', 'values.append'])

    def test_the_charts_come_after_the_first_report(self):
        self.export(self.save())
        self.assertEqual(self.book.calls, [
            'get', 'batchUpdate', 'batchUpdate',  # the tab and its colors
            'values.get', 'values.append',
            'batchUpdate', 'batchUpdate'])  # the stats tab and its charts

    def test_each_event_has_its_own_stats(self):
        self.export(self.save())
        self.db.collection('events').document('t1_two').set({'teamId': 't1', 'programType': 'FRC'})
        self.export(self.write('t1_two_qm1_254', self.report(eventId='t1_two', matchId='t1_two_qm1')))
        for tab in (TAB, 'two'):
            text = ' '.join(self.book.tabs[f'{tab} Stats']['formulas'].values())
            self.assertEqual(set(re.findall(r"'([^']+)'!", text)), {tab})

    def test_a_tab_from_before_this_design_is_upgraded(self):
        def old(formula, red, green, blue):
            return {'ranges': [{'sheetId': 5}], 'booleanRule': {
                'condition': {'type': 'CUSTOM_FORMULA', 'values': [{'userEnteredValue': formula}]},
                'format': {'backgroundColor': {'red': red, 'green': green, 'blue': blue}}}}

        theirs = [old('=$M2="Yes"', 1, 1, 0), old('=$G2>50', 0, 1, 0)]
        self.book.add_tab('first')
        self.book.add_tab(TAB, [FRC_HEADERS + ['Our notes']], sheet_id=5, styled=False, columns=30, rules=[
            old('=LOWER($E2)="blue"', 0.788, 0.855, 0.973), theirs[0],
            old('=LOWER($E2)="red"', 0.957, 0.78, 0.765), old('=$M2="Yes"', 0.957, 0.78, 0.765),
            theirs[1]])
        tab = self.book.tabs[TAB]
        tab['banding'], tab['filter'] = ['theirs'], {'range': 'theirs'}
        self.export(self.save())

        self.assertEqual(tab['rules'][:2], theirs)
        self.assertEqual(tab['rules'][2:], [
            r['addConditionalFormatRule']['rule'] for r in event_tab_requests(5, FRC)
            if 'addConditionalFormatRule' in r])
        self.assertEqual((tab['banding'], tab['filter']), (['theirs'], {'range': 'theirs'}))
        self.assertIn(STATS, self.book.tabs)

    def test_other_columns_are_left_alone(self):
        for header in (['Timestamp', 'Match ID', 'Match #', 'Team #', 'Notes'],
                       [*FRC_HEADERS[:6], 'Renamed', *FRC_HEADERS[7:]]):
            with self.subTest(header=header[4:7]):
                self.book.tabs.clear()
                self.book.add_tab(TAB, [header], styled=False)
                self.cold_export()
                self.assertEqual(list(self.book.tabs), [TAB])
                self.assertEqual(self.book.tabs[TAB]['rules'], [])

    def test_a_tab_that_gets_new_columns_is_formatted_by_the_next_export(self):
        header = [h for h in FRC_HEADERS if h != 'Died At']
        self.book.add_tab(TAB, [header], styled=False)
        self.export(self.save())
        self.assertEqual(self.book.tabs[TAB]['rules'], [])
        self.export(self.save(2))
        self.assertGreater(len(self.book.tabs[TAB]['rules']), 0)
        self.assertIn(STATS, self.book.tabs)

    def test_a_deleted_stats_tab_stays_deleted(self):
        self.export(self.save())
        del self.book.tabs[STATS]
        self.cold_export(2)
        self.assertNotIn(STATS, self.book.tabs)

    def test_a_tab_of_the_team_with_the_same_name_is_not_touched(self):
        self.book.add_tab(STATS, [['ours']], styled=False)
        self.export(self.save())
        self.assertEqual(self.book.rows(STATS), [['ours']])
        self.assertEqual(self.book.tabs[STATS]['formulas'], {})
        self.assertIn(STATS_KEY, self.book.tabs[TAB]['markers'])

    def test_a_new_event_tab_repairs_the_formulas_of_its_stats_tab(self):
        self.export(self.save())
        stats = self.book.tabs[STATS]
        wanted, stats['formulas'] = stats['formulas'], {1: '#REF!'}
        del self.book.tabs[TAB]
        self.cold_export()
        self.assertEqual(stats['formulas'], wanted)
        self.assertEqual(len(stats['charts']), 2)

    def test_a_stats_tab_from_before_a_new_field_is_not_touched(self):
        """Its titles are in other columns, so new formulas would be wrong."""
        self.export(self.save())
        stats = self.book.tabs[STATS]
        stats['rows'][0].remove('Teleop fuel')
        before = dict(stats['formulas'])
        stats['formulas'][1] = before[1] = '#REF!'
        del self.book.tabs[TAB]
        self.cold_export()
        self.assertEqual(stats['formulas'], before)
        self.assertIn(STATS_KEY, self.book.tabs[TAB]['markers'])

    def test_a_failure_never_drops_the_row_and_is_tried_again(self):
        # The batches: create the tab, color it, add the stats tab, add its charts.
        for failing, colored, has_stats in ((2, False, True), (3, True, False), (4, True, True)):
            with self.subTest(failing=failing):
                self.book.tabs.clear()
                calls = []

                def fail():
                    calls.append(1)
                    if len(calls) == failing:
                        raise http_error(400)

                self.book.before['batchUpdate'] = fail
                self.cold_export()
                del self.book.before['batchUpdate']
                self.assertEqual(len(self.book.rows(TAB)), 2)
                self.assertEqual(STYLE_KEY in self.book.tabs[TAB]['markers'], colored)
                self.assertEqual(STATS in self.book.tabs, has_stats)

                self.cold_export(2)
                self.assertEqual(len(self.book.rows(TAB)), 3)
                self.assertEqual(set(self.book.tabs[TAB]['markers']), {STYLE_KEY, STATS_KEY})
                self.assertEqual(len(self.book.tabs[STATS]['charts']), 2)

    def test_a_warm_instance_tries_a_failed_step_again(self):
        for failing in (2, 3, 4):  # color the tab, add the stats tab, add its charts
            with self.subTest(failing=failing):
                self.book.tabs.clear()
                self.instance = type(self.instance)()
                calls = []

                def fail():
                    calls.append(1)
                    if len(calls) == failing:
                        raise http_error(429)

                self.book.before['batchUpdate'] = fail
                self.export(self.save())
                del self.book.before['batchUpdate']
                self.assertEqual(len(self.book.tabs[TAB]['markers']), 1)

                self.export(self.save(2))
                self.assertEqual(len(self.book.rows(TAB)), 3)
                self.assertEqual(set(self.book.tabs[TAB]['markers']), {STYLE_KEY, STATS_KEY})
                self.assertEqual(len(self.book.tabs[STATS]['charts']), 2)

                self.book.calls.clear()
                self.export(self.save(3))
                self.assertEqual(self.book.calls, ['values.get', 'values.append'])

    def test_a_warm_instance_does_not_repeat_a_step_that_google_refuses(self):
        calls = []

        def fail():
            calls.append(1)
            if len(calls) == 2:
                raise http_error(400)

        self.book.before['batchUpdate'] = fail
        self.export(self.save())
        # The stats tab does not depend on the colors.
        self.assertEqual(set(self.book.tabs[TAB]['markers']), {STATS_KEY})
        self.assertEqual(len(self.book.tabs[STATS]['charts']), 2)
        self.book.calls.clear()
        self.export(self.save(2))
        self.assertEqual(self.book.calls, ['values.get', 'values.append'])

    def test_two_instances_cannot_both_add_the_colors(self):
        self.export(self.save())
        tab = self.book.tabs[TAB]
        rules = len(tab['rules'])
        with self.assertRaises(HttpError):
            self.book.batchUpdate('x', {'requests': event_tab_requests(tab['id'], FRC)}).execute()
        self.assertEqual(len(self.book.tabs[TAB]['rules']), rules)

    def test_an_ftc_event_has_ftc_stats(self):
        self.db.collection('events').document(EVENT).set({'teamId': 't1', 'programType': 'FTC'})
        self.export(self.save(programType='FTC', gameData={}))
        self.assertIn('Teleop tips', self.book.rows(STATS)[0])
        self.assertEqual(len(self.book.tabs[STATS]['charts']), 1)


if __name__ == '__main__':
    unittest.main()
