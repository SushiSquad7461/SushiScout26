"""In-memory Firestore and Google Sheets, for tests that need real behavior.

A mock can count calls, but it cannot show that a row was lost. These fakes keep
the rows and the documents, so a test can interleave two function instances and
then look at the sheet."""

import copy
import itertools
import json
import re
import threading

from google.api_core.exceptions import AlreadyExists, FailedPrecondition, NotFound
from google.cloud.firestore import DELETE_FIELD
from googleapiclient.errors import HttpError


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

class FakeSnapshot:
    def __init__(self, ref, data, update_time):
        self.id, self.exists, self.update_time = ref.id, data is not None, update_time
        self._data = copy.deepcopy(data)

    def to_dict(self):
        return copy.deepcopy(self._data)


class FakeDocument:
    def __init__(self, db, collection, doc_id):
        assert doc_id and '/' not in doc_id, f'invalid document id {doc_id!r}'
        self.db, self.path, self.id = db, (collection, doc_id), doc_id

    def get(self):
        with self.db.lock:
            return FakeSnapshot(self, self.db.docs.get(self.path), self.db.versions.get(self.path))

    def create(self, data):
        with self.db.lock:
            if self.path in self.db.docs:
                raise AlreadyExists(str(self.path))
            self._write(data)

    def set(self, data, merge=False):
        with self.db.lock:
            self._write(_merge(self.db.docs.get(self.path, {}), data) if merge else data)

    def update(self, data, option=None):
        with self.db.lock:
            self._check(option)
            merged = {**self.db.docs[self.path], **data}
            self._write({k: v for k, v in merged.items() if v is not DELETE_FIELD})

    def delete(self, option=None):
        with self.db.lock:
            if option is not None:
                self._check(option)
            self._write(None)

    def _check(self, update_time):
        if self.path not in self.db.docs:
            raise NotFound(str(self.path))
        if update_time is not None and update_time != self.db.versions[self.path]:
            raise FailedPrecondition(str(self.path))

    def _write(self, data):
        if data is None:
            self.db.docs.pop(self.path, None)
        else:
            self.db.docs[self.path] = copy.deepcopy(data)
        self.db.versions[self.path] = next(self.db.clock)
        self.db.changed.notify_all()


class FakeQuery:
    def __init__(self, db, collection, filters=()):
        self.db, self.collection, self.filters = db, collection, filters

    def where(self, field, op, value):
        assert op == '=='
        return FakeQuery(self.db, self.collection, (*self.filters, (field, value)))

    def stream(self):
        with self.db.lock:
            return iter([
                FakeDocument(self.db, *path).get()
                for path, data in sorted(self.db.docs.items())
                if path[0] == self.collection
                and all(data.get(f) == v for f, v in self.filters)
            ])


class FakeCollection(FakeQuery):
    def document(self, doc_id):
        return FakeDocument(self.db, self.collection, doc_id)


def _merge(old, new):
    out = dict(old)
    for key, value in new.items():
        both = isinstance(value, dict) and isinstance(out.get(key), dict)
        out[key] = _merge(out[key], value) if both else value
    return out


class FakeFirestore:
    def __init__(self):
        self.docs, self.versions, self.clock = {}, {}, itertools.count(1)
        self.lock = threading.RLock()
        self.changed = threading.Condition(self.lock)

    def collection(self, name):
        return FakeCollection(self, name)

    @staticmethod
    def write_option(last_update_time):
        return last_update_time

    def get_all(self, refs):
        return iter([ref.get() for ref in {r.path: r for r in refs}.values()])

    def ids(self, collection):
        return [doc_id for name, doc_id in self.docs if name == collection]


# --- Google Sheets -----------------------------------------------------------

READS = {'get', 'values.get'}


class _Request:
    def __init__(self, book, kind, fn):
        self.book, self.kind, self.fn = book, kind, fn

    def execute(self):
        return self.book.run(self.kind, self.fn)


class FakeSpreadsheet:
    """One workbook, behind the googleapiclient call chain.

    `before` and `after` map a call kind to a function that runs around that
    call. The function can raise an error, or run another instance."""

    def __init__(self):
        self.tabs, self.calls = {}, []
        self.before, self.after = {}, {}
        self.lock = threading.RLock()

    # Test side.
    def add_tab(self, title, rows=(), sheet_id=None, styled=True):
        self.tabs[title] = {
            'id': sheet_id if sheet_id is not None else 100 + len(self.tabs),
            'rows': [list(r) for r in rows], 'columns': 26,
            'frozen': 1 if styled else 0,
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
                    'gridProperties': {'columnCount': tab['columns'],
                                       'frozenRowCount': tab['frozen']},
                }} for title, tab in self.tabs.items()
            ]}
        return _Request(self, 'get', fn)

    def batchUpdate(self, spreadsheetId, body):
        def fn():
            backup = copy.deepcopy(self.tabs)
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
        if kind == 'addSheet':
            props = request['properties']
            if props['title'] in self.tabs:
                raise http_error(400, f"A sheet with the name \"{props['title']}\" already exists.")
            self.add_tab(props['title'], sheet_id=props.get('sheetId'), styled=False)
            return {'addSheet': {'properties': {
                'sheetId': self.tabs[props['title']]['id'], 'title': props['title']}}}
        if kind == 'updateCells':
            tab = self._by_id(request['start']['sheetId'])
            for i, row in enumerate(request['rows'], start=request['start'].get('rowIndex', 0)):
                self._write(tab, i, [
                    next(iter(v['userEnteredValue'].values())) for v in row['values']])
        elif kind == 'deleteDimension':
            span = request['range']
            del self._by_id(span['sheetId'])['rows'][span['startIndex']:span['endIndex']]
        elif kind == 'updateSheetProperties':
            grid = request['properties'].get('gridProperties', {})
            tab = self._by_id(request['properties']['sheetId'])
            tab['frozen'] = grid.get('frozenRowCount', tab['frozen'])
            tab['columns'] = grid.get('columnCount', tab['columns'])
        return {}

    @staticmethod
    def _write(tab, index, row):
        for cell in row:
            assert cell is None or isinstance(cell, (str, int, float)), f'bad cell {cell!r}'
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
                rows = [[str(c) for c in r] for r in rows]
            rows = copy.deepcopy(rows)
            while rows and not any(c != '' for c in rows[-1]):
                rows.pop()
            return {'values': rows} if rows else {}
        return _Request(self.book, 'values.get', fn)

    def append(self, spreadsheetId, range, valueInputOption, insertDataOption, body):
        assert (valueInputOption, insertDataOption) == ('RAW', 'INSERT_ROWS')

        def fn():
            tab, _ = self.book._range(range)
            first = len(tab['rows'])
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
