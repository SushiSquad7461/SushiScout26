"""The look of a team's sheet: the colors of an event tab, and its stats tab.

Everything here only builds requests for spreadsheets.batchUpdate. The calls are
in sheets_service.py. The stats tab holds formulas, so it follows the event tab
without another API call.

Rules for the formulas:
- Reference whole columns ('evt'!G:G). A row that is inserted under the header
  moves the start of a range like G2:G, and that row is then not counted.
- Separate arguments with ";". A sheet with a European locale rejects ",".
  Such a locale also rejects 4.5, so write 9/2."""

import re
import zlib
from typing import Any, Dict, List, Optional, Tuple

from services.games import (
    DEFENSE_KEY, MAX_OPTIONS, RATING_LABEL, Column, Game, header_of, scores, short_of)

# Markers on a tab, so that each step runs once. They do not show in the sheet.
STYLE_KEY = 'sushiscout.style'       # on an event tab: it has our colors
STATS_KEY = 'sushiscout.stats'       # on an event tab: it had its stats tab
STATS_TAB_KEY = 'sushiscout.statsTab'  # on a stats tab: we made it

TEAM_ROWS = 80     # the rows of the stats tab that hold formulas
CHART_TEAMS = 24   # the range of a chart is fixed

# (fill, text, bold). A gradient cannot set the text color, and black text on dark
# red is not readable. So each rating has its own rule. The green leans to teal:
# color-blind people cannot tell a plain dark green from a dark red.
_COLORS = {
    'died': ('#c5221f', '#ffffff', True),
    'alive': ('#eef7f5', '#00695c', False),
    'rating 0': ('#e8eaed', '#5f6368', False),
    'rating 1': ('#a50e0e', '#ffffff', True),
    'rating 2': ('#f28b82', '#202124', False),
    'rating 3': ('#fde293', '#202124', False),
    'rating 4': ('#a1d9ca', '#202124', False),
    'rating 5': ('#00695c', '#ffffff', True),
    'yes': ('#b4dfd3', '#004d40', False),
    'no': ('#fce8e6', '#a50e0e', False),
    # The options of a select, from the worst to the best (_option_colors).
    'option 0': ('#fce8e6', '#a50e0e', False),
    'option 1': ('#eef7f5', '#004d40', False),
    'option 2': ('#dcf0ea', '#004d40', False),
    'option 3': ('#a1d9ca', '#202124', False),
    'option 4': ('#1f7a68', '#ffffff', False),
    'option 5': ('#00695c', '#ffffff', True),
    'Red': ('#f4c7c3', '#8c1d18', True),
    'Blue': ('#c6dafc', '#0b3d91', True),
    'dead row': ('#f4b4ae', '#3c0a07', False),
}
_AMOUNT_LOW, _AMOUNT_HIGH = '#ffffff', '#7cc7b8'

# The header color names the part of the match. (fill, text)
_GROUPS = {
    'info': ('#3c4043', '#ffffff'),
    'auto': ('#5b2c83', '#ffffff'),
    'teleop': ('#174ea6', '#ffffff'),
    'rating': ('#f9ab00', '#202124'),
    'ability': ('#00606b', '#ffffff'),
    'trouble': ('#a50e0e', '#ffffff'),
    'notes': ('#5f6368', '#ffffff'),
}
# The columns that every game has: header -> (group, width).
_COLUMNS = {
    'Timestamp': ('info', 130), 'Match ID': ('info', 100), 'Match #': ('info', 52),
    'Team #': ('info', 58), 'Alliance': ('info', 62), 'Scouter': ('info', 72),
    'Robot Died': ('trouble', 58), 'Defense Cause': ('rating', 92),
    'Died At': ('trouble', 52), 'Died Reason': ('trouble', 130), 'Comments': ('notes', 250),
}
_WIDTHS = {'counter': 66, 'bool': 68, 'select': 80, 'rating': 76}

# Chart colors. The auto parts are purple, and the others are blue and green.
_AUTO_PARTS = ('#b39ddb', '#6a3d9a', '#d1c4e9', '#4a148c')
_OTHER_PARTS = ('#2a6fdb', '#8ab4f8', '#0b3d91', '#c6dafc', '#00838f', '#80cbc4')
_OPTION_PARTS = ('#d9665c', '#b9ded6', '#72bcab', '#2a8c79', '#14705f', '#00574b')

_LEFT_ALIGNED = {'Timestamp', 'Scouter', 'Died Reason', 'Comments'}
_WRAPPED = {'Died Reason', 'Comments'}
# Kept for row identity, not for reading: _row_keys reads it, so do not remove it.
_HIDDEN = {'Match ID'}

_LOOK_FIELDS = ('userEnteredFormat(backgroundColor,textFormat,horizontalAlignment,'
                'verticalAlignment,wrapStrategy)')


def _look(column: Column) -> Tuple[str, int]:
    """The (group, width) of a column of an event tab."""
    field = column.field
    if field is None:
        return _COLUMNS[column.header]
    if field['type'] == 'rating':
        group = 'rating'
    elif field['type'] == 'bool' and not scores(field):
        group = 'ability'
    else:
        group = 'auto' if field['page'] == 'auto' else 'teleop'
    return group, _WIDTHS[field['type']]


def _option_colors(count: int) -> List[int]:
    """Which of the colors the options get. The first and the last option always
    get the first and the last color."""
    last = MAX_OPTIONS - 1
    return {2: [0, last], 3: [0, 3, last], 4: [0, 2, 3, last],
            5: [0, 2, 3, 4, last]}.get(count, list(range(MAX_OPTIONS)))


def col_letter(n: int) -> str:
    """Convert 1-based column number to letter (1='A', 26='Z', 27='AA')."""
    result = ''
    while n > 0:
        n, remainder = divmod(n - 1, 26)
        result = chr(65 + remainder) + result
    return result


def quoted(tab: str) -> str:
    """A tab name for a range or a formula. A quote in the name must be doubled."""
    return "'" + tab.replace("'", "''") + "'"


def stats_title(tab: str) -> str:
    """An event code has no space in it, so no event tab can have this name."""
    return f'{tab} Stats'


def marker(sheet_id: int, key: str) -> Dict[str, Any]:
    """A request that marks a tab. The id is always the same for a tab and a key.
    The API rejects a second one, and the whole batch with it, so two function
    instances cannot both add their rules."""
    return {'createDeveloperMetadata': {'developerMetadata': {
        'metadataId': (zlib.crc32(f'{key}/{sheet_id}'.encode()) & 0x7fffffff) or 1,
        'metadataKey': key, 'metadataValue': '1', 'visibility': 'DOCUMENT',
        'location': {'sheetId': sheet_id},
    }}}


# --- Small parts --------------------------------------------------------------

def _rgb(color: str) -> Dict[str, float]:
    return {name: round(int(color[i:i + 2], 16) / 255, 4)
            for name, i in (('red', 1), ('green', 3), ('blue', 5))}


def _format(fill: str, text: str, bold: bool = False, italic: bool = False) -> Dict[str, Any]:
    style = {'foregroundColor': _rgb(text)}
    if bold:
        style['bold'] = True
    if italic:
        style['italic'] = True
    return {'backgroundColor': _rgb(fill), 'textFormat': style}


def _cells(sheet_id: int, column: int, end_column: Optional[int] = None,
           start_row: int = 0, end_row: Optional[int] = None) -> Dict[str, int]:
    cells = {'sheetId': sheet_id, 'startColumnIndex': column,
             'endColumnIndex': end_column or column + 1, 'startRowIndex': start_row}
    return cells if end_row is None else {**cells, 'endRowIndex': end_row}


def _header(cells: Dict[str, int], group: str) -> Dict[str, Any]:
    return {'repeatCell': {
        'range': cells,
        'cell': {'userEnteredFormat': {
            **_format(*_GROUPS[group], bold=True), 'horizontalAlignment': 'CENTER',
            'verticalAlignment': 'MIDDLE', 'wrapStrategy': 'WRAP'}},
        'fields': _LOOK_FIELDS,
    }}


def _header_height(sheet_id: int, pixels: int) -> Dict[str, Any]:
    return {'updateDimensionProperties': {
        'range': {'sheetId': sheet_id, 'dimension': 'ROWS', 'startIndex': 0, 'endIndex': 1},
        'properties': {'pixelSize': pixels}, 'fields': 'pixelSize'}}


def _width(sheet_id: int, column: int, pixels: int, hidden: bool = False) -> Dict[str, Any]:
    return {'updateDimensionProperties': {
        'range': {'sheetId': sheet_id, 'dimension': 'COLUMNS',
                  'startIndex': column, 'endIndex': column + 1},
        'properties': {'pixelSize': pixels, 'hiddenByUser': hidden},
        'fields': 'pixelSize,hiddenByUser'}}


def _line(color: str) -> Dict[str, Any]:
    return {'style': 'SOLID_MEDIUM', 'colorStyle': {'rgbColor': _rgb(color)}}


class _Rules:
    """Conditional format rules. The first one that matches a cell wins."""

    def __init__(self, first_index: int = 0):
        self.next, self.requests = first_index, []

    def _add(self, ranges, rule):
        self.requests.append({'addConditionalFormatRule': {
            'index': self.next, 'rule': {'ranges': ranges, **rule}}})
        self.next += 1

    def when(self, ranges, condition: str, value: str, style):
        self._add(ranges, {'booleanRule': {
            'condition': {'type': condition, 'values': [{'userEnteredValue': value}]},
            'format': _format(*_COLORS[style]) if isinstance(style, str) else style}})

    def amount(self, ranges, full: Optional[str] = None):
        """White at 0, and teal at `full` or at the highest value."""
        top = {'type': 'NUMBER', 'value': full} if full else {'type': 'MAX'}
        self._add(ranges, {'gradientRule': {
            'minpoint': {'colorStyle': {'rgbColor': _rgb(_AMOUNT_LOW)}, 'type': 'NUMBER', 'value': '0'},
            'maxpoint': {'colorStyle': {'rgbColor': _rgb(_AMOUNT_HIGH)}, **top}}})


# --- Event tab ----------------------------------------------------------------

def _is_old_rule(rule: Dict[str, Any]) -> bool:
    """True for one of the three rules that the app added before this design. A
    rule that a team made stays, even with the same formula in another color."""
    boolean = rule.get('booleanRule') or {}
    values = (boolean.get('condition') or {}).get('values') or [{}]
    match = re.fullmatch(r'=\$[A-Z]+\d+="Yes"|=LOWER\(\$[A-Z]+\d+\)="(red|blue)"',
                         values[0].get('userEnteredValue') or '')
    if not match:
        return False
    fill = (boolean.get('format') or {}).get('backgroundColor') or {}
    old = (0.788, 0.855, 0.973) if match[1] == 'blue' else (0.957, 0.780, 0.765)
    return all(abs(fill.get(name, 0) - value) < 0.01
               for name, value in zip(('red', 'green', 'blue'), old))


def event_tab_requests(sheet_id: int, game: Game,
                       tab: Optional[Dict[str, Any]] = None) -> List[Dict[str, Any]]:
    """Format an event tab. This never writes a cell value.

    `tab` is what the API says about a tab that already exists. Its own banding,
    filter, and rules stay. The rules of the team come first, so they win. A fill
    that a person gave to a cell in our columns goes away."""
    tab = tab or {}
    headers = game.headers
    looks = [_look(column) for column in game.columns]
    n = len(headers)
    requests = [
        {'updateSheetProperties': {
            'properties': {
                'sheetId': sheet_id,
                'gridProperties': {'frozenRowCount': 1, 'frozenColumnCount': headers.index('Team #') + 1},
                'tabColorStyle': {'rgbColor': _rgb(_GROUPS['info'][0])},
            },
            'fields': 'gridProperties.frozenRowCount,gridProperties.frozenColumnCount,tabColorStyle',
        }},
        _header_height(sheet_id, 52),
        # Thin white gaps between the cells, so that the colors do not run together.
        {'updateBorders': {'range': _cells(sheet_id, 0, n, 1),
                           'innerHorizontal': _line('#ffffff'), 'innerVertical': _line('#ffffff')}},
    ]
    for i, header in enumerate(headers):
        group, width = looks[i]
        requests += [_header(_cells(sheet_id, i, end_row=1), group),
                     _width(sheet_id, i, width, header in _HIDDEN)]
        look = {'horizontalAlignment': 'LEFT' if header in _LEFT_ALIGNED else 'CENTER',
                'verticalAlignment': 'MIDDLE',
                'wrapStrategy': 'WRAP' if header in _WRAPPED else 'CLIP'}
        if header == 'Team #':
            look['textFormat'] = {'bold': True}
        requests.append({'repeatCell': {
            'range': _cells(sheet_id, i, start_row=1), 'cell': {'userEnteredFormat': look},
            # This also clears the fill and the text color. In an old tab, the
            # rows have the look of the header (see the append in _sync_rows).
            'fields': _LOOK_FIELDS}})
        if i and group != looks[i - 1][0]:
            requests.append({'updateBorders': {'range': _cells(sheet_id, i), 'left': _line('#5f6368')}})

    if not tab.get('bandedRanges'):
        requests.append({'addBanding': {'bandedRange': {
            'range': _cells(sheet_id, 0, n, 1),
            'rowProperties': {'firstBandColor': _rgb('#ffffff'), 'secondBandColor': _rgb('#f4f5f6')}}}})
    if not tab.get('basicFilter'):
        requests.append({'setBasicFilter': {'filter': {'range': _cells(sheet_id, 0, n)}}})

    current = tab.get('conditionalFormats', [])
    old = [i for i, rule in enumerate(current) if _is_old_rule(rule)]
    requests += [{'deleteConditionalFormatRule': {'sheetId': sheet_id, 'index': i}}
                 for i in reversed(old)]
    requests += _event_rules(sheet_id, game, len(current) - len(old))
    return requests + [marker(sheet_id, STYLE_KEY)]


def _event_rules(sheet_id: int, game: Game, first_index: int) -> List[Dict[str, Any]]:
    # The ranges start at the header row, so a row that is inserted under it stays
    # inside them. No header text matches a rule.
    rules = _Rules(first_index)
    headers = game.headers

    def columns(wanted):
        return [_cells(sheet_id, i) for i, header in enumerate(headers) if header in wanted]

    def of_type(kind):
        return [header_of(field) for field in game.fields if field['type'] == kind]

    rules.when(columns({'Robot Died'}), 'TEXT_EQ', 'Yes', 'died')
    rules.when(columns({'Robot Died'}), 'TEXT_EQ', 'No', 'alive')
    ratings = [header for header in headers if RATING_LABEL in header]
    for header in ratings:
        # NUMBER_EQ 0 could also match an empty cell.
        cell = f'{col_letter(headers.index(header) + 1)}1'
        rules.when(columns({header}), 'CUSTOM_FORMULA', f'=AND(ISNUMBER({cell});{cell}=0)', 'rating 0')
    for value in range(1, 6):
        rules.when(columns(ratings), 'NUMBER_EQ', str(value), f'rating {value}')
    # "Robot Died" is not here, because its "Yes" is bad.
    if yes_no := columns(of_type('bool')):
        rules.when(yes_no, 'TEXT_EQ', 'Yes', 'yes')
        rules.when(yes_no, 'TEXT_EQ', 'No', 'no')
    for field in game.fields:
        for option, color in zip(field.get('options', []),
                                 _option_colors(len(field.get('options', [])))):
            rules.when(columns({header_of(field)}), 'TEXT_EQ', option['label'], f'option {color}')
    for alliance in ('Red', 'Blue'):
        rules.when(columns({'Alliance'}), 'TEXT_EQ', alliance, alliance)
    for column in columns(of_type('counter')):  # one rule each, because each has its own highest value
        rules.amount([column])
    # The last rule, so it fills only the cells that no other rule claimed.
    rules.when([_cells(sheet_id, 0, len(headers))], 'CUSTOM_FORMULA',
               f'=${col_letter(headers.index("Robot Died") + 1)}1="Yes"', 'dead row')
    return rules.requests


# --- Stats tab ----------------------------------------------------------------

# One visible column: (title, group, formula, number format, color, width).
_Column = Tuple[str, str, Optional[str], Optional[str], Optional[str], int]
_CHART_ROWS = 17  # the height of a chart


def _first_helper(table) -> int:
    """The first hidden column. The charts start in the gap in front of it."""
    return max(17, len(table) + 1)


def _stats_columns(tab: str, game: Game):
    """The table, the hidden helper columns, the first formula, and the charts.

    A helper is (title, formula). A chart is (title, axis title, [(column, color)])."""
    headers = game.headers

    def source(header):
        letter = col_letter(headers.index(header) + 1)
        return f'{quoted(tab)}!{letter}:{letter}'

    team = source('Team #')

    def row(formula):  # blank below the last team
        return f'=IF($B2="";"";{formula})'

    def count(header, value, who='$B2'):
        return f'COUNTIFS({team};{who};{source(header)};{value})'

    def yes(header, who='$B2'):
        return count(header, '"Yes"', who)

    def share(header):
        return row(f'{yes(header)}/$C2')

    def mean(header):
        return row(f'IFERROR(AVERAGEIF({team};$B2;{source(header)});0)')

    def rating(header):  # 0 means "not rated"
        cells = source(header)
        return row(f'IFERROR(AVERAGEIFS({cells};{team};$B2;{cells};">0");"–")')

    def points_of(field, who):
        """All the points that a team got with a field."""
        header = header_of(field)
        if field['type'] == 'select':
            return '+'.join(f'{o["points"]}*' + count(header, f'"{o["label"]}"', who)
                            for o in field['options'] if o.get('points'))
        times = f'{field["points"]}*' if field['points'] != 1 else ''
        amount = yes(header, who) if field['type'] == 'bool' else f'SUMIF({team};{who};{source(header)})'
        return times + amount

    # The points come from the game file.
    scoring = [field for field in game.fields if scores(field)]
    points = '+'.join(points_of(field, 'x') for field in scoring)
    phases: List[_Column] = []
    parts: Dict[str, List[str]] = {}  # title -> the points of each field, per match
    in_auto = set()
    for field in game.fields:
        kind, title = field['type'], short_of(field)
        if not scores(field) and kind != 'counter':
            continue
        if kind == 'counter':
            formula, number, color = mean(header_of(field)), '0.0', 'amount'
        elif kind == 'bool':
            formula, number, color = share(header_of(field)), '0%', 'share'
        else:
            formula, number, color = row(f'({points_of(field, "$B2")})/$C2'), '0.0', 'amount'
        phases.append((title, 'auto' if field['page'] == 'auto' else 'teleop',
                       formula, number, color, 62))
        if scores(field):
            cell = f'{col_letter(4 + len(phases))}2'  # the table starts with 4 other columns
            times = field.get('points', 1)
            part = field.get('part', title)
            parts.setdefault(part, []).append(cell if times == 1 else f'{times}*{cell}')
            if field['page'] == 'auto':
                in_auto.add(part)

    ratings = [field for field in game.fields if field['type'] == 'rating' and field['key'] != DEFENSE_KEY]
    rated = [(header_of(field), f'{short_of(field)} /5') for field in ratings]
    defense = game.header(DEFENSE_KEY)
    abilities = [(header_of(field), short_of(field)) for field in game.fields
                 if field['type'] == 'bool' and not scores(field)]
    selects = [field for field in scoring if field['type'] == 'select']

    helpers = [('Label', row('TO_TEXT($B2)'))]  # a chart draws a number as a position
    helpers += [(title, row('+'.join(cells))) for title, cells in parts.items()]
    levels = {}  # field -> its options, the best one first, as (helper number, color)
    for field in selects:
        options = list(zip(field['options'], _option_colors(len(field['options']))))[::-1]
        levels[field['key']] = [(len(helpers) + i, _OPTION_PARTS[color])
                                for i, (_, color) in enumerate(options)]
        helpers += [(option['label'], row(count(header_of(field), f'"{option["label"]}"')))
                    for option, _ in options]
    helpers += [('n ' + title, row(count(header, '">0"'))) for header, title in rated]

    # An ability counts when the team showed it in half of its matches or more.
    can_do = ';'.join(f'IF(2*{yes(header)}>=$C2;"{word}";"")' for header, word in abilities) or '""'
    # The table comes first, because its width decides where the helpers are.
    width = 4 + len(phases) + len(rated) + 4
    first_helper = _first_helper(range(width))
    points_sum = '+'.join(f'{col_letter(first_helper + 2 + i)}2' for i in range(len(parts)))
    table: List[_Column] = [
        ('#', 'info', row('ROW()-1'), None, None, 40),
        ('Team', 'info', None, None, None, 60),
        ('Matches', 'info', row(f'COUNTIF({team};$B2)'), None, None, 62),
        ('Est. points', 'info', row(points_sum), '0.0', 'amount', 70),
        *phases,
        *((title, 'rating', rating(header), '0.0', 'rating', 62) for header, title in rated),
        ('Defense /5', 'rating', rating(defense), '0.0', 'rating', 64),
        ('def. n', 'rating', row(count(defense, '">0"')), None, None, 46),
        ('Deaths', 'trouble', row(yes('Robot Died')), None, 'deaths', 56),
        ('Can do (half of matches or more)', 'ability',
         row(f'TEXTJOIN(" · ";TRUE;{can_do})'), None, None, 236),
    ]
    teams = (f'=IFERROR(LET(t;UNIQUE(FILTER({team};ISNUMBER({team})));'
             # Only TEAM_ROWS rows have formulas, and a list that is longer than
             # the tab is an error instead of a list.
             f'ARRAY_CONSTRAIN(SORT(t;MAP(t;LAMBDA(x;({points})/COUNTIF({team};x)));FALSE)'
             f';{TEAM_ROWS};1));"")')
    autos = iter(_AUTO_PARTS[1:] if len(in_auto) == 1 else _AUTO_PARTS * len(parts))
    others = iter(_OTHER_PARTS * len(parts))
    charts = [(f'Estimated points per match (top {CHART_TEAMS})', 'points',
               [(first_helper + 1 + i, next(autos if title in in_auto else others))
                for i, title in enumerate(parts)])]
    for field in selects:
        charts.append((f'{header_of(field)}, same teams', 'matches',
                       [(first_helper + number, color) for number, color in levels[field['key']]]))
    assert len(table) == width
    return table, helpers, teams, charts


def stats_titles(tab: str, game: Game) -> List[str]:
    """The first row of the stats tab. It shows which layout the tab has."""
    table, helpers, _, _ = _stats_columns(tab, game)
    return ([column[0] for column in table] + [''] * (_first_helper(table) - len(table))
            + [title for title, _ in helpers])


def stats_formula_requests(sheet_id: int, tab: str, game: Game) -> List[Dict[str, Any]]:
    """Write the formulas. This also repairs a stats tab whose event tab was
    deleted and made again: its formulas then say #REF!."""
    table, helpers, teams, _ = _stats_columns(tab, game)
    formulas = [(i, column[2]) for i, column in enumerate(table) if column[2]]
    formulas += [(_first_helper(table) + i, formula) for i, (_, formula) in enumerate(helpers)]
    return [{'updateCells': {
        'start': {'sheetId': sheet_id, 'rowIndex': 1, 'columnIndex': 1},
        'rows': [{'values': [{'userEnteredValue': {'formulaValue': teams}}]}],
        'fields': 'userEnteredValue',
    }}] + [{'repeatCell': {
        'range': _cells(sheet_id, i, start_row=1, end_row=1 + TEAM_ROWS),
        'cell': {'userEnteredValue': {'formulaValue': formula}}, 'fields': 'userEnteredValue',
    }} for i, formula in formulas]


def stats_tab_requests(sheet_id: int, tab: str, game: Game,
                       index: Optional[int] = None) -> List[Dict[str, Any]]:
    """Create the stats tab of an event: a row per team, best first."""
    table, helpers, _, _ = _stats_columns(tab, game)
    end_row = 1 + TEAM_ROWS
    first_helper = _first_helper(table)
    properties = {
        'sheetId': sheet_id, 'title': stats_title(tab),
        'gridProperties': {'rowCount': 100, 'columnCount': max(40, first_helper + len(helpers)),
                           'frozenRowCount': 1, 'frozenColumnCount': 2},
        'tabColorStyle': {'rgbColor': _rgb('#00695c')},
    }
    if index is not None:
        properties['index'] = index
    titles = stats_titles(tab, game)
    requests = [
        {'addSheet': {'properties': properties}},
        {'updateCells': {
            'start': {'sheetId': sheet_id, 'rowIndex': 0, 'columnIndex': 0},
            'rows': [{'values': [{'userEnteredValue': {'stringValue': t}} for t in titles]}],
            'fields': 'userEnteredValue'}},
        _header_height(sheet_id, 40),
        *stats_formula_requests(sheet_id, tab, game),
        {'updateBorders': {'range': _cells(sheet_id, 0, len(table), 1, end_row),
                           'innerHorizontal': _line('#ffffff'), 'innerVertical': _line('#ffffff')}},
        _width(sheet_id, len(table), 24),
        *(_width(sheet_id, first_helper + i, 60, hidden=True) for i in range(len(helpers))),
    ]
    for i, (title, group, _, number, _, width) in enumerate(table):
        look: Dict[str, Any] = {'horizontalAlignment': 'LEFT' if group == 'ability' else 'CENTER',
                                'verticalAlignment': 'MIDDLE'}
        fields = 'horizontalAlignment,verticalAlignment'
        if title == 'Team':
            look['textFormat'] = {'bold': True}
            fields += ',textFormat.bold'
        if number:
            look['numberFormat'] = {'type': 'PERCENT' if '%' in number else 'NUMBER', 'pattern': number}
            fields += ',numberFormat'
        requests += [_header(_cells(sheet_id, i, end_row=1), group), _width(sheet_id, i, width),
                     {'repeatCell': {'range': _cells(sheet_id, i, start_row=1, end_row=end_row),
                                     'cell': {'userEnteredFormat': look},
                                     'fields': f'userEnteredFormat({fields})'}}]
    requests += _stats_rules(sheet_id, table, helpers)
    return requests + [marker(sheet_id, STATS_TAB_KEY)]


def stats_chart_requests(sheet_id: int, tab: str, game: Game) -> List[Dict[str, Any]]:
    """Add the charts to a stats tab.

    Send these after the batch that writes the formulas, and only when the event
    tab holds a report. If a chart has no numbers when it is made, Google accepts
    it but drops its colors and an axis title."""
    table, _, _, charts = _stats_columns(tab, game)
    return [_chart(sheet_id, title, axis, series, i * _CHART_ROWS, _first_helper(table))
            for i, (title, axis, series) in enumerate(charts)]


def _stats_rules(sheet_id: int, table: List[_Column], helpers) -> List[Dict[str, Any]]:
    """The same color means the same score as on the event tab."""
    rules = _Rules()
    end_row = 1 + TEAM_ROWS

    def columns(color):
        return [_cells(sheet_id, i, start_row=1, end_row=end_row)
                for i, column in enumerate(table) if column[4] == color]

    # Fewer than 3 ratings say little, so such an average is grey.
    titles = [column[0] for column in table]
    counts = {title[2:]: _first_helper(table) + i for i, (title, _) in enumerate(helpers)
              if title.startswith('n ') and title.endswith(' /5')}
    counts['Defense /5'] = titles.index('def. n')
    for title, count_column in counts.items():
        column = titles.index(title)
        average, count = f'{col_letter(column + 1)}2', f'${col_letter(count_column + 1)}2'
        rules.when([_cells(sheet_id, column, start_row=1, end_row=end_row)], 'CUSTOM_FORMULA',
                   f'=AND(ISNUMBER({average});{count}<3)', _format('#f1f3f4', '#5f6368', italic=True))
    rules.when(columns('rating'), 'TEXT_EQ', '–', 'rating 0')
    for limit, value in (('=9/2', 5), ('=7/2', 4), ('=5/2', 3), ('=3/2', 2), ('1', 1)):
        rules.when(columns('rating'), 'NUMBER_GREATER_THAN_EQ', limit, f'rating {value}')
    rules.when(columns('deaths'), 'NUMBER_GREATER_THAN_EQ', '2', 'died')
    rules.when(columns('deaths'), 'NUMBER_EQ', '1', 'rating 2')
    for column in columns('amount'):
        rules.amount([column])
    for column in columns('share'):
        rules.amount([column], full='1')
    return rules.requests


def _chart(sheet_id: int, title: str, axis: str, series: List[Tuple[int, str]],
           first_row: int, first_helper: int) -> Dict[str, Any]:
    def data(column):
        return {'sourceRange': {'sources': [_cells(sheet_id, column, end_row=1 + CHART_TEAMS)]}}

    return {'addChart': {'chart': {
        'spec': {
            'title': title,
            'hiddenDimensionStrategy': 'SHOW_ALL',  # the helper columns are hidden
            'basicChart': {
                'chartType': 'COLUMN', 'stackedType': 'STACKED', 'legendPosition': 'TOP_LEGEND',
                'headerCount': 1,
                'axis': [{'position': 'BOTTOM_AXIS', 'title': 'Team'},
                         {'position': 'LEFT_AXIS', 'title': axis}],
                'domains': [{'domain': data(first_helper)}],
                'series': [{'series': data(column), 'targetAxis': 'LEFT_AXIS',
                            'colorStyle': {'rgbColor': _rgb(color)}} for column, color in series],
            }},
        'position': {'overlayPosition': {
            'anchorCell': {'sheetId': sheet_id, 'rowIndex': first_row, 'columnIndex': first_helper - 1},
            'offsetXPixels': 8, 'offsetYPixels': 4, 'widthPixels': 760, 'heightPixels': 340}},
    }}}
