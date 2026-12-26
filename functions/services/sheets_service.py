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

from services import sheet_style

SCOPES = ['https://www.googleapis.com/auth/spreadsheets']


class SheetsCredentialsError(Exception):
    """The service account's own credentials failed (expired, revoked, or
    malformed key) — as distinct from the team's sheet not being shared.

    These need opposite fixes: a sharing failure is the admin's to solve,
    a credentials failure is the operator's. Conflating them tells the
    admin to re-share a sheet they already shared correctly."""

# Put a new column in front of "Comments", in both lists. After it, a column that
# a team added on the right looks the same as a renamed one (_missing_columns),
# and our values would replace theirs. Add the column to sheet_style._COLUMNS too.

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

DEFENSE_CAUSE_LABELS = {'broke': 'Robot Broke', 'strategic': 'Strategic'}

# Google recommends a payload of 2 MB at most.
_ROWS_PER_CALL = 500
# The Sheets limit for one cell. A longer value makes the API reject the call.
_MAX_CELL_CHARS = 50_000
# The app accepts a team number of up to 5 digits.
_MAX_TEAM_DIGITS = 5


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


def _plain(header: Any) -> str:
    """A header without its rating label, which old tabs do not have."""
    return str(header).replace(' (/5)', '')


def _new_sheet_id() -> int:
    return secrets.randbelow(2 ** 31 - 1) + 1


def _markers(sheet: Optional[Dict[str, Any]]) -> Set[str]:
    return {m.get('metadataKey') for m in (sheet or {}).get('developerMetadata', [])}


def _missing_columns(current: List[Any], headers: List[str]) -> List[tuple]:
    """The (index, header, move) of each column that a tab from before a new
    release does not have. Empty if the tab is up to date. `move` is False at the
    end of the header row: nothing stands to the right of it, and if a person only
    cleared the header cell, the data below it is ours.

    Also empty if a person renamed or moved our columns. Such a column still
    holds our data, so a new one beside it would move the data away from it."""
    plain = [_plain(h) for h in current]
    wanted = [_plain(h) for h in headers]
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
    return f"{sheet_style.quoted(sheet_name)}!{cells}"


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
        # The tabs that still need a stats tab, with the workbook as we found it.
        self._stats_to_add: Dict[tuple, List[Dict[str, Any]]] = {}
        # The tabs with a formatting step that failed for a moment (the quota, an
        # outage). The next export looks at such a tab again. Without this, an
        # instance that stays warm all day would never repeat the step.
        self._look_again: Set[tuple] = set()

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
    
    def _sheets(self, spreadsheet_id: str) -> List[Dict[str, Any]]:
        """What we need to know about every tab, in one read."""
        return self.service.spreadsheets().get(
            spreadsheetId=spreadsheet_id,
            fields='sheets(properties(sheetId,title,index,gridProperties(columnCount)),'
                   'bandedRanges(bandedRangeId),basicFilter(range),conditionalFormats,'
                   'developerMetadata(metadataKey),charts(chartId))',
        ).execute().get('sheets', [])

    @staticmethod
    def _tab(sheets: List[Dict[str, Any]], title: str) -> Optional[Dict[str, Any]]:
        return next((s for s in sheets if s['properties']['title'] == title), None)

    def get_or_create_sheet(self, spreadsheet_id: str, sheet_name: str, program_type: str = 'FRC',
                            before_write: Callable[[], None] = lambda: None) -> int:
        """Get sheet ID by name, create if doesn't exist. Returns sheet ID."""
        headers = self.get_headers(program_type)
        sheets = self._sheets(spreadsheet_id)
        sheet = self._tab(sheets, sheet_name)

        if sheet is not None:
            sheet_id = sheet['properties']['sheetId']
            columns = sheet['properties'].get('gridProperties', {}).get('columnCount', 0)
            if columns < len(headers):
                self._set_column_count(spreadsheet_id, sheet_id, len(headers))
        else:
            # One batch, so the tab never exists without its headers. A separate
            # header write could land on top of a row that arrived in between.
            sheet_id = _new_sheet_id()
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
        # Separate calls, because a failure here must not undo the tab.
        self._color_tab(spreadsheet_id, sheet_name, sheet_id, program_type, sheets, before_write)
        return sheet_id

    def _color_tab(self, spreadsheet_id: str, sheet_name: str, sheet_id: int, program_type: str,
                   sheets: List[Dict[str, Any]], before_write: Callable[[], None]):
        """Give an event tab its colors, once, and plan its stats tab.

        `sheets` is the workbook before this export. A step that fails leaves no
        marker, so a later export tries it again."""
        sheet = self._tab(sheets, sheet_name)
        done = _markers(sheet)
        if {sheet_style.STYLE_KEY, sheet_style.STATS_KEY} <= done:
            return
        if sheet is not None and not self._has_our_layout(spreadsheet_id, sheet_name, program_type):
            return
        if sheet_style.STYLE_KEY not in done:
            before_write()
            # The stats tab does not need the colors. If the team protected the
            # header row, Google refuses the colors each time.
            self._format(spreadsheet_id, sheet_name, sheet_style.event_tab_requests(
                sheet_id, self.get_headers(program_type), sheet))
        if sheet_style.STATS_KEY not in done:
            self._stats_to_add[(spreadsheet_id, sheet_name)] = sheets

    def _add_stats(self, spreadsheet_id: str, sheet_name: str, sheet_id: int, program_type: str,
                   before_write: Callable[[], None]):
        """Add the stats tab of an event, if _color_tab planned it. The event tab
        must hold a report, because the charts need numbers.

        A stats tab that the team deleted does not come back, because its marker
        is on the event tab."""
        sheets = self._stats_to_add.pop((spreadsheet_id, sheet_name), None)
        if sheets is None:
            return
        headers = self.get_headers(program_type)
        event = self._tab(sheets, sheet_name)
        stats = self._tab(sheets, sheet_style.stats_title(sheet_name))
        last = [sheet_style.marker(sheet_id, sheet_style.STATS_KEY)]
        # Without our marker on it, the team's own tab has this name.
        if stats is None or sheet_style.STATS_TAB_KEY in _markers(stats):
            if stats is None:
                stats_id = _new_sheet_id()
                index = event['properties'].get('index', 0) + 1 if event else None
                requests = sheet_style.stats_tab_requests(stats_id, sheet_name, headers, index)
            else:
                # The team deleted or renamed the event tab, and this is a new one.
                # Or an earlier export could not add the charts.
                stats_id = stats['properties']['sheetId']
                requests = sheet_style.stats_formula_requests(stats_id, sheet_name, headers)
            before_write()
            if not self._format(spreadsheet_id, sheet_name, requests):
                return
            if not (stats or {}).get('charts'):
                last += sheet_style.stats_chart_requests(stats_id, sheet_name, headers)
        before_write()
        self._format(spreadsheet_id, sheet_name, last)

    def _has_our_layout(self, spreadsheet_id: str, sheet_name: str, program_type: str) -> bool:
        """True if the columns of a tab are the ones that we format. The colors and
        the formulas would be wrong on other columns.

        Rewrites the header row if it differs only in the "(/5)" labels."""
        headers = self.get_headers(program_type)
        try:
            result = self.service.spreadsheets().values().get(
                spreadsheetId=spreadsheet_id, range=_a1(sheet_name, '1:1')
            ).execute()
            current = (result.get('values') or [[]])[0]
            if not current:
                return True  # an empty tab: the export writes the headers
            # The columns of the team stand to the right of ours.
            ours = current[:len(headers)]
            if [_plain(h) for h in ours] != [_plain(h) for h in headers]:
                return False
            if ours != headers:
                self._write_headers(spreadsheet_id, sheet_name, program_type)
            return True
        except Exception as e:
            import logging
            logging.warning(f"Could not check headers of {sheet_name!r}: {e}")
            self._try_later(spreadsheet_id, sheet_name, e)
            return False

    def _format(self, spreadsheet_id: str, sheet_name: str, requests: List[Dict[str, Any]]) -> bool:
        """Send formatting requests in one batch. A failure is logged, not raised:
        a cosmetic problem must never drop a scout's match row."""
        try:
            self.service.spreadsheets().batchUpdate(
                spreadsheetId=spreadsheet_id, body={'requests': requests}).execute()
            return True
        except Exception as e:
            import logging
            logging.warning(f"Could not format {sheet_name!r}: {e}")
            self._try_later(spreadsheet_id, sheet_name, e)
            return False

    def _try_later(self, spreadsheet_id: str, sheet_name: str, error: Exception):
        """Let the next export repeat a formatting step, unless Google refused the
        request itself. It would refuse it each time, and each try costs quota."""
        refused = (isinstance(error, HttpError) and error.resp.status < 500
                   and not is_rate_limit(error))
        if not refused:
            self._look_again.add((spreadsheet_id, sheet_name))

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
        if tab in self._look_again:
            self._look_again.discard(tab)
            self._known_tabs.pop(tab, None)
        sheet_id = self._known_tabs.get(tab)
        if sheet_id is None and any(rows_by_key.values()):
            sheet_id = self.get_or_create_sheet(
                spreadsheet_id, sheet_name, program_type, before_write)
            self._known_tabs[tab] = sheet_id
        elif sheet_id is None:
            # Nothing to write, so do not create a tab just to look inside it.
            sheet = self._tab(self._sheets(spreadsheet_id), sheet_name)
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
                # Now it has our layout, so the next export can format it.
                self._known_tabs.pop(tab, None)
            except HttpError as e:
                if e.resp.status != 400 or not last_try:
                    raise
                # The team protected the header row. A row under old headers is
                # better than no row.
                import logging
                logging.warning(f"Could not add columns to {sheet_name!r}: {e}")

        last_col = sheet_style.col_letter(len(self.get_headers(program_type)))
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

        rows_left = len(existing) - len(deletes)
        for chunk in _chunks(appends):
            before_write()
            values.append(
                spreadsheetId=spreadsheet_id,
                range=_a1(sheet_name, f'A:{last_col}'),
                valueInputOption='RAW',
                # An inserted row copies the look of the row above it. Under the
                # header, each report would get the dark fill of the header. The
                # rows there are empty, so nothing is overwritten.
                insertDataOption='INSERT_ROWS' if rows_left > 1 else 'OVERWRITE',
                body={'values': chunk},
            ).execute()
            rows_left += len(chunk)

        if updates or appends:
            self._add_stats(spreadsheet_id, sheet_name, sheet_id, program_type, before_write)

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
