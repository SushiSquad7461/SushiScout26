"""Membership changes that happen at the same moment, against the real
Firestore client library. The in-memory fake cannot show a conflict.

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

Code = https_fn.FunctionsErrorCode


@unittest.skipUnless(os.environ.get('FIRESTORE_EMULATOR_HOST'), 'needs the Firestore emulator')
class TestMembershipOnEmulator(unittest.TestCase):

    def setUp(self):
        from google.auth.credentials import AnonymousCredentials
        from google.cloud import firestore

        self.db = firestore.Client(project='demo-sushiscout', credentials=AnonymousCredentials())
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
        """Create the team. Each uid gets a suffix, because the tests share one database."""
        self.team.set({'name': '254', 'inviteCode': self.code, 'memberCount': len(roles)})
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
            req = Mock(data=data, auth=Mock(uid=self.uid(person)))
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

    def test_two_admins_cannot_both_leave(self):
        self.seed(alice='admin', bob='admin', sam='member')
        results = self.at_once(('leave_team', 'alice', {'teamId': self.team_id}),
                               ('leave_team', 'bob', {'teamId': self.team_id}))
        self.assertEqual(sorted(results, key=str),
                         sorted(['ok', Code.FAILED_PRECONDITION], key=str))
        self.assertCountIsRight(2)

    def test_a_double_tap_on_promote_is_not_an_error(self):
        self.seed(alice='admin', bob='member')
        data = {'teamId': self.team_id, 'userId': self.uid('bob')}
        results = self.at_once(*[('promote_team_member', 'alice', data)] * 3)
        self.assertEqual(results, ['ok'] * 3)
        self.assertEqual(self.claims[self.uid('bob')], {self.team_id: 'admin'})
        self.assertCountIsRight(2)

    def test_promote_and_remove_at_once_agree(self):
        self.seed(alice='admin', bob='member')
        data = {'teamId': self.team_id, 'userId': self.uid('bob')}
        promoted, removed = self.at_once(('promote_team_member', 'alice', data),
                                         ('remove_team_member', 'alice', data))
        member = self.team.collection('members').document(self.uid('bob')).get()
        if removed == 'ok':
            self.assertEqual((member.exists, self.claims[self.uid('bob')]), (False, {}))
            self.assertIn(promoted, ('ok', Code.NOT_FOUND))
            self.assertCountIsRight(1)
        else:
            self.assertEqual((promoted, removed), ('ok', Code.FAILED_PRECONDITION))
            self.assertEqual(member.get('role'), 'admin')
            self.assertEqual(self.claims[self.uid('bob')], {self.team_id: 'admin'})
            self.assertCountIsRight(2)


if __name__ == '__main__':
    unittest.main()
