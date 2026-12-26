"""Tests for services/games.py and scripts/games.py.

Every game file goes through these tests, so a new game needs no new test."""

import copy
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from services import games
from services.games import Catalog, Game, GameError, breaking_changes, check

_SCRIPT = Path(__file__).parents[2] / 'scripts' / 'games.py'
_spec = importlib.util.spec_from_file_location('games_script', _SCRIPT)
script = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(script)


def starter(game_id='frc-2099'):
    return json.loads(script.starter(game_id, 'STARTER'))


def with_starter():
    """The files, plus a new FRC game that is the current one."""
    data = copy.deepcopy(games.bundled().data)
    data['games'].append(starter())
    # Both, so that a new game file does not change what the tests expect.
    data['current'] = {'FRC': 'frc-2099', 'FTC': 'ftc-2026'}
    return data


class TestFiles(unittest.TestCase):

    def test_every_file_is_correct(self):
        self.assertLessEqual({'frc-2026', 'ftc-2026'}, set(games.load_files().games))

    def test_the_app_holds_the_same_games(self):
        """If this fails, run: python scripts/games.py check"""
        self.assertEqual(script.APP_FILE.read_text(encoding='utf-8'),
                         script.app_file(games.load_files()))

    def test_the_script_needs_no_packages(self):
        """On kickoff day, nobody should have to repair a venv."""
        done = subprocess.run([sys.executable, '-S', str(_SCRIPT), 'print'],
                              capture_output=True, text=True, encoding='utf-8')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(json.loads(done.stdout), games.load_files().data)


class TestCheck(unittest.TestCase):

    def problems(self, change):
        data = starter()
        change(data, {f['key']: f for f in data['fields']})
        found = check(data)
        self.assertTrue(found, 'the check let it pass')
        return '\n'.join(found)

    def test_the_starter_is_correct(self):
        for game_id in ('frc-2099', 'ftc-2099'):
            self.assertEqual(check(starter(game_id)), [])

    def test_each_mistake_is_named(self):
        for words, change in (
                ('unknown setting "colour"', lambda g, f: f['auto_scored'].update(colour='red')),
                ('unknown setting "feilds"', lambda g, f: g.update(feilds=[])),
                ('"type" must be', lambda g, f: f['auto_scored'].update(type='number')),
                ('"page" must be', lambda g, f: f['auto_scored'].pop('page')),
                ('"key" needs', lambda g, f: f['auto_scored'].update(key='Auto Scored')),
                ('for every game', lambda g, f: f['auto_leave'].update(key='robot_died')),
                ('key: "auto_leave" is there two', lambda g, f: f['auto_scored'].update(key='auto_leave')),
                ('column: "Leave" is there two', lambda g, f: f['auto_scored'].update(column='Leave')),
                ('column: "Comments" is there two', lambda g, f: f['auto_scored'].update(column='Comments')),
                ('short: "Leave" is there two', lambda g, f: f['auto_scored'].update(short='Leave')),
                ('"label" must', lambda g, f: f['auto_scored'].update(label='say "hi"')),
                ('"label" must', lambda g, f: f['auto_scored'].update(label='=1+1')),
                ('whole number, 0 or more', lambda g, f: f['auto_scored'].update(points=4.5)),
                ('points to each option', lambda g, f: f['endgame_result'].update(points=4)),
                ('needs 2 to 6 options', lambda g, f: f['endgame_result'].update(options=[])),
                ('same value or label', lambda g, f: f['endgame_result']['options'][1].update(value=0)),
                ('start with a letter', lambda g, f: f['endgame_result']['options'][1].update(label='1')),
                ('only a counter has "steps"', lambda g, f: f['auto_leave'].update(steps=True)),
                ('"defense_rating" is missing', lambda g, f: f['defense_rating'].update(key='defence')),
                ('no field has points', lambda g, f: g.update(fields=[
                    f['defense_rating'], f['teleop_missed']])),
                ('no field "nope"', lambda g, f: g.update(summary='{nope}')),
                ('timing.auto', lambda g, f: g['timing'].update(auto='15')),
                ('cannot be longer', lambda g, f: g['timing'].update(endgame=999)),
                ('columnOrder', lambda g, f: g.update(columnOrder=['auto_leave'])),
                ('program', lambda g, f: g.update(program='VEX'))):
            with self.subTest(words):
                self.assertIn(words, self.problems(change))

    def test_junk_is_refused_and_does_not_crash(self):
        for junk in (None, [], 'x', {}, {'fields': [1]}, {'fields': [{}]},
                     {**starter(), 'fields': [{'key': [], 'type': {}, 'page': [], 'label': 1}]}):
            self.assertTrue(check(junk))
            with self.assertRaises(GameError):
                Game(junk)
        for text in (None, '', '{', '[]', '{"format":1}', '{"format":2}', 3):
            with self.assertRaises(GameError):
                games.published(text)


class TestCells(unittest.TestCase):

    def test_each_type(self):
        game = Game(starter())
        at = [c.key for c in game.columns if c.key]

        def cell(key, data):
            return game.cells(data)[at.index(key)]

        for key, value, expected in (
                ('auto_scored', 7, 7), ('auto_leave', True, 'Yes'), ('endgame_result', 2, 'Climb'),
                ('endgame_result', 9, '9'), ('driver_skill', 4.0, 4), ('robot_died', True, 'Yes')):
            self.assertEqual(cell(key, {key: value}), expected)
        self.assertEqual([cell(k, {}) for k in ('auto_scored', 'auto_leave', 'endgame_result', 'driver_skill')],
                         [0, 'No', 'None', ''])
        self.assertEqual(len(game.headers), 6 + len(at) + 4)


class TestResolve(unittest.TestCase):

    def test_which_game_an_event_gets(self):
        catalog = Catalog(with_starter())
        for program, game_id, expected in (
                ('FRC', None, 'frc-2026'), ('FTC', '', 'ftc-2026'),  # from before the game files
                ('FRC', 'frc-2026', 'frc-2026'), ('FRC', 'frc-2099', 'frc-2099'),
                ('FTC', 'frc-2099', 'ftc-2026'), ('FRC', 'ftc-2026', 'frc-2099')):
            self.assertEqual(catalog.resolve(program, game_id).id, expected, (program, game_id))
        with self.assertRaises(GameError):
            catalog.resolve('FRC', 'frc-1999')


class TestBreakingChanges(unittest.TestCase):

    def changes(self, change):
        data = starter()
        change(data['fields'])
        return breaking_changes(Game(starter()), Game(data))

    def test_safe(self):
        def add(fields):
            fields.insert(2, {**fields[1], 'key': 'extra', 'label': 'Extra', 'points': 1})

        for change in (lambda f: None, add, lambda f: f[1].update(points=9, help='new'),
                       lambda f: f[0].update(label='Left', column='Leave'),
                       lambda f: f[6]['options'].append({'value': 3, 'label': 'High', 'points': 20})):
            self.assertEqual(self.changes(change), [])

    def test_unsafe(self):
        for words, change in (
                ('renamed', lambda f: f[1].update(label='Other')),
                ('renamed', lambda f: f.insert(0, f.pop(1))),
                ('gone', lambda f: f.pop(3)),
                ('gone', lambda f: f[3].update(key='other')),
                ('another type', lambda f: f[3].update(type='bool')),
                ('another meaning', lambda f: f[6]['options'][1].update(label='Low'))):
            self.assertIn(words, '\n'.join(self.changes(change)))


class TestPublish(unittest.TestCase):
    """The script against a server that only stores the text."""

    def setUp(self):
        self.live, self.writes = None, 0
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.catalog = Catalog(with_starter())
        for patcher in (patch.object(script, 'request', self.request),
                        patch.object(script, 'APP_FILE', Path(folder.name) / 'app.dart'),
                        patch.object(script, 'load', lambda: self.catalog)):
            patcher.start()
            self.addCleanup(patcher.stop)

    def request(self, method, query='', body=None):
        if method == 'PATCH':
            self.live = body['fields']
            self.writes += 1
        return {'fields': self.live} if self.live else None

    def run_script(self, *args):
        with redirect_stdout(io.StringIO()):
            script.main(args)

    def change(self, edit):
        data = copy.deepcopy(self.catalog.data)
        edit(data)
        self.catalog = Catalog(data)

    def test_publishes_once(self):
        self.run_script('publish', '--yes')
        self.assertEqual(games.published(script.read_live()).data, self.catalog.data)
        self.run_script('publish', '--yes')
        self.assertEqual(self.writes, 1)

    def test_an_unsafe_change_needs_force(self):
        self.run_script('publish', '--yes')
        for edit in (lambda d: d['games'][-1]['fields'][1].update(label='Other'),
                     lambda d: d['legacy'].update(FRC='frc-2099')):
            self.change(edit)
            writes = self.writes
            with self.assertRaises(SystemExit):
                self.run_script('publish', '--yes')
            self.assertEqual(self.writes, writes)
            self.run_script('publish', '--yes', '--force')
            self.assertEqual(self.writes, writes + 1)

    def test_only_the_word_publish_sends_it(self):
        with patch('builtins.input', return_value='y'), self.assertRaises(SystemExit):
            self.run_script('publish')
        self.assertEqual(self.writes, 0)

    def test_replaces_a_published_text_that_is_broken(self):
        for broken in ('{"format": 1}', '[]', '{', ''):
            with self.subTest(broken):
                self.live = {'json': {'stringValue': broken}}
                self.run_script('publish', '--yes')
                self.assertEqual(games.published(script.read_live()).data, self.catalog.data)


class TestNew(unittest.TestCase):

    def test_makes_a_game_that_is_correct_and_current(self):
        with tempfile.TemporaryDirectory(dir=script.ROOT / 'functions') as folder:
            folder = Path(folder)
            for path in games.GAMES_DIR.glob('*.json'):
                (folder / path.name).write_bytes(path.read_bytes())
            with patch.object(games, 'GAMES_DIR', folder), redirect_stdout(io.StringIO()):
                script.main(['new', 'frc-2099', 'THE "NEW" GAME'])
                for bad in ('frc-2099', 'vex-2099', 'frc-20 99'):
                    with self.assertRaises(SystemExit):
                        script.main(['new', bad, 'x'])
            catalog = games.load_files(folder)
            self.assertEqual(catalog.current('FRC').data['name'], 'THE "NEW" GAME')
            self.assertEqual(catalog.resolve('FRC', None).id, 'frc-2026')


if __name__ == '__main__':
    unittest.main()
