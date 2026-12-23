"""A small in-memory Firestore for the membership tests.

A MagicMock accepts any write, so it cannot show what a write leaves behind.
That hid a real bug: `set(..., merge=True)` merges nested maps, so a team that
was popped from `teamMemberships` stayed in the stored document. This fake
applies merge, DELETE_FIELD, and Increment the way Firestore does. It also
checks write preconditions, but it cannot show a transaction conflict. For
those, see test_membership_emulator.py."""

import copy
import itertools

from google.api_core.exceptions import AlreadyExists, FailedPrecondition, NotFound
from google.cloud.firestore_v1 import DELETE_FIELD, SERVER_TIMESTAMP, Increment


def _resolve(old, value):
    if isinstance(value, Increment):
        return (old or 0) + value.value
    if value is SERVER_TIMESTAMP:
        return 'SERVER_TIMESTAMP'
    return copy.deepcopy(value)


def _merge(target: dict, data: dict) -> None:
    for key, value in data.items():
        if value is DELETE_FIELD:
            target.pop(key, None)
        elif isinstance(value, dict) and value:
            if not isinstance(target.get(key), dict):
                target[key] = {}
            _merge(target[key], value)
        else:
            target[key] = _resolve(target.get(key), value)


class _Snapshot:
    def __init__(self, ref, data):
        self.reference = ref
        self.id = ref.id
        self.exists = data is not None
        self._data = copy.deepcopy(data)
        # The fake keeps no clock. "Not updated" means "holds the same data".
        self.update_time = copy.deepcopy(data)

    def to_dict(self):
        return copy.deepcopy(self._data)


class _Document:
    def __init__(self, db, path):
        self._db = db
        self.path = path
        self.id = path.rsplit('/', 1)[-1]

    def collection(self, name):
        return _Query(self._db, f'{self.path}/{name}')

    def get(self, transaction=None):
        return _Snapshot(self, self._db.docs.get(self.path))

    def set(self, data, merge=False):
        if not merge or self.path not in self._db.docs:
            self._db.docs[self.path] = {}
        _merge(self._db.docs[self.path], data)

    def update(self, data):
        if self.path not in self._db.docs:
            raise NotFound(self.path)
        for key, value in data.items():
            current = self._db.docs[self.path]
            if value is DELETE_FIELD:
                current.pop(key, None)
            else:
                current[key] = _resolve(current.get(key), value)

    def delete(self):
        self._db.docs.pop(self.path, None)


class _Query:
    def __init__(self, db, path, filters=(), limit=None):
        self._db, self._path = db, path
        self._filters, self._limit = tuple(filters), limit

    def document(self, doc_id=None):
        return _Document(
            self._db, f'{self._path}/{doc_id or f"auto{next(self._db.ids)}"}')

    def where(self, field, op, value):
        assert op == '==', 'the fake supports equality only'
        return _Query(self._db, self._path, (*self._filters, (field, value)), self._limit)

    def limit(self, count):
        return _Query(self._db, self._path, self._filters, count)

    def get(self, transaction=None):
        depth = self._path.count('/') + 1
        found = [
            _Snapshot(_Document(self._db, path), data)
            for path, data in sorted(self._db.docs.items())
            if path.startswith(f'{self._path}/') and path.count('/') == depth
            and all(data.get(f) == v for f, v in self._filters)
        ]
        return found[:self._limit]


class _Writes:
    """A batch or a transaction: writes apply together, on commit, and none of
    them apply if a precondition fails."""

    def __init__(self, db):
        self._db, self._checks, self._writes = db, [], []

    def create(self, ref, data):
        def check():
            if ref.path in self._db.docs:
                raise AlreadyExists(ref.path)
        self._checks.append(check)
        self.set(ref, data)

    def set(self, ref, data, merge=False):
        self._writes.append(lambda: ref.set(data, merge=merge))

    def update(self, ref, data, option=None):
        self._expect(ref, {'exists': True, **(option or {})})
        self._writes.append(lambda: ref.update(data))

    def delete(self, ref, option=None):
        self._expect(ref, option or {})
        self._writes.append(ref.delete)

    def _expect(self, ref, option):
        def check():
            stored = self._db.docs.get(ref.path)
            if option.get('exists') and stored is None:
                raise NotFound(ref.path)
            if 'last_update_time' in option and stored != option['last_update_time']:
                raise FailedPrecondition(ref.path)
        self._checks.append(check)

    def commit(self):
        for step in self._checks + self._writes:
            step()
        self._checks, self._writes = [], []


class FakeFirestore:
    def __init__(self, docs=None):
        self.docs = copy.deepcopy(docs or {})
        self.ids = itertools.count(1)

    def collection(self, name):
        return _Query(self, name)

    def batch(self):
        return _Writes(self)

    def transaction(self):
        return _Writes(self)

    @staticmethod
    def write_option(**option):
        return option


def fake_transactional(fn):
    """Stands in for firestore.transactional: commit only if `fn` returns."""
    def run(transaction, *args, **kwargs):
        result = fn(transaction, *args, **kwargs)
        transaction.commit()
        return result
    return run
