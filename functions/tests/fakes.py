"""In-memory Firestore and Google Sheets, for tests that need real behavior.

A mock accepts any write, so it cannot show what a write leaves behind. These
fakes keep the documents and the rows, so a test can interleave two function
instances and then look at the result.

A fake that is more lenient than Firestore hides bugs. FirestoreContract in
test_fakes.py runs the same steps on this fake and, in the emulator tests, on
the real client. If you teach the fake something new, add it there."""

import copy
import itertools
import json
import re
import threading
from datetime import datetime, timedelta, timezone

from google.api_core.exceptions import Aborted, AlreadyExists, FailedPrecondition, NotFound
from google.cloud.firestore import DELETE_FIELD, SERVER_TIMESTAMP, Increment
from googleapiclient.errors import HttpError

from services.sheet_style import STATS_KEY, STYLE_KEY


def http_error(status, message='error', reason=None):
    """An HttpError with a body in the shape Google sends."""
    class Resp(dict):
        pass

    resp = Resp()
    resp.status = status
    resp.reason = message
    error = {'code': status, 'message': message}
    if reason:
        error['errors'] = [{'reason': reason, 'message': message}]
    return HttpError(resp, json.dumps({'error': error}).encode())


# --- Firestore ---------------------------------------------------------------

def _holds_delete(value):
    return value is DELETE_FIELD or (
        isinstance(value, dict) and any(map(_holds_delete, value.values())))


class FakeSnapshot:
    def __init__(self, ref, data, update_time):
        self.reference, self.id = ref, ref.id
        self.exists, self.update_time = data is not None, update_time
        self._data = copy.deepcopy(data)

    def to_dict(self):
        return copy.deepcopy(self._data)


class FakeDocument:
    def __init__(self, db, path):
        assert path.count('/') % 2 and all(path.split('/')), f'invalid document path {path!r}'
        self.db, self.path, self.id = db, path, path.rsplit('/', 1)[-1]

    def collection(self, name):
        return FakeQuery(self.db, f'{self.path}/{name}')

    def get(self, transaction=None):
        with self.db.lock:
            found = FakeSnapshot(
                self, self.db.docs.get(self.path), self.db.update_time(self.path))
        if transaction is not None:
            transaction.reads.append((lambda: [self.get()], _fingerprint([found])))
        return found

    def _write(self, kind, *args, **kwargs):
        batch = self.db.batch()
        getattr(batch, kind)(self, *args, **kwargs)
        batch.commit()

    def create(self, data):
        self._write('create', data)

    def set(self, data, merge=False):
        self._write('set', data, merge=merge)

    def update(self, data, option=None):
        self._write('update', data, option=option)

    def delete(self, option=None):
        self._write('delete', option=option)


class FakeQuery:
    def __init__(self, db, path, filters=(), limit=None):
        self.db, self.path, self.filters, self.count = db, path, filters, limit

    def document(self, doc_id=None):
        doc_id = doc_id or f'auto{next(self.db.ids_made)}'
        assert '/' not in doc_id, f'invalid document id {doc_id!r}'
        return FakeDocument(self.db, f'{self.path}/{doc_id}')

    def where(self, field, op, value):
        assert op == '==', 'the fake supports equality only'
        return FakeQuery(self.db, self.path, (*self.filters, (field, value)), self.count)

    def limit(self, count):
        return FakeQuery(self.db, self.path, self.filters, count)

    def select(self, fields):
        assert not list(fields), 'the fake selects no fields, only the ids'
        return self

    def get(self, transaction=None):
        with self.db.lock:
            found = [
                FakeDocument(self.db, path).get()
                for path, data in sorted(self.db.docs.items())
                if path.rpartition('/')[0] == self.path
                and all(f in data and data[f] == v for f, v in self.filters)
            ][:self.count]
        if transaction is not None:
            transaction.reads.append((self.get, _fingerprint(found)))
        return found

    def stream(self):
        return iter(self.get())


def _fingerprint(snapshots):
    return [(s.id, s.update_time) for s in snapshots]


class FakeBatch:
    """Writes that apply together on commit. If one fails, none of them apply."""

    def __init__(self, db):
        self.db, self.writes = db, []

    def create(self, ref, data):
        def write(docs):
            if ref.path in docs:
                raise AlreadyExists(ref.path)
            docs[ref.path] = self._merged({}, data)
        self.writes.append(write)

    def set(self, ref, data, merge=False):
        if not merge and _holds_delete(data):
            raise ValueError('Cannot apply DELETE_FIELD in a set request without merge')

        def write(docs):
            docs[ref.path] = self._merged(docs.get(ref.path, {}) if merge else {}, data)
        self.writes.append(write)

    def update(self, ref, data, option=None):
        assert data and not any('.' in key for key in data), 'the fake supports no field paths'
        if any(isinstance(v, dict) and _holds_delete(v) for v in data.values()):
            raise ValueError('Cannot update with nest delete')

        def write(docs):
            self._check(docs, ref, option)
            if ref.path not in docs:
                raise NotFound(ref.path)
            # Unlike a merge, this replaces a nested map.
            old = docs[ref.path]
            docs[ref.path] = {
                key: value for key, value in {
                    **old, **{k: self._resolved(old.get(k), v) for k, v in data.items()},
                }.items() if value is not DELETE_FIELD}
        self.writes.append(write)

    def delete(self, ref, option=None):
        def write(docs):
            self._check(docs, ref, option)
            docs.pop(ref.path, None)
        self.writes.append(write)

    def commit(self):
        self.db.commit(self.writes)
        self.writes = []

    def _check(self, docs, ref, option):
        if option is None:
            return
        if ref.path not in docs:
            raise NotFound(ref.path)
        if option['last_update_time'] != self.db.update_time(ref.path):
            raise FailedPrecondition(ref.path)

    def _resolved(self, old, value):
        if isinstance(value, Increment):
            return (old or 0) + value.value
        if value is SERVER_TIMESTAMP:
            return self.db.now()
        if isinstance(value, dict):
            return {k: self._resolved(None, v) for k, v in value.items()}
        return value if value is DELETE_FIELD else copy.deepcopy(value)

    def _merged(self, old, new):
        out = copy.deepcopy(old)
        for key, value in new.items():
            if value is DELETE_FIELD:
                out.pop(key, None)
            elif isinstance(value, dict) and value:
                inner = out.get(key)
                merged = self._merged(inner if isinstance(inner, dict) else {}, value)
                if merged or key in out:  # a delete does not create the map
                    out[key] = merged
            else:
                out[key] = self._resolved(out.get(key), value)
        return out


class FakeTransaction(FakeBatch):
    """Its commit fails if a query that ran inside it now finds something else."""

    def __init__(self, db, max_attempts):
        super().__init__(db)
        self.reads, self.max_attempts = [], max_attempts

    def commit(self):
        with self.db.lock:
            if any(_fingerprint(read()) != found for read, found in self.reads):
                return False
            super().commit()
            return True


def transactional(function):
    """Stands in for firestore.transactional, with a FakeTransaction."""
    def run(transaction):
        for _ in range(transaction.max_attempts):
            transaction.reads, transaction.writes = [], []
            result = function(transaction)
            if transaction.commit():
                return result
        raise ValueError(f'Failed to commit transaction in {transaction.max_attempts} '
                         'attempts.') from Aborted('contention')
    return run


class FakeFirestore:
    """`docs` maps a path such as 'teams/t1/members/bob' to its data. A test may
    read it and change it directly."""

    def __init__(self, docs=None):
        self.docs = copy.deepcopy(docs or {})
        self.versions, self.clock, self.ids_made = {}, itertools.count(1), itertools.count(1)
        self.started = datetime.now(timezone.utc)
        self.lock = threading.RLock()
        self.changed = threading.Condition(self.lock)

    def collection(self, name):
        return FakeQuery(self, name)

    def batch(self):
        return FakeBatch(self)

    def transaction(self, max_attempts=5):
        return FakeTransaction(self, max_attempts)

    @staticmethod
    def write_option(*, last_update_time):
        return {'last_update_time': last_update_time}

    def get_all(self, refs):
        return iter([ref.get() for ref in {r.path: r for r in refs}.values()])

    def ids(self, collection):
        return [doc.id for doc in self.collection(collection).get()]

    def now(self):
        """A server timestamp. No two writes get the same one."""
        return self.started + timedelta(microseconds=next(self.clock))

    def update_time(self, path):
        # With the data, because a test may change `docs` directly.
        return self.versions.get(path, 0), copy.deepcopy(self.docs.get(path))

    def commit(self, writes):
        with self.lock:
            after = dict(self.docs)
            for write in writes:
                write(after)
            for path in {*self.docs, *after}:
                old, new = self.docs.get(path), after.get(path)
                # A write that changes nothing keeps the update time.
                if old is not new and old != new:
                    self.versions[path] = next(self.clock)
            self.docs.clear()
            self.docs.update(after)
            self.changed.notify_all()


# --- Google Sheets -----------------------------------------------------------

READS = {'get', 'values.get'}
# The requests of spreadsheets.batchUpdate that sheets_service.py makes. The API
# rejects one that changes properties but does not list them in `fields`.
_WITH_FIELDS = {'updateCells', 'updateSheetProperties', 'updateSpreadsheetProperties',
                'updateDimensionProperties', 'repeatCell'}
_WITHOUT_FIELDS = {'addSheet', 'deleteDimension', 'insertDimension', 'setBasicFilter', 'addBanding',
                   'addConditionalFormatRule', 'deleteConditionalFormatRule', 'updateBorders',
                   'addChart', 'createDeveloperMetadata'}


class _Request:
    def __init__(self, book, kind, fn):
        self.book, self.kind, self.fn = book, kind, fn

    def execute(self):
        return self.book.run(self.kind, self.fn)


class FakeSheetsApi:
    """The workbooks that are shared with us, by spreadsheet id."""

    def __init__(self, books):
        self.books = books

    def spreadsheets(self):
        return _ById(self, lambda book: book)

    def book(self, spreadsheet_id):
        if spreadsheet_id not in self.books:
            raise http_error(404, 'Requested entity was not found.')
        return self.books[spreadsheet_id]


class _ById:
    """Passes each call on to the workbook that its spreadsheetId names."""

    def __init__(self, api, part):
        self.api, self.part = api, part

    def values(self):
        return _ById(self.api, lambda book: book.values())

    def __getattr__(self, name):
        def call(*, spreadsheetId, **kwargs):
            return getattr(self.part(self.api.book(spreadsheetId)), name)(spreadsheetId, **kwargs)
        return call


class FakeSpreadsheet:
    """One workbook, behind the googleapiclient call chain.

    `before` and `after` map a call kind to a function that runs around that
    call. The function can raise an error, or run another instance."""

    def __init__(self):
        self.tabs, self.calls = {}, []
        self.before, self.after = {}, {}
        self.lock = threading.RLock()

    # Test side.
    def add_tab(self, title, rows=(), sheet_id=None, styled=True, columns=26, rules=()):
        """A styled tab already has its colors and had its stats tab."""
        self.tabs[title] = {
            'id': sheet_id if sheet_id is not None else 100 + len(self.tabs),
            'rows': [list(r) for r in rows], 'columns': columns,
            'markers': {STYLE_KEY: 1, STATS_KEY: 2} if styled else {},
            'rules': list(rules), 'banding': [], 'filter': None, 'formulas': {}, 'charts': [],
        }

    def rows(self, title):
        return self.tabs[title]['rows']

    def count(self, reads):
        return sum((kind in READS) == reads for kind in self.calls)

    def run(self, kind, fn):
        self.calls.append(kind)
        if kind in self.before:
            self.before[kind]()
        with self.lock:
            result = fn()
        if kind in self.after:
            self.after[kind]()
        return result

    # googleapiclient side.
    def spreadsheets(self):
        return self

    def values(self):
        return _Values(self)

    def get(self, spreadsheetId, fields=None):
        def fn():
            return {'properties': {'title': 'Scouting'}, 'sheets': [
                {'properties': {
                    'title': title, 'sheetId': tab['id'],
                    'index': index, 'gridProperties': {'columnCount': tab['columns']}},
                 'developerMetadata': [{'metadataKey': key} for key in tab['markers']],
                 'conditionalFormats': copy.deepcopy(tab['rules']),
                 'charts': [{'chartId': i} for i, _ in enumerate(tab['charts'])],
                 'bandedRanges': [{'bandedRangeId': 1} for _ in tab['banding']],
                 **({'basicFilter': tab['filter']} if tab['filter'] else {}),
                 } for index, (title, tab) in enumerate(self.tabs.items())
            ]}
        return _Request(self, 'get', fn)

    def batchUpdate(self, spreadsheetId, body):
        def fn():
            backup = copy.deepcopy(self.tabs)
            kinds = {kind for r in body['requests'] for kind in r}
            # Google drops the colors of a chart that has no numbers yet.
            assert not {'addChart', 'addSheet'} <= kinds, 'add the charts in a later batch'
            try:
                return {'replies': [self._apply(*next(iter(r.items())))
                                    for r in body['requests']]}
            except Exception:
                self.tabs = backup  # one bad request rejects the whole batch
                raise
        return _Request(self, 'batchUpdate', fn)

    def _by_id(self, sheet_id):
        for tab in self.tabs.values():
            if tab['id'] == sheet_id:
                return tab
        raise http_error(400, f'No grid with id: {sheet_id}')

    def _apply(self, kind, request):
        if kind not in _WITH_FIELDS | _WITHOUT_FIELDS:
            raise http_error(400, f'Unknown name "{kind}"')
        if kind in _WITH_FIELDS and not request.get('fields'):
            raise http_error(400, "At least one field must be listed in 'fields'.")
        if kind == 'addSheet':
            props = request['properties']
            if props['title'] in self.tabs:
                raise http_error(400, f"A sheet with the name \"{props['title']}\" already exists.")
            self.add_tab(props['title'], sheet_id=props.get('sheetId'), styled=False,
                         columns=props.get('gridProperties', {}).get('columnCount', 26))
            return {'addSheet': {'properties': {
                'sheetId': self.tabs[props['title']]['id'], 'title': props['title']}}}
        if kind == 'updateCells':
            tab, left = self._by_id(request['start']['sheetId']), request['start'].get('columnIndex', 0)
            if tab.get('header_is_protected') and not request['start'].get('rowIndex', 0):
                raise http_error(400, 'You are trying to edit a protected cell or object.')
            for i, row in enumerate(request['rows'], start=request['start'].get('rowIndex', 0)):
                values = [v['userEnteredValue'] for v in row['values']]
                for column, value in enumerate(values, start=left):
                    if 'formulaValue' in value:
                        tab['formulas'][column] = value['formulaValue']
                self._write(tab, i, [None] * left + [v.get('stringValue') for v in values])
        elif kind == 'repeatCell' and 'userEnteredValue' in request['cell']:
            self._by_id(request['range']['sheetId'])['formulas'][
                request['range']['startColumnIndex']] = request['cell']['userEnteredValue']['formulaValue']
        elif kind == 'createDeveloperMetadata':
            data = request['developerMetadata']
            if any(data['metadataId'] in tab['markers'].values() for tab in self.tabs.values()):
                raise http_error(400, 'Developer metadata with this ID already exists.')
            self._by_id(data['location']['sheetId'])['markers'][data['metadataKey']] = data['metadataId']
        elif kind == 'addConditionalFormatRule':
            rules = self._by_id(request['rule']['ranges'][0]['sheetId'])['rules']
            if request['index'] > len(rules):
                raise http_error(400, 'No conditional format at this index.')
            rules.insert(request['index'], request['rule'])
        elif kind == 'deleteConditionalFormatRule':
            del self._by_id(request['sheetId'])['rules'][request['index']]
        elif kind == 'addBanding':
            tab = self._by_id(request['bandedRange']['range']['sheetId'])
            if tab['banding']:
                raise http_error(400, 'You cannot add alternating background colors to a range that has them.')
            tab['banding'].append(request['bandedRange'])
        elif kind == 'setBasicFilter':
            self._by_id(request['filter']['range']['sheetId'])['filter'] = request['filter']
        elif kind == 'addChart':
            anchor = request['chart']['position']['overlayPosition']['anchorCell']
            self._by_id(anchor['sheetId'])['charts'].append(request['chart'])
        elif kind == 'insertDimension':
            span = request['range']
            assert span['dimension'] == 'COLUMNS'
            tab, width = self._by_id(span['sheetId']), span['endIndex'] - span['startIndex']
            if span['startIndex'] >= tab['columns']:
                raise http_error(400, 'The insertion index is outside the grid')
            tab['columns'] += width
            for row in tab['rows']:
                if len(row) > span['startIndex']:
                    row[span['startIndex']:span['startIndex']] = [''] * width
        elif kind == 'deleteDimension':
            span = request['range']
            assert span['dimension'] == 'ROWS'
            del self._by_id(span['sheetId'])['rows'][span['startIndex']:span['endIndex']]
        elif kind == 'updateSheetProperties':
            grid = request['properties'].get('gridProperties', {})
            tab = self._by_id(request['properties']['sheetId'])
            tab['columns'] = grid.get('columnCount', tab['columns'])
        return {}

    @staticmethod
    def _write(tab, index, row):
        for cell in row:
            assert cell is None or isinstance(cell, (str, int, float)), f'bad cell {cell!r}'
        if len(row) > tab['columns']:
            raise http_error(400, 'The range exceeds the grid limits')
        while len(tab['rows']) <= index:
            tab['rows'].append([])
        old = tab['rows'][index]
        old += [''] * (len(row) - len(old))
        for i, cell in enumerate(row):
            if cell is not None:  # the API skips null and keeps the old value
                old[i] = cell

    def _range(self, a1):
        title, cells = re.fullmatch(r"'(.*)'!(.+)", a1).groups()
        title = title.replace("''", "'")
        if title not in self.tabs:
            raise http_error(400, f'Unable to parse range: {a1}')
        return self.tabs[title], cells


class _Values:
    def __init__(self, book):
        self.book = book

    def get(self, spreadsheetId, range, valueRenderOption='FORMATTED_VALUE', fields=None):
        def fn():
            tab, cells = self.book._range(range)
            rows = tab['rows'][:1] if cells == '1:1' else tab['rows']
            if cells == 'A:D':
                rows = [r[:4] for r in rows]
            if valueRenderOption == 'FORMATTED_VALUE':
                # As if somebody gave the numbers a format with separators.
                rows = [[f'{c:,}' if isinstance(c, int) else str(c) for c in r] for r in rows]
            rows = copy.deepcopy(rows)
            # The API leaves out the empty cells at the end of a row, and the
            # empty rows at the end.
            for row in rows:
                while row and row[-1] == '':
                    row.pop()
            while rows and not rows[-1]:
                rows.pop()
            return {'values': rows} if rows else {}
        return _Request(self.book, 'values.get', fn)

    def batchGet(self, spreadsheetId, ranges, valueRenderOption='FORMATTED_VALUE'):
        """Counts as one read, as it does for the quota."""
        reads = [self.get(spreadsheetId, r, valueRenderOption) for r in ranges]
        return _Request(self.book, 'values.get',
                        lambda: {'valueRanges': [read.fn() for read in reads]})

    def append(self, spreadsheetId, range, valueInputOption, insertDataOption, body):
        assert valueInputOption == 'RAW'

        def fn():
            tab, _ = self.book._range(range)
            first = len(tab['rows'])
            # Google gives an inserted row the look of the row above it.
            assert insertDataOption == ('INSERT_ROWS' if first > 1 else 'OVERWRITE')
            for i, row in enumerate(body['values']):
                self.book._write(tab, first + i, row)
            return {'updates': {'updatedRange': f"'x'!A{first + 1}:Y{first + 1}"}}
        return _Request(self.book, 'values.append', fn)

    def _update(self, data):
        for item in data:
            tab, cells = self.book._range(item['range'])
            first = int(re.match(r'[A-Z]*(\d+)', cells).group(1))
            for i, row in enumerate(item['values']):
                self.book._write(tab, first - 1 + i, row)
        return {}

    def update(self, spreadsheetId, range, valueInputOption, body):
        assert valueInputOption == 'RAW'
        return _Request(self.book, 'values.update',
                        lambda: self._update([{'range': range, **body}]))

    def batchUpdate(self, spreadsheetId, body):
        assert body['valueInputOption'] == 'RAW'
        return _Request(self.book, 'values.batchUpdate', lambda: self._update(body['data']))
