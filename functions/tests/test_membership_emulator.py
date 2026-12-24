"""Membership and team sheet changes that happen at the same moment, against the
real Firestore client library. The in-memory fake cannot make calls overlap.

Skipped unless the emulator runs. From the repo root:

    firebase emulators:exec --only firestore --project demo-sushiscout \\
        "cd functions && ./venv/bin/python -m pytest tests/test_membership_emulator.py"
"""

import os
import threading
import unittest
import uuid
from unittest.mock import Mock, patch

with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

from firebase_functions import https_fn  # noqa: E402
from google.api_core.exceptions import GoogleAPIError  # noqa: E402

from tests.test_fakes import FirestoreContract  # noqa: E402

Code = https_fn.FunctionsErrorCode

needs_emulator = unittest.skipUnless(
    os.environ.get('FIRESTORE_EMULATOR_HOST'), 'needs the Firestore emulator')


def _client():
    from google.auth.credentials import AnonymousCredentials
    from google.cloud import firestore

    return firestore.Client(project='demo-sushiscout', credentials=AnonymousCredentials())


@needs_emulator
class TestRealFirestore(FirestoreContract, unittest.TestCase):
    """The in-memory fake passes the same tests in test_fakes.py."""

    def setUp(self):
        self.db = _client()
        super().setUp()


@needs_emulator
class TestMembershipOnEmulator(unittest.TestCase):

    def setUp(self):
        self.db = _client()
        self.team_id, self.code = uuid.uuid4().hex, uuid.uuid4().hex[:8].upper()
        self.team = self.db.collection('teams').document(self.team_id)
        self.claims = {}
        for target, value in (
            ('main.get_db', Mock(return_value=self.db)),
            ('main._set_team_claims', lambda uid, teams: self.claims.update({uid: dict(teams)})),
            ('main.fb_auth.get_user', Mock()),
        ):
            patcher = patch(target, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def seed(self, **roles):
        """Create a team that alice owns. Each uid gets a suffix, because the
        tests share one database."""
        self.team.set({'name': '254', 'inviteCode': self.code, 'memberCount': len(roles),
                       'ownerId': self.uid('alice')})
        for name, role in roles.items():
            uid = self.uid(name)
            self.team.collection('members').document(uid).set({'role': role, 'userId': uid})
            self.db.collection('users').document(uid).set(
                {'currentTeamId': self.team_id, 'teamMemberships': {self.team_id: role}})
            self.claims[uid] = {self.team_id: role}

    def uid(self, name):
        return f'{name}-{self.team_id}'

    def at_once(self, *calls):
        """Run (callable name, person, data) calls together. Returns 'ok' or
        the error code for each one."""
        start, results = threading.Barrier(len(calls)), [None] * len(calls)

        def work(i, name, person, data):
            req = Mock(data={'syncVersion': 1, **data}, auth=Mock(uid=self.uid(person)))
            req.auth.token = {'teams': {self.team_id: 'admin'}}
            start.wait()
            try:
                getattr(main, name).__wrapped__.__wrapped__(req)
                results[i] = 'ok'
            except https_fn.HttpsError as e:
                results[i] = e.code
            except Exception as e:  # noqa: BLE001 — a thread cannot fail the test itself
                results[i] = repr(e)

        threads = [threading.Thread(target=work, args=(i, *call)) for i, call in enumerate(calls)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=60)
        return results

    def assertCountIsRight(self, expected):
        self.assertEqual(len(self.team.collection('members').get()), expected)
        self.assertEqual(self.team.get().get('memberCount'), expected)

    def test_a_double_tap_on_join_counts_once(self):
        self.seed(alice='admin')
        results = self.at_once(*[('join_team', 'bob', {'inviteCode': self.code})] * 4)
        self.assertEqual(sorted(results, key=str),
                         sorted(['ok'] + [Code.ALREADY_EXISTS] * 3, key=str))
        self.assertCountIsRight(2)

    def test_a_whole_team_can_join_at_once(self):
        self.seed(alice='admin')
        results = self.at_once(
            *[('join_team', f'scout{i}', {'inviteCode': self.code}) for i in range(20)])
        self.assertEqual(results, ['ok'] * 20)
        self.assertCountIsRight(21)

    def test_a_double_tap_on_leave_counts_once(self):
        self.seed(alice='admin', bob='member')
        results = self.at_once(*[('leave_team', 'bob', {'teamId': self.team_id})] * 3)
        self.assertEqual(results.count('ok'), 1, results)
        self.assertCountIsRight(1)

    def assertOwnerIsAnAdmin(self):
        owner = self.team.get().get('ownerId')
        member = self.team.collection('members').document(owner).get()
        self.assertTrue(member.exists, 'the owner is not in the team')
        self.assertEqual(member.get('role'), 'admin')
        self.assertEqual(self.claims[owner], {self.team_id: 'admin'})

    def about(self, name, **extra):
        return {'teamId': self.team_id, 'userId': self.uid(name), **extra}

    def test_a_double_tap_on_an_owner_action_is_harmless(self):
        self.seed(alice='admin', bob='member')
        promote = ('set_team_member_role', 'alice', self.about('bob', role='admin'))
        self.assertEqual(self.at_once(*[promote] * 3), ['ok'] * 3)
        self.assertEqual(self.claims[self.uid('bob')], {self.team_id: 'admin'})

        transfer = ('transfer_team_ownership', 'alice', self.about('bob'))
        results = self.at_once(*[transfer] * 3)
        self.assertIn('ok', results)
        self.assertLessEqual(set(results), {'ok', Code.PERMISSION_DENIED})
        self.assertEqual(self.team.get().get('ownerId'), self.uid('bob'))
        self.assertOwnerIsAnAdmin()

    def test_the_team_always_has_an_owner(self):
        """Each call can pick bob as the owner, or take him away. Whatever the
        order, the owner must be an admin of the team at the end."""
        for bob in ('member', 'admin'):
            for rival in (('leave_team', 'bob', {'teamId': None}),
                          ('remove_team_member', 'alice', self.about('bob')),
                          ('set_team_member_role', 'alice', self.about('bob', role='member'))):
                with self.subTest(bob=bob, rival=rival[0]):
                    self.team_id = uuid.uuid4().hex
                    self.team = self.db.collection('teams').document(self.team_id)
                    self.seed(alice='admin', bob=bob)
                    name, caller, extra = rival
                    data = self.about('bob', **{k: v for k, v in extra.items() if k == 'role'})
                    results = self.at_once(
                        ('transfer_team_ownership', 'alice', self.about('bob')),
                        (name, caller, data))
                    self.assertTrue(all(r == 'ok' or isinstance(r, Code) for r in results), results)
                    self.assertOwnerIsAnAdmin()
                    self.assertCountIsRight(len(self.team.collection('members').get()))

    def test_a_double_tap_on_remove_applies_once(self):
        for role in ('member', 'admin'):
            with self.subTest(role=role):
                self.team_id = uuid.uuid4().hex
                self.team = self.db.collection('teams').document(self.team_id)
                self.seed(alice='admin', bob=role)
                remove = ('remove_team_member', 'alice', self.about('bob'))
                results = self.at_once(*[remove] * 3)
                self.assertEqual(sorted(results, key=str),
                                 sorted(['ok'] + [Code.NOT_FOUND] * 2, key=str))
                self.assertEqual(self.claims[self.uid('bob')], {})
                self.assertCountIsRight(1)

    def test_a_delete_leaves_nobody_in_the_team(self):
        """A double tap, while scouts join and another one leaves."""
        self.seed(alice='admin', bob='member', dana='admin')
        self.db.collection('matches').document(f'{self.team_id}_e_qm1_1').set({'teamId': self.team_id})
        delete = ('delete_team', 'alice', {'teamId': self.team_id, 'name': '254'})
        results = self.at_once(
            delete, delete, ('leave_team', 'bob', {'teamId': self.team_id}),
            *[('join_team', f'scout{i}', {'inviteCode': self.code}) for i in range(6)])

        self.assertIn('ok', results[:2], results)
        self.assertTrue(all(r == 'ok' or isinstance(r, Code) for r in results), results)
        self.assertFalse(self.team.get().exists)
        self.assertEqual(self.team.collection('members').get(), [])
        self.assertEqual(self.db.collection('matches').where('teamId', '==', self.team_id).get(), [])
        for uid, teams in self.claims.items():
            self.assertEqual(teams, {}, uid)
            self.assertFalse(self.db.collection('users').document(uid).get().get('teamMemberships'), uid)

    def test_nobody_is_left_in_a_team_that_was_deleted(self):
        """With few members the delete is fast, so a join can land inside it."""
        for _ in range(25):
            self.team_id, self.code = uuid.uuid4().hex, uuid.uuid4().hex[:8].upper()
            self.team = self.db.collection('teams').document(self.team_id)
            self.seed(alice='admin')
            results = self.at_once(
                ('delete_team', 'alice', {'teamId': self.team_id, 'name': '254'}),
                *[('join_team', f'scout{i}', {'inviteCode': self.code}) for i in range(4)])
            self.assertTrue(all(r == 'ok' or isinstance(r, Code) for r in results), results)
            if results[0] == 'ok':
                self.assertEqual([m.id for m in self.team.collection('members').get()], [])
                self.assertFalse(self.team.get().exists)

    def test_promote_and_remove_at_once_agree(self):
        self.seed(alice='admin', bob='member')
        promoted, removed = self.at_once(
            ('set_team_member_role', 'alice', self.about('bob', role='admin')),
            ('remove_team_member', 'alice', self.about('bob')))
        # The owner may remove an admin, so the removal applies in both orders.
        self.assertEqual(removed, 'ok')
        self.assertIn(promoted, ('ok', Code.NOT_FOUND))
        self.assertEqual(self.claims[self.uid('bob')], {})
        self.assertCountIsRight(1)

    def connect_a_sheet(self, before_the_write):
        """Connect a sheet to the team, and call `before_the_write` in each attempt,
        between the reads of the transaction and its commit."""
        db = _client()
        real_transaction = db.transaction

        def transaction(**kwargs):
            result = real_transaction(**kwargs)
            real_set = result.set

            def set_later(*args, **kwargs):
                before_the_write()
                real_set(*args, **kwargs)
            result.set = set_later
            return result
        db.transaction = transaction
        return main._claim_sheet_for_team(db, self.team_id, f'sheet-{self.team_id}')

    def test_a_whole_team_can_join_while_a_sheet_connects(self):
        """Neither side may wait for the other one, or make it start again."""
        self.seed(alice='admin')
        attempts = []

        def join():
            attempts.append(self.at_once(
                *[('join_team', f'scout{len(attempts)}-{i}', {'inviteCode': self.code})
                  for i in range(15)]))
        self.assertTrue(self.connect_a_sheet(join))
        self.assertEqual(attempts, [['ok'] * 15])
        self.assertCountIsRight(16)

    def test_a_sheet_that_connects_during_a_delete_does_not_stay(self):
        """The connection reads before the delete, and commits when the delete is
        over, or waits for this transaction."""
        self.seed(alice='admin')
        deletes = []
        thread = threading.Thread(target=lambda: deletes.extend(self.at_once(
            ('delete_team', 'alice', {'teamId': self.team_id, 'name': '254'}))))

        def delete():
            if not deletes and not thread.is_alive():
                thread.start()
                thread.join(timeout=1)
        try:
            connected = self.connect_a_sheet(delete)
        except https_fn.HttpsError as e:
            connected = e.code
        thread.join(timeout=60)
        self.assertEqual(deletes, ['ok'])
        self.assertIn(connected, (True, Code.FAILED_PRECONDITION))
        self.assertFalse(self.team.get().exists)
        self.assertFalse(self.db.collection('teamSettings').document(self.team_id).get().exists)

    def test_one_sheet_never_gets_two_teams(self):
        """And each call gets an answer, not "try again"."""
        for _ in range(3):
            sheet, teams = uuid.uuid4().hex, [f'{n}-{uuid.uuid4().hex}' for n in range(4)]
            for team in teams:
                self.db.collection('teams').document(team).set({'inviteCode': 'CODE1234'})
            start, results = threading.Barrier(len(teams)), {}

            def connect(team):
                db = _client()
                start.wait()
                try:
                    results[team] = main._claim_sheet_for_team(db, team, sheet)
                except (GoogleAPIError, ValueError) as e:
                    results[team] = e

            threads = [threading.Thread(target=connect, args=(team,)) for team in teams]
            for t in threads:
                t.start()
            for t in threads:
                t.join(timeout=60)
            settings = self.db.collection('teamSettings')
            holders = {doc.id for doc in settings.where('googleSheetId', '==', sheet).get()}
            self.assertEqual(results.keys(), set(teams), 'a call did not finish')
            self.assertEqual(sorted(map(str, results.values())), ['False'] * 3 + ['True'])
            self.assertEqual(holders, {team for team, result in results.items() if result is True})


if __name__ == '__main__':
    unittest.main()
