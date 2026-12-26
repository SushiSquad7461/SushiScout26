"""The scouting games: what a scout records, and what the sheet shows.

Each game is one file in functions/games. The app reads the same files (see
scripts/games.py), so the form, the exports, and the sheet cannot disagree.
docs/NEW_GAME.md explains the format.

`config/games` in Firestore holds the published copy, and it wins over the files.
So a new game needs no release. This module uses only the standard library,
because scripts/games.py runs it without the venv."""

import json
import math
import re
from pathlib import Path
from typing import Any, Dict, List, NamedTuple, Optional

GAMES_DIR = Path(__file__).resolve().parents[1] / 'games'

# An app that reads another format ignores the published games. Raise it only for
# a change that an old app cannot read, and keep it the same as
# GameCatalog.format in frontend/lib/data/games/game.dart.
FORMAT = 1

PROGRAMS = ('FRC', 'FTC')
PAGES = ('auto', 'teleop', 'endgame')
TYPES = ('counter', 'bool', 'select', 'rating')

# The form records these for every game, so no game file lists them.
STANDARD_KEYS = ('robot_died', 'defense_cause', 'died_at_seconds', 'died_reason')
DEFENSE_KEY = 'defense_rating'
DEFENSE_CAUSE_LABELS = {'broke': 'Robot Broke', 'strategic': 'Strategic'}

_FIRST_HEADERS = ['Timestamp', 'Match ID', 'Match #', 'Team #', 'Alliance', 'Scouter']
_LAST_HEADERS = ['Defense Cause', 'Died At', 'Died Reason', 'Comments']
RATING_LABEL = ' (/5)'

_GAME_KEYS = {'id', 'program', 'name', 'timing', 'summary', 'fields', 'columnOrder'}
_FIELD_KEYS = {'key', 'type', 'page', 'group', 'label', 'help', 'column', 'short', 'points',
               'part', 'steps', 'options'}
# These texts go into formulas and into COUNTIFS conditions. A quote breaks a
# formula, and the other signs have a meaning in a condition.
_TEXT = re.compile(r'[A-Za-z0-9][^"*?~<>=\r\n]{0,39}')
_OPTION = re.compile(r'[A-Za-z][^"*?~<>=\r\n]{0,39}')
MAX_OPTIONS = 6  # sheet_style has this many colors


class GameError(ValueError):
    """A game file, or the published copy, is not usable."""


class Column(NamedTuple):
    header: str
    key: Optional[str]   # None for the columns that every report has
    field: Optional[Dict[str, Any]]


def _whole(value: Any, low: int = 0, high: int = 1000) -> bool:
    return type(value) is int and low <= value <= high


def rating(value: Any) -> Any:
    """A 0-5 rating as a plain number, so the sheet can sort and average it.
    The "/5" scale lives in the column header. A missing rating is a blank
    cell, not 0, so it cannot drag an AVERAGE down."""
    if value is None or value == '':
        return ''
    try:
        number = float(value)
    except (TypeError, ValueError):
        return ''
    if not math.isfinite(number):
        return ''
    return int(number) if number.is_integer() else number


class Game:
    """One checked game. Raises GameError with every problem of the file."""

    def __init__(self, data: Dict[str, Any]):
        problems = check(data)
        if problems:
            raise GameError('\n'.join(problems))
        self.data = data
        self.id: str = data['id']
        self.program: str = data['program']
        self.fields: List[Dict[str, Any]] = data['fields']
        by_key = {field['key']: field for field in self.fields}
        order = data.get('columnOrder') or [*by_key, 'robot_died']
        self.columns = [
            *(Column(header, None, None) for header in _FIRST_HEADERS),
            *(Column('Robot Died', key, None) if key == 'robot_died'
              else Column(header_of(by_key[key]), key, by_key[key]) for key in order),
            *(Column(header, None, None) for header in _LAST_HEADERS),
        ]
        self.headers = [column.header for column in self.columns]

    def header(self, key: str) -> str:
        return next(c.header for c in self.columns if c.key == key)

    def cells(self, game_data: Dict[str, Any]) -> List[Any]:
        """The cells between "Scouter" and "Defense Cause"."""
        return [_field_cell(column, game_data) for column in self.columns if column.key]


def _field_cell(column: Column, game_data: Dict[str, Any]) -> Any:
    value, field = game_data.get(column.key), column.field
    if field is None or field['type'] == 'bool':
        return 'Yes' if value else 'No'
    if field['type'] == 'rating':
        return rating(value)
    if field['type'] == 'select':
        if value is None:
            return field['options'][0]['label']
        return next((o['label'] for o in field['options'] if o['value'] == value), str(value))
    return 0 if value is None else value


def header_of(field: Dict[str, Any]) -> str:
    """The column of a field in the sheet and in the exports."""
    return field.get('column', field['label']) + (RATING_LABEL if field['type'] == 'rating' else '')


def short_of(field: Dict[str, Any]) -> str:
    """The name of a field in the stats tab."""
    return field.get('short', field['label'])


def scores(field: Dict[str, Any]) -> bool:
    return 'points' in field or any(o.get('points') for o in field.get('options', []))


# --- Checks -------------------------------------------------------------------

def check(data: Any) -> List[str]:
    """Every problem of a game, in words that say how to fix it."""
    if not isinstance(data, dict):
        return ['a game must be a JSON object']
    problems: List[str] = []

    def need(ok: Any, problem: str) -> bool:
        if not ok:
            problems.append(problem)
        return bool(ok)

    def known(where: str, found: Dict[str, Any], names: set):
        for name in sorted(set(found) - names):
            need(False, f'{where}: unknown setting "{name}". Is it a typo?')

    known('game', data, _GAME_KEYS)
    program = data.get('program')
    need(program in PROGRAMS, 'program: must be "FRC" or "FTC"')
    need(isinstance(data.get('id'), str) and re.fullmatch(r'[a-z0-9-]{1,32}', data['id']),
         'id: use small letters, digits and "-", for example "frc-2027"')
    need(isinstance(data.get('name'), str) and data['name'].strip(), 'name: is empty')

    timing = data.get('timing')
    if need(isinstance(timing, dict), 'timing: is missing'):
        known('timing', timing, {'auto', 'transition', 'teleop', 'endgame'})
        for part in ('auto', 'teleop', 'transition', 'endgame'):
            need(_whole(timing.get(part), 1 if part in ('auto', 'teleop') else 0),
                 f'timing.{part}: must be a whole number of seconds')
        if not problems:
            need(timing['endgame'] <= timing['teleop'],
                 'timing.endgame: is a part of teleop, so it cannot be longer')

    fields = data.get('fields')
    if not need(isinstance(fields, list) and fields and all(isinstance(f, dict) for f in fields),
                'fields: must be a list of fields'):
        return problems

    for number, field in enumerate(fields, start=1):
        where = f'field {number} ({field.get("key", "no key")})'
        known(where, field, _FIELD_KEYS)
        key, kind = field.get('key'), field.get('type')
        need(isinstance(key, str) and re.fullmatch(r'[a-z][a-z0-9_]{0,39}', key),
             f'{where}: "key" needs small letters, digits and "_", for example "auto_coral"')
        need(key not in (*STANDARD_KEYS, 'comments'),
             f'{where}: the form has this one for every game. Remove it')
        need(kind in TYPES, f'{where}: "type" must be one of {", ".join(TYPES)}')
        need(field.get('page') in PAGES, f'{where}: "page" must be one of {", ".join(PAGES)}')
        for name in ('label', 'column', 'short', 'part', 'group'):
            if name == 'label' or name in field:
                need(isinstance(field.get(name), str) and _TEXT.fullmatch(field[name]),
                     f'{where}: "{name}" must start with a letter or a digit, have at most 40 '
                     'characters, and none of these: " * ? ~ < > =')
        need(isinstance(field.get('help', ''), str), f'{where}: "help" must be text')
        need(isinstance(field.get('steps', False), bool), f'{where}: "steps" must be true or false')
        need('steps' not in field or kind == 'counter', f'{where}: only a counter has "steps"')
        if 'points' in field:
            need(kind in ('counter', 'bool'), f'{where}: only a counter or a bool has "points". '
                 'For a select, give points to each option')
            # A formula with 4.5 fails in a sheet with a European locale.
            need(_whole(field['points']), f'{where}: "points" must be a whole number, 0 or more')
        if kind == 'select':
            problems += _check_options(where, field.get('options'))
        else:
            need('options' not in field, f'{where}: only a select has "options"')
    if problems:
        return problems

    keys = [field['key'] for field in fields]
    need(any(f['key'] == DEFENSE_KEY and f['type'] == 'rating' for f in fields),
         f'fields: "{DEFENSE_KEY}" is missing. The form asks for a cause of defense under it')
    need(any(map(scores, fields)), 'fields: no field has points, so the stats tab cannot rank the teams')
    for name, values in (
            ('key', keys),
            ('short', [short_of(f) for f in fields]),
            ('column', [*_FIRST_HEADERS, 'Robot Died', *_LAST_HEADERS,
                        *(header_of(f).replace(RATING_LABEL, '') for f in fields)])):
        seen = set()
        for value in values:
            need(value.lower() not in seen, f'{name}: "{value}" is there two times')
            seen.add(value.lower())

    order = data.get('columnOrder')
    if order is not None:
        need(isinstance(order, list) and sorted(map(str, order)) == sorted([*keys, 'robot_died']),
             'columnOrder: must name each field and "robot_died" one time. Or remove it, and the '
             'columns get the order of the fields')
    summary = data.get('summary')
    if need(isinstance(summary, str) and summary, 'summary: is missing. Example: "auto {auto_coral}"'):
        for name in re.findall(r'\{(.*?)\}', summary):
            need(name in keys, f'summary: there is no field "{name}"')
    return problems


def _check_options(where: str, options: Any) -> List[str]:
    if not isinstance(options, list) or not 2 <= len(options) <= MAX_OPTIONS:
        return [f'{where}: a select needs 2 to {MAX_OPTIONS} options']
    problems = []
    for option in options:
        if not isinstance(option, dict) or set(option) - {'value', 'label', 'points'}:
            problems.append(f'{where}: an option has only "value", "label" and "points"')
        elif not _whole(option.get('value')) or not _whole(option.get('points', 0)):
            problems.append(f'{where}: "value" and "points" of an option must be whole numbers')
        elif not isinstance(option.get('label'), str) or not _OPTION.fullmatch(option['label']):
            problems.append(f'{where}: the label of an option must start with a letter, have at most '
                            '40 characters, and none of these: " * ? ~ < > =')
    if not problems and (len({o['value'] for o in options}) < len(options)
                         or len({o['label'].lower() for o in options}) < len(options)):
        problems.append(f'{where}: two options have the same value or label')
    return problems


def breaking_changes(old: Game, new: Game) -> List[str]:
    """Changes that put wrong data in a sheet, or wrong labels on stored reports.

    The export can add a column to a tab. It cannot rename, move, or remove one,
    and it writes a row by position."""
    problems = []
    rest = iter(new.headers)
    if not all(header in rest for header in old.headers):
        problems.append('a sheet column was renamed, moved or removed')
    fields = {field['key']: field for field in new.fields}
    for field in old.fields:
        key, now = field['key'], fields.get(field['key'])
        if now is None:
            problems.append(f'the field "{key}" is gone')
        elif now['type'] != field['type']:
            problems.append(f'the field "{key}" has another type')
        elif now['type'] == 'select':
            labels = {o['value']: o['label'] for o in now['options']}
            if any(labels.get(o['value']) != o['label'] for o in field['options']):
                problems.append(f'an option of "{key}" has another meaning, or is gone')
    return problems


# --- The catalog --------------------------------------------------------------

class Catalog:
    """Every game that we know, and the one that new events get."""

    def __init__(self, data: Dict[str, Any]):
        if not isinstance(data, dict) or data.get('format') != FORMAT:
            raise GameError(f'the catalog does not have format {FORMAT}')
        self.data = data
        self.games: Dict[str, Game] = {}
        for item in data.get('games') or []:
            try:
                game = Game(item)
            except GameError as e:
                name = item.get('id') if isinstance(item, dict) else item
                raise GameError(f'{name}:\n{e}') from e
            if game.id in self.games:
                raise GameError(f'two games have the id {game.id}')
            self.games[game.id] = game
        for role in ('current', 'legacy'):
            for program in PROGRAMS:
                game = self.games.get((data.get(role) or {}).get(program))
                if game is None or game.program != program:
                    raise GameError(f'{role}: names no {program} game')

    def current(self, program: str) -> Game:
        return self._role('current', program)

    def _role(self, role: str, program: str) -> Game:
        return self.games[self.data[role]['FTC' if program == 'FTC' else 'FRC']]

    def resolve(self, program: str, game_id: Optional[str]) -> Game:
        """The game of an event. An event from before the game files has no id.

        Raises GameError for an id that we do not know: a guess would put the
        numbers under the wrong headers."""
        if not game_id:
            return self._role('legacy', program)
        game = self.games.get(game_id)
        if game is None:
            raise GameError(f'the game {game_id!r} is not published')
        # An admin corrected the program of the event.
        return game if game.program == program else self.current(program)

    def to_json(self) -> str:
        return json.dumps(self.data, ensure_ascii=False, separators=(',', ':'))


def load_files(directory: Path = GAMES_DIR) -> Catalog:
    """The catalog from the files of this repository."""
    def read(path):
        try:
            return json.loads(path.read_text(encoding='utf-8'))
        except ValueError as e:
            raise GameError(f'{path.name} is not valid JSON: {e}') from e

    roles = read(directory / 'catalog.json')
    paths = sorted(p for p in directory.glob('*.json') if p.name != 'catalog.json')
    games = [read(path) for path in paths]
    for path, game in zip(paths, games):
        if isinstance(game, dict) and game.get('id') != path.stem:
            raise GameError(f'{path.name}: the id must be the same as the file name, "{path.stem}"')
    return Catalog({'format': FORMAT, **roles, 'games': games})


_files: Optional[Catalog] = None


def bundled() -> Catalog:
    global _files
    if _files is None:
        _files = load_files()
    return _files


def published(text: Any) -> Catalog:
    """The catalog from the `json` field of config/games."""
    try:
        return Catalog(json.loads(text))
    except (TypeError, ValueError) as e:
        raise e if isinstance(e, GameError) else GameError('config/games holds no valid JSON') from e
