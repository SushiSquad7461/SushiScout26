"""Google Sheets service for syncing match reports."""

import json
import math
import os
import re
import secrets
from datetime import datetime
from typing import Any, Callable, Dict, List, Optional, Set
from google.auth.exceptions import GoogleAuthError, TransportError
from google.oauth2 import service_account
from googleapiclient.discovery import build
from googleapiclient.errors import HttpError

SCOPES = ['https://www.googleapis.com/auth/spreadsheets']


class SheetsCredentialsError(Exception):
    """The service account's own credentials failed (expired, revoked, or
    malformed key) — as distinct from the team's sheet not being shared.

    These need opposite fixes: a sharing failure is the admin's to solve,
    a credentials failure is the operator's. Conflating them tells the
    admin to re-share a sheet they already shared correctly."""

# Put a new column in front of "Comments", in both lists. After it, a column that
# a team added on the right looks the same as a renamed one (_missing_columns),
# and our values would replace theirs.

# Column headers for FRC match reports
FRC_HEADERS = [
    "Timestamp",
    "Match ID",
    "Match #",
    "Team #",
    "Alliance",
    "Scouter",
    "Auto Fuel",
    "Auto L1 Hang",
    "Teleop Fuel",
    "Climb Level",
    "Defense Rating (/5)",
    "Driver Skill (/5)",
    "Robot Died",
    "Trench Traverse",
    "Bump Traverse",
    "Shooting Close",
    "Shooting Mid",
    "Shooting Far",
    "Drivetrain Speed (/5)",
    "Intake Speed (/5)",
    "Shooter Speed (/5)",
    "Defense Cause",
    "Died At",
    "Died Reason",
    "Comments"
]

# Column headers for FTC match reports
FTC_HEADERS = [
    "Timestamp",
    "Match ID",
    "Match #",
    "Team #",
    "Alliance",
    "Scouter",
    "Leave",
    "Auto Hive Tips",
    "Teleop Hive Tips",
    "Flower Score",
    "Flower Descore",
    "Pollen Shooter",
    "Nectar Shooter",
    "Park",
    "Driver Quality (/5)",
    "Robot Died",
    "Defense Rating (/5)",
    "Drivetrain Speed (/5)",
    "Intake Speed (/5)",
    "Shooter Speed (/5)",
    "Defense Cause",
    "Died At",
    "Died Reason",
    "Comments"
]

# Pixel width per column, by header. Anything not listed gets the default.
_COLUMN_WIDTHS = {
    "Timestamp": 150, "Match #": 70, "Team #": 75,
    "Alliance": 80, "Scouter": 110, "Climb Level": 100,
    "Defense Cause": 120, "Died At": 80,
    "Died Reason": 200, "Comments": 300,
}
_DEFAULT_COLUMN_WIDTH = 95
# Free-text columns: left-aligned and wrapped. Every other column is a short
# value (number, Yes/No, 1-5 rating), so it is centered and clipped.
_TEXT_COLUMNS = {"Timestamp", "Scouter", "Died Reason", "Comments"}
# Kept for row identity, not for reading.
_HIDDEN_COLUMNS = {"Match ID"}
_WRAP_COLUMNS = {"Died Reason", "Comments"}

_HEADER_BG = {'red': 0.122, 'green': 0.161, 'blue': 0.216}
_HEADER_FG = {'red': 1.0, 'green': 1.0, 'blue': 1.0}
_BAND_ALT = {'red': 0.953, 'green': 0.957, 'blue': 0.965}
_BAND_WHITE = {'red': 1.0, 'green': 1.0, 'blue': 1.0}
_RED_TINT = {'red': 0.957, 'green': 0.780, 'blue': 0.765}
_BLUE_TINT = {'red': 0.788, 'green': 0.855, 'blue': 0.973}

DEFENSE_CAUSE_LABELS = {'broke': 'Robot Broke', 'strategic': 'Strategic'}

# Google recommends a payload of 2 MB at most.
_ROWS_PER_CALL = 500
# The Sheets limit for one cell. A longer value makes the API reject the call.
_MAX_CELL_CHARS = 50_000
# The app accepts a team number of up to 5 digits.
_MAX_TEAM_DIGITS = 5


def _col_letter(n: int) -> str:
    """Convert 1-based column number to letter (1='A', 26='Z', 27='AA')."""
    result = ''
    while n > 0:
        n, remainder = divmod(n - 1, 26)
        result = chr(65 + remainder) + result
    return result


def report_key(report_id: str) -> str:
    """The report id without leading zeros in its team number.

    The sheet stores the team as a number, so the row of `..._qm1_0254` holds
    254. Only the team number is normalized: every other part must match
    exactly."""
    return re.sub(r'_0+(?=[0-9]+\Z)', '_', report_id)


def ids_with_same_key(report_id: str) -> Set[str]:
    """Every document id that `report_key` maps to the key of `report_id`.

    A scout can type 254 and another 0254, which makes two documents whose rows
    look alike. Neither can be exported or deleted without a look at the other."""
    key = report_key(report_id)
    head, _, team = key.rpartition('_')
    ids = {report_id, key}
    if head and re.fullmatch(r'[0-9]+', team):
        ids |= {f"{head}_{team.zfill(n)}" for n in range(len(team), _MAX_TEAM_DIGITS + 1)}
    return ids


def _row_keys(row: List[Any]) -> Set[str]:
    """The report keys that a sheet row can stand for.

    Column B holds the matchId (e.g. "2026waore_qm1") and column D the team
    number. The Firestore id is `{matchId}_{teamNumber}`. Some rows hold the
    whole report id in column B instead (see report_row)."""
    if len(row) < 2 or row[1] in ('', None):
        return set()
    keys = {report_key(str(row[1]))}
    if len(row) > 3 and row[3] not in ('', None):
        team = row[3]
        if isinstance(team, float) and team.is_integer():
            team = int(team)
        keys.add(report_key(f"{row[1]}_{team}"))
    return keys


def _cell(value: Any) -> Any:
    """A value that the API accepts in a cell. One odd value from a client must
    not make the API reject a whole batch of reports."""
    if value is None or (isinstance(value, float) and not math.isfinite(value)):
        return ''
    if isinstance(value, (bool, int, float)):
        return value
    return str(value)[:_MAX_CELL_CHARS]


def _missing_columns(current: List[Any], headers: List[str]) -> List[tuple]:
    """The (index, header, move) of each column that a tab from before a new
    release does not have. Empty if the tab is up to date. `move` is False at the
    end of the header row: nothing stands to the right of it, and if a person only
    cleared the header cell, the data below it is ours.

    Also empty if a person renamed or moved our columns. Such a column still
    holds our data, so a new one beside it would move the data away from it."""
    plain = [str(h).replace(' (/5)', '') for h in current]
    wanted = [h.replace(' (/5)', '') for h in headers]
    if plain[:4] != wanted[:4]:
        return []  # not our table
    missing, at = [], 0
    for index, name in enumerate(wanted):
        if at < len(plain) and plain[at] == name:
            at += 1
        elif name not in plain[at:] and (at == len(plain) or plain[at] in wanted):
            missing.append((index, headers[index], at < len(plain)))
        else:
            return []
    return missing


def _a1(sheet_name: str, cells: str) -> str:
    """An A1 range inside a tab. A quote in the tab name must be doubled."""
    escaped = sheet_name.replace("'", "''")
    return f"'{escaped}'!{cells}"


def _chunks(items: List[Any]) -> List[List[Any]]:
    return [items[i:i + _ROWS_PER_CALL] for i in range(0, len(items), _ROWS_PER_CALL)]


def is_rate_limit(error: HttpError) -> bool:
    """True for a quota error. Some Google APIs send it as 403, not 429."""
    return error.resp.status == 429 or (
        error.resp.status == 403 and b'ateLimitExceeded' in error.content)


def _rating(value: Any) -> Any:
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


def _format_died_at(seconds_remaining: Optional[int]) -> str:
    """Format a stored died_at_seconds value (seconds remaining on the
    match clock, matching MatchTimer's own countdown convention) as mm:ss
    for the sheet — the same format the app itself displays. Returns an
    empty string when the robot never died."""
    if seconds_remaining is None:
        return ''
    minutes, seconds = divmod(int(seconds_remaining), 60)
    return f'{minutes}:{seconds:02d}'


class SheetsService:
    """Service for interacting with Google Sheets API."""

    def __init__(self, credentials_json: str):
        """Initialize with service account credentials JSON string."""
        creds_dict = json.loads(credentials_json)
        credentials = service_account.Credentials.from_service_account_info(
            creds_dict, scopes=SCOPES
        )
        self.service = build('sheets', 'v4', credentials=credentials)
        self._service_account_email = creds_dict.get('client_email', '')
        # (spreadsheet id, tab name) -> sheet id, for each tab that this
        # instance already found or created. It saves one read per report.
        self._known_tabs: Dict[tuple, int] = {}

    @property
    def service_account_email(self) -> str:
        """The address a team must share their sheet with, as Editor."""
        return self._service_account_email

    def verify_write_access(self, spreadsheet_id: str) -> bool:
        """True if this service account can actually WRITE to the spreadsheet.

        A metadata read only proves Viewer-level access, which is not
        enough to sync match data. This reads the current title and writes
        it straight back via batchUpdate — a real write that changes
        nothing visible. Viewer shares get a 403 on the write; Editor
        shares pass.

        Raises SheetsCredentialsError if OUR OWN credentials are the
        problem — that is an operator fault the team cannot fix by
        sharing the sheet, so it must not be reported as one.

        Returns False only for "no access" and "not found". Any other error
        (quota, an outage, a file that is not a Google Sheet) is raised,
        because sharing the sheet again does not fix it."""
        try:
            meta = self.service.spreadsheets().get(
                spreadsheetId=spreadsheet_id, fields='properties.title'
            ).execute()
            title = meta['properties']['title']

            self.service.spreadsheets().batchUpdate(
                spreadsheetId=spreadsheet_id,
                body={'requests': [{
                    'updateSpreadsheetProperties': {
                        'properties': {'title': title},
                        'fields': 'title',
                    }
                }]}
            ).execute()
            return True
        except GoogleAuthError as e:
            if isinstance(e, TransportError) or e.retryable:
                raise  # the network, not the key
            import logging
            logging.error(
                f"Sheets service-account credentials failed while probing "
                f"{spreadsheet_id}: {e}"
            )
            raise SheetsCredentialsError(str(e)) from e
        except HttpError as e:
            if e.resp.status not in (403, 404) or is_rate_limit(e):
                raise
            import logging
            logging.warning(f"No write access to spreadsheet {spreadsheet_id}: {e}")
            return False

    def get_headers(self, program_type: str = 'FRC') -> List[str]:
        """Get column headers based on program type."""
        return FTC_HEADERS if program_type == 'FTC' else FRC_HEADERS
    
    def _find_sheet(self, spreadsheet_id: str, sheet_name: str) -> Optional[Dict[str, Any]]:
        """The tab's properties and banding, or None if there is no such tab."""
        spreadsheet = self.service.spreadsheets().get(
            spreadsheetId=spreadsheet_id,
            fields='sheets(properties(sheetId,title,tabColor,tabColorStyle,'
                   'gridProperties(columnCount,frozenRowCount)),'
                   'bandedRanges(bandedRangeId))',
        ).execute()
        for sheet in spreadsheet.get('sheets', []):
            if sheet['properties']['title'] == sheet_name:
                return sheet
        return None

    def get_or_create_sheet(self, spreadsheet_id: str, sheet_name: str, program_type: str = 'FRC') -> int:
        """Get sheet ID by name, create if doesn't exist. Returns sheet ID."""
        headers = self.get_headers(program_type)
        sheet = self._find_sheet(spreadsheet_id, sheet_name)

        if sheet is not None:
            properties = sheet['properties']
            sheet_id = properties['sheetId']
            columns = properties.get('gridProperties', {}).get('columnCount', 0)
            if columns < len(headers):
                self._set_column_count(spreadsheet_id, sheet_id, len(headers))
            # A tab we have styled carries a frozen header row and our tab
            # color. Either one counts as the marker, so a user who unfreezes
            # the header does not make us restyle the tab (and stack up
            # duplicate highlight rules).
            if not self._is_styled(properties):
                banding = [b['bandedRangeId'] for b in sheet.get('bandedRanges', [])]
                self._style_existing_sheet(
                    spreadsheet_id, sheet_name, sheet_id, program_type, banding
                )
            return sheet_id

        # One batch, so the tab never exists without its headers. A separate
        # header write could land on top of a row that arrived in between.
        sheet_id = secrets.randbelow(2 ** 31 - 1) + 1
        self.service.spreadsheets().batchUpdate(
            spreadsheetId=spreadsheet_id,
            body={'requests': [
                {'addSheet': {'properties': {
                    'sheetId': sheet_id,
                    'title': sheet_name,
                    'gridProperties': {'rowCount': 1000, 'columnCount': len(headers)},
                }}},
                {'updateCells': {
                    'start': {'sheetId': sheet_id, 'rowIndex': 0, 'columnIndex': 0},
                    'rows': [{'values': [
                        {'userEnteredValue': {'stringValue': h}} for h in headers]}],
                    'fields': 'userEnteredValue',
                }},
            ]},
        ).execute()
        # Separate, because a styling failure must not undo the tab.
        self._style_sheet(spreadsheet_id, sheet_id, program_type)
        return sheet_id

    def _set_column_count(self, spreadsheet_id: str, sheet_id: int, columns: int):
        """Widen a tab that has fewer columns than the current layout."""
        self.service.spreadsheets().batchUpdate(
            spreadsheetId=spreadsheet_id,
            body={'requests': [{
                'updateSheetProperties': {
                    'properties': {
                        'sheetId': sheet_id,
                        'gridProperties': {'columnCount': columns},
                    },
                    'fields': 'gridProperties.columnCount',
                }
            }]},
        ).execute()

    def _insert_columns(self, spreadsheet_id: str, sheet_id: int, columns: List[tuple]):
        """Insert the _missing_columns, from left to right. The API moves the data
        to the right of each one, so every value stays under its own header."""
        requests = []
        for index, header, move in columns:
            if move:
                requests.append({'insertDimension': {
                    'range': {'sheetId': sheet_id, 'dimension': 'COLUMNS',
                              'startIndex': index, 'endIndex': index + 1},
                    'inheritFromBefore': True,
                }})
            requests.append({'updateCells': {
                'start': {'sheetId': sheet_id, 'rowIndex': 0, 'columnIndex': index},
                'rows': [{'values': [{'userEnteredValue': {'stringValue': header}}]}],
                'fields': 'userEnteredValue',
            }})
        self.service.spreadsheets().batchUpdate(
            spreadsheetId=spreadsheet_id, body={'requests': requests}).execute()

    def _write_headers(self, spreadsheet_id: str, sheet_name: str, program_type: str = 'FRC'):
        """Write header row to sheet."""
        headers = self.get_headers(program_type)
        range_name = _a1(sheet_name, '1:1')
        body = {
            'values': [headers]
        }
        
        self.service.spreadsheets().values().update(
            spreadsheetId=spreadsheet_id,
            range=range_name,
            valueInputOption='RAW',
            body=body
        ).execute()
        

    @staticmethod
    def _is_styled(sheet_properties: Dict[str, Any]) -> bool:
        """True if a tab already went through _style_sheet."""
        if sheet_properties.get('gridProperties', {}).get('frozenRowCount', 0) >= 1:
            return True
        color = (sheet_properties.get('tabColorStyle') or {}).get('rgbColor') or \
            sheet_properties.get('tabColor') or {}
        # The API omits zero-valued channels, so default each to 0.
        return all(
            abs(color.get(c, 0.0) - _HEADER_BG[c]) < 0.01
            for c in ('red', 'green', 'blue')
        ) and bool(color)

    def _style_existing_sheet(self, spreadsheet_id: str, sheet_name: str, sheet_id: int,
                              program_type: str, banding_ids: List[int]):
        """Style a tab that predates the styling pass.

        Its header row is rewritten only when it is the same column layout
        as today's, differing at most in the "(/5)" rating labels. A tab
        with a different layout keeps its headers (relabeling would put the
        wrong names over its data) and skips the highlight rules, which
        address columns by the current layout."""
        headers = self.get_headers(program_type)
        same_layout = False
        try:
            result = self.service.spreadsheets().values().get(
                spreadsheetId=spreadsheet_id, range=_a1(sheet_name, '1:1')
            ).execute()
            current = (result.get('values') or [[]])[0]
            strip = lambda hs: [h.replace(' (/5)', '') for h in hs]
            same_layout = strip(current) == strip(headers)
            if same_layout and current != headers:
                self._write_headers(spreadsheet_id, sheet_name, program_type)
        except Exception as e:
            import logging
            logging.warning(f"Could not check headers of {sheet_name!r}: {e}")
        self._style_sheet(spreadsheet_id, sheet_id, program_type, banding_ids, highlight=same_layout)

    def _style_sheet(self, spreadsheet_id: str, sheet_id: int, program_type: str = 'FRC',
                     existing_banding_ids: Optional[List[int]] = None,
                     highlight: bool = True):
        """Make a tab readable: styled and frozen header, filter, row banding,
        per-column width and alignment, and highlights for dead robots and
        alliance color.

        Formatting only — it never writes cell values. All requests go out in
        one batchUpdate, so the frozen header row (which get_or_create_sheet
        uses as the "already styled" marker) lands atomically with the rest.
        A failure is logged, not raised: a cosmetic problem must never drop
        a scout's match row."""
        headers = self.get_headers(program_type)
        n = len(headers)

        def cols(start=0, end=n):
            return {'sheetId': sheet_id, 'startColumnIndex': start, 'endColumnIndex': end}

        requests = [
            # A banded range cannot overlap another, so clear any first. This
            # keeps the pass re-runnable on a tab someone already banded.
            *({'deleteBanding': {'bandedRangeId': i}} for i in (existing_banding_ids or [])),
            # Header row.
            {'repeatCell': {
                'range': {**cols(), 'startRowIndex': 0, 'endRowIndex': 1},
                'cell': {'userEnteredFormat': {
                    'backgroundColor': _HEADER_BG,
                    'textFormat': {'bold': True, 'foregroundColor': _HEADER_FG},
                    'horizontalAlignment': 'CENTER',
                    'verticalAlignment': 'MIDDLE',
                    'wrapStrategy': 'WRAP',
                }},
                'fields': 'userEnteredFormat(backgroundColor,textFormat,horizontalAlignment,verticalAlignment,wrapStrategy)',
            }},
            {'updateDimensionProperties': {
                'range': {'sheetId': sheet_id, 'dimension': 'ROWS', 'startIndex': 0, 'endIndex': 1},
                'properties': {'pixelSize': 44},
                'fields': 'pixelSize',
            }},
            {'updateSheetProperties': {
                'properties': {
                    'sheetId': sheet_id,
                    'gridProperties': {'frozenRowCount': 1},
                    # Second "already styled" marker; see _is_styled.
                    'tabColorStyle': {'rgbColor': _HEADER_BG},
                },
                'fields': 'gridProperties.frozenRowCount,tabColorStyle',
            }},
            {'setBasicFilter': {'filter': {'range': {**cols(), 'startRowIndex': 0}}}},
            # Alternating row shading, open-ended so appended rows inherit it.
            {'addBanding': {'bandedRange': {
                'range': {**cols(), 'startRowIndex': 1},
                'rowProperties': {
                    'firstBandColor': _BAND_WHITE,
                    'secondBandColor': _BAND_ALT,
                },
            }}},
        ]

        # Column widths, plus alignment/wrapping for the body of each column.
        for idx, name in enumerate(headers):
            requests.append({'updateDimensionProperties': {
                'range': {'sheetId': sheet_id, 'dimension': 'COLUMNS', 'startIndex': idx, 'endIndex': idx + 1},
                'properties': {
                    'pixelSize': _COLUMN_WIDTHS.get(name, _DEFAULT_COLUMN_WIDTH),
                    # Match ID is hidden, not removed: _row_keys reads it
                    # (column B) to find a report's row, so deleting it
                    # would turn every update into a duplicate append.
                    'hiddenByUser': name in _HIDDEN_COLUMNS,
                },
                'fields': 'pixelSize,hiddenByUser',
            }})
            requests.append({'repeatCell': {
                'range': {**cols(idx, idx + 1), 'startRowIndex': 1},
                'cell': {'userEnteredFormat': {
                    'horizontalAlignment': 'LEFT' if name in _TEXT_COLUMNS else 'CENTER',
                    'verticalAlignment': 'MIDDLE',
                    'wrapStrategy': 'WRAP' if name in _WRAP_COLUMNS else 'CLIP',
                }},
                'fields': 'userEnteredFormat(horizontalAlignment,verticalAlignment,wrapStrategy)',
            }})

        # Highlights. Row 2 is the first data row; the formula is relative.
        died_idx = headers.index("Robot Died")
        alliance_idx = headers.index("Alliance")
        died, alliance = _col_letter(died_idx + 1), _col_letter(alliance_idx + 1)
        for col_idx, formula, color in () if not highlight else (
            (died_idx, f'=${died}2="Yes"', _RED_TINT),
            (alliance_idx, f'=LOWER(${alliance}2)="red"', _RED_TINT),
            (alliance_idx, f'=LOWER(${alliance}2)="blue"', _BLUE_TINT),
        ):
            requests.append({'addConditionalFormatRule': {
                'index': 0,
                'rule': {
                    'ranges': [{**cols(col_idx, col_idx + 1), 'startRowIndex': 1}],
                    'booleanRule': {
                        'condition': {'type': 'CUSTOM_FORMULA', 'values': [{'userEnteredValue': formula}]},
                        'format': {'backgroundColor': color},
                    },
                },
            }})

        try:
            self.service.spreadsheets().batchUpdate(
                spreadsheetId=spreadsheet_id,
                body={'requests': requests},
            ).execute()
        except Exception as e:
            import logging
            logging.warning(f"Could not style sheet {sheet_id}: {e}")

    def sync_rows(self, spreadsheet_id: str, sheet_name: str, program_type: str,
                  rows_by_key: Dict[str, List[List[Any]]],
                  before_write: Callable[[], None] = lambda: None) -> int:
        """Make the tab hold exactly the given rows for each given report key.

        Updates the rows that exist, appends the missing ones, and deletes the
        surplus ones (a trashed report has no rows, a duplicate has too many).
        A row that belongs to none of the keys is never touched: it can be
        another report, or something a user added. Returns the number of
        deleted rows.

        The number of API calls does not depend on the number of reports. Row
        numbers are only valid while nobody else writes, so the caller must
        hold the tab's lease. `before_write` must raise if the lease is gone."""
        args = (spreadsheet_id, sheet_name, program_type, rows_by_key, before_write)
        try:
            return self._sync_rows(*args)
        except HttpError as e:
            if e.resp.status != 400:
                raise
            # The tab is not what we thought: someone deleted it since we last
            # looked, or created it just before we did. Look again, once.
            self._known_tabs.pop((spreadsheet_id, sheet_name), None)
            return self._sync_rows(*args, last_try=True)

    def _sync_rows(self, spreadsheet_id, sheet_name, program_type, rows_by_key, before_write,
                   last_try=False) -> int:
        tab = (spreadsheet_id, sheet_name)
        sheet_id = self._known_tabs.get(tab)
        if sheet_id is None and any(rows_by_key.values()):
            sheet_id = self.get_or_create_sheet(spreadsheet_id, sheet_name, program_type)
            self._known_tabs[tab] = sheet_id
        elif sheet_id is None:
            # Nothing to write, so do not create a tab just to look inside it.
            sheet = self._find_sheet(spreadsheet_id, sheet_name)
            if sheet is None:
                return 0
            sheet_id = sheet['properties']['sheetId']

        # Unformatted, so a number format on the team column cannot hide a row.
        # The header row comes with it, because each read counts for the quota.
        existing, header = (
            part.get('values', []) for part in self.service.spreadsheets().values().batchGet(
                spreadsheetId=spreadsheet_id,
                ranges=[_a1(sheet_name, 'A:D'), _a1(sheet_name, '1:1')],
                valueRenderOption='UNFORMATTED_VALUE',
            ).execute()['valueRanges'])

        found: Dict[str, List[int]] = {}
        for number, row in enumerate(existing, start=1):
            for key in _row_keys(row):
                found.setdefault(key, []).append(number)

        updates, deletes, appends = [], set(), []
        for key, rows in rows_by_key.items():
            numbers = found.get(key, [])
            updates += zip(numbers, rows)
            deletes.update(numbers[len(rows):])
            appends += rows[len(numbers):]
        if appends and not existing:
            appends.insert(0, self.get_headers(program_type))

        missing = _missing_columns(header[0] if header else [], self.get_headers(program_type))
        if missing and (updates or appends):
            before_write()
            try:
                self._insert_columns(spreadsheet_id, sheet_id, missing)
            except HttpError as e:
                if e.resp.status != 400 or not last_try:
                    raise
                # The team protected the header row. A row under old headers is
                # better than no row.
                import logging
                logging.warning(f"Could not add columns to {sheet_name!r}: {e}")

        last_col = _col_letter(len(self.get_headers(program_type)))
        values = self.service.spreadsheets().values()

        for chunk in _chunks(updates):
            before_write()
            values.batchUpdate(
                spreadsheetId=spreadsheet_id,
                body={'valueInputOption': 'RAW', 'data': [
                    {'range': _a1(sheet_name, f'A{number}:{last_col}{number}'), 'values': [row]}
                    for number, row in chunk
                ]},
            ).execute()

        if deletes:
            before_write()
            # From the bottom up, so that no deletion shifts a later one.
            self.service.spreadsheets().batchUpdate(
                spreadsheetId=spreadsheet_id,
                body={'requests': [
                    {'deleteDimension': {'range': {
                        'sheetId': sheet_id, 'dimension': 'ROWS',
                        'startIndex': number - 1, 'endIndex': number,
                    }}} for number in sorted(deletes, reverse=True)
                ]},
            ).execute()

        for chunk in _chunks(appends):
            before_write()
            values.append(
                spreadsheetId=spreadsheet_id,
                range=_a1(sheet_name, f'A:{last_col}'),
                valueInputOption='RAW',
                insertDataOption='INSERT_ROWS',
                body={'values': chunk},
            ).execute()

        return len(deletes)

    def report_row(self, report_id: str, report_data: Dict[str, Any]) -> List[Any]:
        """The sheet row of a report, always findable by the report's id."""
        row = [_cell(value) for value in self.transform_match_report(report_data)]
        if report_key(report_id) not in _row_keys(row):
            # The document does not follow the `{matchId}_{teamNumber}` naming.
            # Without its id in the row, every export would append it again.
            row[1] = report_id
        return row

    def transform_match_report(self, report_data: Dict[str, Any]) -> List[Any]:
        """Transform Firestore match report to row format based on program type."""
        game_data = report_data.get('gameData', {})
        program_type = report_data.get('programType', 'FRC')
        
        # Handle timestamp formatting
        created_at = report_data.get('createdAt', '')
        if isinstance(created_at, datetime):
            timestamp_str = created_at.strftime('%Y-%m-%d %H:%M:%S')
        elif hasattr(created_at, 'isoformat'):
            timestamp_str = created_at.isoformat()
        else:
            timestamp_str = str(created_at)
        
        if program_type == 'FTC':
            return self._transform_ftc_report(report_data, game_data, timestamp_str)
        else:
            return self._transform_frc_report(report_data, game_data, timestamp_str)
    
    def _transform_frc_report(self, report_data: Dict[str, Any], game_data: Dict[str, Any], timestamp_str: str) -> List[Any]:
        """Transform FRC match report to row format."""
        # Climb level mapping
        climb_level = game_data.get('teleop_tower_level', 0)
        climb_map = {0: 'No Climb', 1: 'Level 1', 2: 'Level 2', 3: 'Level 3'}
        climb_str = climb_map.get(climb_level, f'Level {climb_level}')

        return [
            timestamp_str,
            report_data.get('matchId', ''),
            report_data.get('matchNumber', 0),
            report_data.get('teamNumber', 0),
            report_data.get('alliance', ''),
            report_data.get('scouterName', ''),
            game_data.get('auto_fuel', 0),
            'Yes' if game_data.get('auto_tower_l1', False) else 'No',
            game_data.get('teleop_fuel', 0),
            climb_str,
            _rating(game_data.get('defense_rating')),
            _rating(game_data.get('driver_skill')),
            'Yes' if game_data.get('robot_died', False) else 'No',
            'Yes' if game_data.get('trench_traverse', False) else 'No',
            'Yes' if game_data.get('bump_traverse', False) else 'No',
            'Yes' if game_data.get('shooting_range_close', False) else 'No',
            'Yes' if game_data.get('shooting_range_mid', False) else 'No',
            'Yes' if game_data.get('shooting_range_far', False) else 'No',
            _rating(game_data.get('drivetrain_speed')),
            _rating(game_data.get('intake_speed')),
            _rating(game_data.get('shooter_speed')),
            DEFENSE_CAUSE_LABELS.get(game_data.get('defense_cause'), ''),
            _format_died_at(game_data.get('died_at_seconds')),
            game_data.get('died_reason', ''),
            report_data.get('comments', '')
        ]

    def _transform_ftc_report(self, report_data: Dict[str, Any], game_data: Dict[str, Any], timestamp_str: str) -> List[Any]:
        """Transform FTC match report to row format."""

        return [
            timestamp_str,
            report_data.get('matchId', ''),
            report_data.get('matchNumber', 0),
            report_data.get('teamNumber', 0),
            report_data.get('alliance', ''),
            report_data.get('scouterName', ''),
            'Yes' if game_data.get('leave', False) else 'No',
            game_data.get('hive_tips_auto', 0),
            game_data.get('hive_tips_teleop', 0),
            'Yes' if game_data.get('flower_score', False) else 'No',
            'Yes' if game_data.get('flower_descore', False) else 'No',
            'Yes' if game_data.get('pollen_shooter', False) else 'No',
            'Yes' if game_data.get('nectar_shooter', False) else 'No',
            'Yes' if game_data.get('park', False) else 'No',
            _rating(game_data.get('driver_quality')),
            'Yes' if game_data.get('robot_died', False) else 'No',
            _rating(game_data.get('defense_rating')),
            _rating(game_data.get('drivetrain_speed')),
            _rating(game_data.get('intake_speed')),
            _rating(game_data.get('shooter_speed')),
            DEFENSE_CAUSE_LABELS.get(game_data.get('defense_cause'), ''),
            _format_died_at(game_data.get('died_at_seconds')),
            game_data.get('died_reason', ''),
            report_data.get('comments', '')
        ]


# Singleton instance
_sheets_service: Optional[SheetsService] = None

def get_sheets_service() -> SheetsService:
    """Get or create singleton SheetsService instance."""
    global _sheets_service
    if _sheets_service is None:
        creds_json = os.environ.get('GOOGLE_SHEETS_CREDENTIALS')
        if not creds_json:
            raise ValueError("GOOGLE_SHEETS_CREDENTIALS not set")
        _sheets_service = SheetsService(creds_json)
    return _sheets_service
