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
    'No Climb': ('#fce8e6', '#a50e0e', False),
    'Level 1': ('#dcf0ea', '#004d40', False),
    'Level 2': ('#a1d9ca', '#202124', False),
    'Level 3': ('#00695c', '#ffffff', True),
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
# Header -> (group, width). A new column needs an entry here.
_COLUMNS = {
    'Timestamp': ('info', 130), 'Match ID': ('info', 100), 'Match #': ('info', 52),
    'Team #': ('info', 58), 'Alliance': ('info', 62), 'Scouter': ('info', 72),
    'Auto Fuel': ('auto', 60), 'Auto L1 Hang': ('auto', 68),
    'Leave': ('auto', 58), 'Auto Hive Tips': ('auto', 66),
    'Teleop Fuel': ('teleop', 60), 'Climb Level': ('teleop', 72),
    'Teleop Hive Tips': ('teleop', 66), 'Park': ('teleop', 58),
    'Defense Rating (/5)': ('rating', 76), 'Driver Skill (/5)': ('rating', 76),
    'Driver Quality (/5)': ('rating', 76), 'Drivetrain Speed (/5)': ('rating', 76),
    'Intake Speed (/5)': ('rating', 76), 'Shooter Speed (/5)': ('rating', 76),
    'Defense Cause': ('rating', 92),
    'Trench Traverse': ('ability', 68), 'Bump Traverse': ('ability', 68),
    'Shooting Close': ('ability', 68), 'Shooting Mid': ('ability', 68),
    'Shooting Far': ('ability', 68), 'Flower Score': ('ability', 68),
    'Flower Descore': ('ability', 68), 'Pollen Shooter': ('ability', 68),
    'Nectar Shooter': ('ability', 68),
    'Robot Died': ('trouble', 58), 'Died At': ('trouble', 52), 'Died Reason': ('trouble', 130),
    'Comments': ('notes', 250),
}
# "Robot Died" is not here, because its "Yes" is bad.
_YES_NO = {'Auto L1 Hang', 'Leave', 'Park', 'Trench Traverse', 'Bump Traverse', 'Shooting Close',
           'Shooting Mid', 'Shooting Far', 'Flower Score', 'Flower Descore', 'Pollen Shooter',
           'Nectar Shooter'}
_AMOUNTS = {'Auto Fuel', 'Teleop Fuel', 'Auto Hive Tips', 'Teleop Hive Tips'}
_CLIMBS = ('No Climb', 'Level 1', 'Level 2', 'Level 3')
_LEFT_ALIGNED = {'Timestamp', 'Scouter', 'Died Reason', 'Comments'}
_WRAPPED = {'Died Reason', 'Comments'}
# Kept for row identity, not for reading: _row_keys reads it, so do not remove it.
_HIDDEN = {'Match ID'}

_LOOK_FIELDS = ('userEnteredFormat(backgroundColor,textFormat,horizontalAlignment,'
                'verticalAlignment,wrapStrategy)')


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


def event_tab_requests(sheet_id: int, headers: List[str],
                       tab: Optional[Dict[str, Any]] = None) -> List[Dict[str, Any]]:
    """Format an event tab. This never writes a cell value.

    `tab` is what the API says about a tab that already exists. Its own banding,
    filter, and rules stay. The rules of the team come first, so they win. A fill
    that a person gave to a cell in our columns goes away."""
    tab = tab or {}
    n = len(headers)
    at = {header: i for i, header in enumerate(headers)}
    requests = [
        {'updateSheetProperties': {
            'properties': {
                'sheetId': sheet_id,
                'gridProperties': {'frozenRowCount': 1, 'frozenColumnCount': at['Team #'] + 1},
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
        group, width = _COLUMNS[header]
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
        if i and group != _COLUMNS[headers[i - 1]][0]:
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
    requests += _event_rules(sheet_id, headers, len(current) - len(old))
    return requests + [marker(sheet_id, STYLE_KEY)]


def _event_rules(sheet_id: int, headers: List[str], first_index: int) -> List[Dict[str, Any]]:
    # The ranges start at the header row, so a row that is inserted under it stays
    # inside them. No header text matches a rule.
    rules = _Rules(first_index)
    at = {header: i for i, header in enumerate(headers)}

    def columns(wanted):
        return [_cells(sheet_id, i) for i, header in enumerate(headers) if header in wanted]

    rules.when(columns({'Robot Died'}), 'TEXT_EQ', 'Yes', 'died')
    rules.when(columns({'Robot Died'}), 'TEXT_EQ', 'No', 'alive')
    ratings = [header for header in headers if '(/5)' in header]
    for header in ratings:
        # NUMBER_EQ 0 could also match an empty cell.
        cell = f'{col_letter(at[header] + 1)}1'
        rules.when(columns({header}), 'CUSTOM_FORMULA', f'=AND(ISNUMBER({cell});{cell}=0)', 'rating 0')
    for value in range(1, 6):
        rules.when(columns(ratings), 'NUMBER_EQ', str(value), f'rating {value}')
    rules.when(columns(_YES_NO), 'TEXT_EQ', 'Yes', 'yes')
    rules.when(columns(_YES_NO), 'TEXT_EQ', 'No', 'no')
    if 'Climb Level' in at:
        for level in _CLIMBS:
            rules.when(columns({'Climb Level'}), 'TEXT_EQ', level, level)
    for alliance in ('Red', 'Blue'):
        rules.when(columns({'Alliance'}), 'TEXT_EQ', alliance, alliance)
    for column in columns(_AMOUNTS):  # one rule each, because each has its own highest value
        rules.amount([column])
    # The last rule, so it fills only the cells that no other rule claimed.
    rules.when([_cells(sheet_id, 0, len(headers))], 'CUSTOM_FORMULA',
               f'=${col_letter(at["Robot Died"] + 1)}1="Yes"', 'dead row')
    return rules.requests


# --- Stats tab ----------------------------------------------------------------

# One visible column: (title, group, formula, number format, color, width).
_Column = Tuple[str, str, Optional[str], Optional[str], Optional[str], int]
_FIRST_HELPER = 17  # column R. Column Q is a gap, and the charts start there.


def _stats_columns(tab: str, headers: List[str]):
    """The table, the hidden helper columns, the first formula, and the charts.

    A helper is (title, formula). A chart is (title, axis title, [(column, color)])."""
    program_is_ftc = 'Leave' in headers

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

    def total(header):
        return f'SUMIF({team};x;{source(header)})'

    # Points: the FRC 2026 and FTC 2026-27 game manuals. Check them for a new game.
    if program_is_ftc:
        points = (f'3*{yes("Leave", "x")}+20*{total("Auto Hive Tips")}'
                  f'+20*{total("Teleop Hive Tips")}+5*{yes("Park", "x")}')
        phases = [('Leave', 'auto', share('Leave'), '0%', 'share', 58),
                  ('Auto tips', 'auto', mean('Auto Hive Tips'), '0.0', 'amount', 56),
                  ('Teleop tips', 'teleop', mean('Teleop Hive Tips'), '0.0', 'amount', 62),
                  ('Park', 'teleop', share('Park'), '0%', 'share', 58)]
        parts = [('Leave', '3*E2', '#b39ddb'), ('Auto tips', '20*F2', '#6a3d9a'),
                 ('Teleop tips', '20*G2', '#2a6fdb'), ('Park', '5*H2', '#8ab4f8')]
        abilities = [('Flower Score', 'Flower'), ('Flower Descore', 'Descore'),
                     ('Pollen Shooter', 'Pollen'), ('Nectar Shooter', 'Nectar')]
        climbs, driver = [], 'Driver Quality (/5)'
    else:
        def climb_points(who):
            return '+'.join(f'{10 * level}*' + count('Climb Level', f'"Level {level}"', who)
                            for level in (1, 2, 3))

        points = (f'{total("Auto Fuel")}+{total("Teleop Fuel")}'
                  f'+15*{yes("Auto L1 Hang", "x")}+{climb_points("x")}')
        phases = [('Auto fuel', 'auto', mean('Auto Fuel'), '0.0', 'amount', 58),
                  ('L1 hang', 'auto', share('Auto L1 Hang'), '0%', 'share', 56),
                  ('Teleop fuel', 'teleop', mean('Teleop Fuel'), '0.0', 'amount', 62),
                  ('Climb pts', 'teleop', row(f'({climb_points("$B2")})/$C2'), '0.0', 'amount', 58)]
        parts = [('Auto (fuel + L1)', 'E2+15*F2', '#6a3d9a'), ('Teleop fuel', 'G2', '#2a6fdb'),
                 ('Climb', 'H2', '#8ab4f8')]
        abilities = [('Trench Traverse', 'Trench'), ('Bump Traverse', 'Bump'),
                     ('Shooting Close', 'Close'), ('Shooting Mid', 'Mid'), ('Shooting Far', 'Far')]
        climbs = [('Level 3', '#00574b'), ('Level 2', '#2a8c79'), ('Level 1', '#72bcab'),
                  ('No Climb', '#d9665c')]
        driver = 'Driver Skill (/5)'

    rated = [(driver, 'Driver /5', 60), ('Drivetrain Speed (/5)', 'Drive-train /5', 66),
             ('Intake Speed (/5)', 'Intake /5', 60), ('Shooter Speed (/5)', 'Shooter /5', 62)]

    first_part = _FIRST_HELPER + 1
    first_climb = first_part + len(parts)
    helpers = [('Label', row('TO_TEXT($B2)'))]  # a chart draws a number as a position
    helpers += [(title, row(formula)) for title, formula, _ in parts]
    helpers += [(level, row(count('Climb Level', f'"{level}"'))) for level, _ in climbs]
    helpers += [('n ' + title, row(count(header, '">0"'))) for header, title, _ in rated]

    points_sum = '+'.join(f'{col_letter(first_part + i + 1)}2' for i in range(len(parts)))
    # An ability counts when the team showed it in half of its matches or more.
    can_do = ';'.join(f'IF(2*{yes(header)}>=$C2;"{word}";"")' for header, word in abilities)
    table: List[_Column] = [
        ('#', 'info', row('ROW()-1'), None, None, 40),
        ('Team', 'info', None, None, None, 60),
        ('Matches', 'info', row(f'COUNTIF({team};$B2)'), None, None, 62),
        ('Est. points', 'info', row(points_sum), '0.0', 'amount', 70),
        *phases,
        *((title, 'rating', rating(header), '0.0', 'rating', width) for header, title, width in rated),
        ('Defense /5', 'rating', rating('Defense Rating (/5)'), '0.0', 'rating', 64),
        ('def. n', 'rating', row(count('Defense Rating (/5)', '">0"')), None, None, 46),
        ('Deaths', 'trouble', row(yes('Robot Died')), None, 'deaths', 56),
        ('Can do (half of matches or more)', 'ability',
         row(f'TEXTJOIN(" · ";TRUE;{can_do})'), None, None, 236),
    ]
    teams = (f'=IFERROR(LET(t;UNIQUE(FILTER({team};ISNUMBER({team})));'
             # Only TEAM_ROWS rows have formulas, and a list that is longer than
             # the tab is an error instead of a list.
             f'ARRAY_CONSTRAIN(SORT(t;MAP(t;LAMBDA(x;({points})/COUNTIF({team};x)));FALSE)'
             f';{TEAM_ROWS};1));"")')
    charts = [(f'Estimated points per match (top {CHART_TEAMS})', 'points',
               [(first_part + i, color) for i, (_, _, color) in enumerate(parts)])]
    if climbs:
        charts.append(('Climb results, same teams', 'matches',
                       [(first_climb + i, color) for i, (_, color) in enumerate(climbs)]))
    return table, helpers, teams, charts


def stats_formula_requests(sheet_id: int, tab: str, headers: List[str]) -> List[Dict[str, Any]]:
    """Write the formulas. This also repairs a stats tab whose event tab was
    deleted and made again: its formulas then say #REF!."""
    table, helpers, teams, _ = _stats_columns(tab, headers)
    formulas = [(i, column[2]) for i, column in enumerate(table) if column[2]]
    formulas += [(_FIRST_HELPER + i, formula) for i, (_, formula) in enumerate(helpers)]
    return [{'updateCells': {
        'start': {'sheetId': sheet_id, 'rowIndex': 1, 'columnIndex': 1},
        'rows': [{'values': [{'userEnteredValue': {'formulaValue': teams}}]}],
        'fields': 'userEnteredValue',
    }}] + [{'repeatCell': {
        'range': _cells(sheet_id, i, start_row=1, end_row=1 + TEAM_ROWS),
        'cell': {'userEnteredValue': {'formulaValue': formula}}, 'fields': 'userEnteredValue',
    }} for i, formula in formulas]


def stats_tab_requests(sheet_id: int, tab: str, headers: List[str],
                       index: Optional[int] = None) -> List[Dict[str, Any]]:
    """Create the stats tab of an event: a row per team, best first."""
    table, helpers, _, _ = _stats_columns(tab, headers)
    end_row = 1 + TEAM_ROWS
    properties = {
        'sheetId': sheet_id, 'title': stats_title(tab),
        'gridProperties': {'rowCount': 100, 'columnCount': 40,
                           'frozenRowCount': 1, 'frozenColumnCount': 2},
        'tabColorStyle': {'rgbColor': _rgb('#00695c')},
    }
    if index is not None:
        properties['index'] = index
    titles = [column[0] for column in table] + [''] + [title for title, _ in helpers]
    requests = [
        {'addSheet': {'properties': properties}},
        {'updateCells': {
            'start': {'sheetId': sheet_id, 'rowIndex': 0, 'columnIndex': 0},
            'rows': [{'values': [{'userEnteredValue': {'stringValue': t}} for t in titles]}],
            'fields': 'userEnteredValue'}},
        _header_height(sheet_id, 40),
        *stats_formula_requests(sheet_id, tab, headers),
        {'updateBorders': {'range': _cells(sheet_id, 0, len(table), 1, end_row),
                           'innerHorizontal': _line('#ffffff'), 'innerVertical': _line('#ffffff')}},
        _width(sheet_id, len(table), 24),
        *(_width(sheet_id, _FIRST_HELPER + i, 60, hidden=True) for i in range(len(helpers))),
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


def stats_chart_requests(sheet_id: int, tab: str, headers: List[str]) -> List[Dict[str, Any]]:
    """Add the charts to a stats tab.

    Send these after the batch that writes the formulas, and only when the event
    tab holds a report. If a chart has no numbers when it is made, Google accepts
    it but drops its colors and an axis title."""
    charts = _stats_columns(tab, headers)[3]
    return [_chart(sheet_id, title, axis, series, first_row)
            for (title, axis, series), first_row in zip(charts, (0, 17))]


def _stats_rules(sheet_id: int, table: List[_Column], helpers) -> List[Dict[str, Any]]:
    """The same color means the same score as on the event tab."""
    rules = _Rules()
    end_row = 1 + TEAM_ROWS

    def columns(color):
        return [_cells(sheet_id, i, start_row=1, end_row=end_row)
                for i, column in enumerate(table) if column[4] == color]

    # Fewer than 3 ratings say little, so such an average is grey.
    titles = [column[0] for column in table]
    counts = {title[2:]: _FIRST_HELPER + i for i, (title, _) in enumerate(helpers)
              if title.startswith('n ')}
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
           first_row: int) -> Dict[str, Any]:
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
                'domains': [{'domain': data(_FIRST_HELPER)}],
                'series': [{'series': data(column), 'targetAxis': 'LEFT_AXIS',
                            'colorStyle': {'rgbColor': _rgb(color)}} for column, color in series],
            }},
        'position': {'overlayPosition': {
            'anchorCell': {'sheetId': sheet_id, 'rowIndex': first_row, 'columnIndex': _FIRST_HELPER - 1},
            'offsetXPixels': 8, 'offsetYPixels': 4, 'widthPixels': 760, 'heightPixels': 340}},
    }}}
