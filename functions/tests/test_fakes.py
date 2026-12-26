"""The Firestore behavior that main.py and the Sheets lease depend on.

The same steps run on the in-memory fake here, and on the real client library in
test_membership_emulator.py. So the fake cannot be more lenient than Firestore
without a test that says so."""

import time
import unittest
import uuid

from google.api_core.exceptions import AlreadyExists, FailedPrecondition, NotFound
from google.cloud.firestore import DELETE_FIELD, SERVER_TIMESTAMP, Increment

from tests.fakes import FakeFirestore


class FirestoreContract:
    """Mix in with TestCase, and set `self.db` before super().setUp()."""

    def setUp(self):
        super().setUp()
        self.docs = self.db.collection(f'contract-{uuid.uuid4().hex}')
        self.ref = self.docs.document('a')

    def stored(self, ref=None):
        return (ref or self.ref).get().to_dict()

    def test_merge_changes_only_the_entries_it_names(self):
        """leave_team depends on this: a map without a team keeps the team."""
        self.ref.set({'name': 'Bob', 'teams': {'t1': 'admin', 't2': 'member'}})
        self.ref.set({'teams': {'t2': 'admin', 't3': 'member'}}, merge=True)
        self.assertEqual(self.stored(), {
            'name': 'Bob', 'teams': {'t1': 'admin', 't2': 'admin', 't3': 'member'}})

        self.ref.set({'teams': {'t1': DELETE_FIELD}}, merge=True)
        self.assertEqual(self.stored()['teams'], {'t2': 'admin', 't3': 'member'})

    def test_merge_with_an_empty_map_or_an_absent_entry(self):
        self.ref.set({'teams': {'t1': DELETE_FIELD}, 'current': None}, merge=True)
        self.assertEqual(self.stored(), {'current': None})
        self.ref.set({'teams': {'t1': 'admin'}}, merge=True)
        self.ref.set({'teams': {'t1': DELETE_FIELD}}, merge=True)
        self.assertEqual(self.stored(), {'current': None, 'teams': {}})
        self.ref.set({'teams': {'t1': 'admin'}}, merge=True)
        self.ref.set({'teams': {}}, merge=True)
        self.assertEqual(self.stored(), {'current': None, 'teams': {}})

    def test_set_without_merge_replaces_the_document(self):
        self.ref.set({'a': 1, 'b': {'c': 2}})
        self.ref.set({'b': {}})
        self.assertEqual(self.stored(), {'b': {}})
        with self.assertRaises(ValueError):
            self.ref.set({'b': {'c': DELETE_FIELD}})

    def test_update_replaces_a_nested_map(self):
        """The release of a lease depends on this, to drop the finished marks."""
        self.ref.set({'pending': {'r1': 'x', 'r2': 'y'}, 'holder': 'me', 'n': 1})
        self.ref.update({'pending': {'r2': 'y'}, 'holder': DELETE_FIELD})
        self.assertEqual(self.stored(), {'pending': {'r2': 'y'}, 'n': 1})
        with self.assertRaises(ValueError):
            self.ref.update({'pending': {'r2': DELETE_FIELD}})

    def test_writes_to_a_document_that_does_or_does_not_exist(self):
        with self.assertRaises(NotFound):
            self.ref.update({'a': 1})
        self.ref.delete()
        self.ref.create({'a': 1})
        with self.assertRaises(AlreadyExists):
            self.ref.create({'a': 2})
        self.assertEqual(self.stored(), {'a': 1})

    def test_a_batch_applies_completely_or_not_at_all(self):
        """join_team depends on this: a double tap must not count twice."""
        team = self.docs.document('team')
        team.set({'memberCount': 1})
        for expected in (None, AlreadyExists):
            batch = self.db.batch()
            batch.update(team, {'memberCount': Increment(1)})
            batch.create(self.ref, {'role': 'member'})
            if expected:
                with self.assertRaises(expected):
                    batch.commit()
            else:
                batch.commit()
        self.assertEqual(self.stored(team), {'memberCount': 2})

    def test_a_precondition_fails_after_any_change(self):
        self.ref.set({'role': 'member'})
        seen = self.ref.get()
        self.ref.set({'role': 'admin'})
        self.ref.set({'role': 'member'})  # the same data again, but it changed
        unchanged = self.db.write_option(last_update_time=seen.update_time)
        for write in (lambda: self.ref.update({'role': 'x'}, option=unchanged),
                      lambda: self.ref.delete(option=unchanged)):
            with self.assertRaises(FailedPrecondition):
                write()
        self.assertEqual(self.stored(), {'role': 'member'})

        self.ref.delete(option=self.db.write_option(
            last_update_time=self.ref.get().update_time))
        self.assertFalse(self.ref.get().exists)
        with self.assertRaises((FailedPrecondition, NotFound)):
            self.ref.delete(option=unchanged)

    def test_a_write_that_changes_nothing_passes_a_precondition(self):
        """That is why transfer_team_ownership also writes `ownerSince`."""
        self.ref.set({'role': 'admin'})
        seen = self.ref.get()
        self.ref.update({'role': 'admin'})
        unchanged = self.db.write_option(last_update_time=seen.update_time)
        self.ref.update({'role': 'member'}, option=unchanged)

        seen = self.ref.get()
        self.ref.update({'ownerSince': SERVER_TIMESTAMP})
        first = self.stored()['ownerSince']
        time.sleep(0.002)  # the emulator counts in whole milliseconds
        self.ref.update({'ownerSince': SERVER_TIMESTAMP})
        self.assertGreater(self.stored()['ownerSince'], first)
        with self.assertRaises(FailedPrecondition):
            self.ref.update({'role': 'x'}, option=self.db.write_option(
                last_update_time=seen.update_time))

    def test_queries(self):
        for doc_id, team in (('a', 't1'), ('b', 't2'), ('c', 't1')):
            self.docs.document(doc_id).set({'teamId': team})
        self.docs.document('d').set({})
        self.ref.collection('members').document('m').set({'teamId': 't1'})

        def ids(found):
            return [doc.id for doc in found]
        self.assertEqual(ids(self.docs.get()), ['a', 'b', 'c', 'd'])
        query = self.docs.where('teamId', '==', 't1')
        self.assertEqual(ids(query.stream()), ['a', 'c'])
        self.assertEqual(ids(query.limit(1).get()), ['a'])
        self.assertEqual(ids(self.docs.where('teamId', '==', None).get()), [])
        self.assertEqual(ids(self.ref.collection('members').get()), ['m'])
        self.assertEqual(
            {doc.id: doc.exists for doc in self.db.get_all(
                [self.ref, self.docs.document('none')])}, {'a': True, 'none': False})


class TestFakeFirestore(FirestoreContract, unittest.TestCase):
    def setUp(self):
        self.db = FakeFirestore()
        super().setUp()


if __name__ == '__main__':
    unittest.main()
