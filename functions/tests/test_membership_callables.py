"""Tests for the membership callables, and for the gate of every callable."""

import copy
import itertools
import json
import unittest
from unittest.mock import Mock, patch

with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

from firebase_functions import https_fn  # noqa: E402
from google.api_core.exceptions import (  # noqa: E402
    Aborted, FailedPrecondition, ServiceUnavailable)

from tests.fakes import (  # noqa: E402
    FakeBatch, FakeDocument, FakeFirestore, FakeQuery, FakeTransaction, transactional)


def _req(uid, data):
    r = Mock()
    r.auth = Mock(uid=uid) if uid else None
    # The app sends its sync version. A test can override it in `data`.
    r.data = {'syncVersion': 1, **data}
    return r


class TestCreateTeam(unittest.TestCase):
    def setUp(self):
        self.db = FakeFirestore()
        for target, value in (('main.get_db', Mock(return_value=self.db)),
                              ('main._set_team_claims', Mock())):
            patcher = patch(target, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def create(self, **data):
        return main.create_team.__wrapped__.__wrapped__(_req('uid1', data))

    @patch('main._generate_invite_code', return_value='ABCD1234')
    def test_creates_a_team_that_the_caller_owns(self, _code):
        self.db.docs['users/uid1'] = {'displayName': 'Ann', 'currentTeamId': 'old',
                                      'teamMemberships': {'old': 'member'}}
        result = self.create(name=' 254 ', isMasterTeam=True)

        team_id = result['teamId']
        main._set_team_claims.assert_called_once_with(
            'uid1', {'old': 'member', team_id: 'admin'})
        team = {'name': '254', 'inviteCode': 'ABCD1234', 'createdBy': 'uid1',
                'ownerId': 'uid1', 'isMasterTeam': True, 'memberCount': 1}
        self.assertEqual(result, {'teamId': team_id, **team})
        stored = self.db.docs[f'teams/{team_id}']
        self.assertIsNotNone(stored.pop('createdAt'))
        self.assertEqual(stored, team)
        member = self.db.docs[f'teams/{team_id}/members/uid1']
        self.assertIsNotNone(member.pop('joinedAt'))
        self.assertEqual(member, {'role': 'admin', 'userId': 'uid1'})
        self.assertEqual(self.db.docs['users/uid1'], {
            'displayName': 'Ann', 'currentTeamId': team_id,
            'teamMemberships': {'old': 'member', team_id: 'admin'}})

    def test_the_name_must_be_a_team_number(self):
        # The last three: too long, a leading zero, and a digit that is not ASCII.
        for name in ('', None, 'Alpha', ['254'], '123456', '00042', '2٥5'):
            with self.subTest(name=name), self.assertRaises(https_fn.HttpsError) as cm:
                self.create(name=name)
            self.assertEqual(cm.exception.code,
                             https_fn.FunctionsErrorCode.INVALID_ARGUMENT)
        self.assertEqual(self.db.docs, {})


class _MemberManagementCase(unittest.TestCase):
    """alice owns teamA. dana is an admin of teamA. bob is a member of teamA
    and teamB."""

    def setUp(self):
        self.real_set_team_claims = main._set_team_claims
        self.db = FakeFirestore({
            'teams/teamA': {'name': '254', 'inviteCode': 'OLDCODE1', 'memberCount': 3,
                            'ownerId': 'alice', 'createdBy': 'alice'},
            'teams/teamA/members/alice': {'role': 'admin'},
            'teams/teamA/members/dana': {'role': 'admin'},
            'teams/teamA/members/bob': {'role': 'member'},
            'users/alice': {'currentTeamId': 'teamA', 'teamMemberships': {'teamA': 'admin'}},
            'users/dana': {'currentTeamId': 'teamA', 'teamMemberships': {'teamA': 'admin'}},
            'users/bob': {'currentTeamId': 'teamA', 'displayName': 'Bob',
                          'teamMemberships': {'teamA': 'member', 'teamB': 'member'}},
        })
        self.claims = {'alice': {'teamA': 'admin'}, 'dana': {'teamA': 'admin'},
                       'bob': {'teamA': 'member', 'teamB': 'member'}}
        for target, value in (
            ('main.get_db', Mock(return_value=self.db)),
            ('main._set_team_claims',
             Mock(side_effect=lambda uid, teams: self.claims.update({uid: dict(teams)}))),
        ):
            patcher = patch(target, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def call(self, name, uid, data, teams=None):
        """Calls as `uid`. `teams` overrides the token's claim, to act as a
        caller whose token is older than their current membership."""
        req = _req(uid, data)
        if uid:
            req.auth.token = {'teams': self.claims[uid] if teams is None else teams}
        return getattr(main, name).__wrapped__.__wrapped__(req)

    def during(self, helper, action):
        """Run `action` once, right after main.<helper> returns."""
        real, pending = getattr(main, helper), [action]

        def wrapped(*args):
            result = real(*args)
            if pending:
                pending.pop()()
            return result
        return patch(f'main.{helper}', side_effect=wrapped)

    def assertDenied(self, code, *args, **kwargs):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self.call(*args, **kwargs)
        self.assertEqual(cm.exception.code, code)


CALLABLES = sorted(
    name for name, value in vars(main).items()
    if getattr(getattr(value, '__firebase_endpoint__', None), 'callableTrigger', None) is not None)

# Any signed-in person may call these. Every other callable is admin-only, and a
# new one is too, until you add it here.
NOT_ADMIN_ONLY = {'create_team', 'join_team', 'leave_team', 'backfill_event_to_sheets',
                  'fetch_event_schedule', 'fetch_ftc_schedule'}


class TestEveryCallable(_MemberManagementCase):
    """Callables are public HTTPS endpoints, and the Admin SDK skips the rules.
    These tests find each callable by its trigger, so a new one cannot miss its
    gate."""

    # Valid arguments for all of them, so that only the caller can be the reason
    # for a refusal.
    DATA = {'teamId': 'teamA', 'userId': 'bob', 'role': 'admin', 'name': '1678',
            'inviteCode': 'OLDCODE1', 'sheetId': '1AbC-dEf_123', 'eventId': 'teamA_evt',
            'eventKey': '2026casj', 'eventCode': 'USNYEXCL'}

    def setUp(self):
        super().setUp()
        self.db.docs['users/carol'] = {'teamMemberships': {}}
        self.before = copy.deepcopy(self.db.docs)

    def test_the_callables_are_found(self):
        self.assertGreaterEqual(len(CALLABLES), 12)
        self.assertLessEqual(NOT_ADMIN_ONLY, set(CALLABLES))

    def test_an_anonymous_caller_is_refused_before_any_work(self):
        no_work = Mock(side_effect=AssertionError('the callable did some work'))
        with patch('main.get_db', no_work), patch('tba_sync._get_db', no_work), \
                patch('ftc_api._get_db', no_work), patch('requests.get', no_work):
            for name in CALLABLES:
                with self.subTest(name=name):
                    self.assertDenied(https_fn.FunctionsErrorCode.UNAUTHENTICATED,
                                      name, None, self.DATA)

    def test_admin_only_means_an_admin_now(self):
        """A token keeps its claim for up to an hour, so the claim alone and the
        member document alone are both not enough."""
        for name in set(CALLABLES) - NOT_ADMIN_ONLY:
            for who, uid, teams in (
                    ('a member', 'bob', {'teamA': 'member'}),
                    ('a demoted admin with an old token', 'bob', {'teamA': 'admin'}),
                    ('a removed admin with an old token', 'carol', {'teamA': 'admin'}),
                    ('an admin whose token is older than that', 'dana', {'teamA': 'member'}),
                    ('an admin of another team', 'dana', {'teamB': 'admin'}),
                    ('a claim of the wrong type', 'dana', ['teamA'])):
                with self.subTest(name=name, who=who):
                    self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                                      name, uid, self.DATA, teams=teams)
            for team_id in (None, '', ['teamA'], {'a': 1}):
                with self.subTest(name=name, team_id=team_id):
                    self.assertDenied(https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                                      name, 'alice', {**self.DATA, 'teamId': team_id})
        self.assertEqual(self.db.docs, self.before)


class TestRepeatAfterAFailedClaim(_MemberManagementCase):
    """join_team and leave_team commit first and set the claim after. If that
    second step fails, the person taps again, and that call must repair it."""

    def fail_then_repeat(self, code, *args):
        with patch('main._set_team_claims', side_effect=RuntimeError('auth is down')):
            with self.assertRaises(RuntimeError):
                self.call(*args)
        self.assertDenied(code, *args)

    def test_join(self):
        self.claims['carol'] = {}
        self.fail_then_repeat(https_fn.FunctionsErrorCode.ALREADY_EXISTS,
                              'join_team', 'carol', {'inviteCode': 'OLDCODE1'})
        self.assertEqual(self.claims['carol'], {'teamA': 'member'})

    def test_leave(self):
        self.fail_then_repeat(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                              'leave_team', 'bob', {'teamId': 'teamA'})
        self.assertEqual(self.claims['bob'], {'teamB': 'member'})


class TestJoinTeam(_MemberManagementCase):

    def join(self, uid, code='OLDCODE1'):
        self.claims.setdefault(uid, {})
        return self.call('join_team', uid, {'inviteCode': code})

    def test_joins_and_counts_the_new_member(self):
        self.db.docs['users/carol'] = {'displayName': 'Carol', 'currentTeamId': 'old',
                                       'teamMemberships': {'old': 'member'}}
        result = self.join('carol', 'oldcode1')

        self.assertEqual(result, {
            'teamId': 'teamA', 'name': '254', 'inviteCode': 'OLDCODE1', 'createdBy': 'alice',
            'ownerId': 'alice', 'isMasterTeam': False, 'memberCount': 4})
        self.assertEqual(self.db.docs['teams/teamA']['memberCount'], 4)
        member = self.db.docs['teams/teamA/members/carol']
        self.assertIsNotNone(member.pop('joinedAt'))
        self.assertEqual(member, {'role': 'member', 'userId': 'carol'})
        self.assertEqual(self.db.docs['users/carol'], {
            'displayName': 'Carol', 'currentTeamId': 'teamA',
            'teamMemberships': {'old': 'member', 'teamA': 'member'}})
        self.assertEqual(self.claims['carol'], {'old': 'member', 'teamA': 'member'})

    def test_a_member_who_joins_again_keeps_their_role(self):
        before = copy.deepcopy(self.db.docs)
        self.assertDenied(https_fn.FunctionsErrorCode.ALREADY_EXISTS,
                          'join_team', 'dana', {'inviteCode': 'OLDCODE1'})
        self.assertEqual(self.db.docs, before)
        self.assertEqual(self.claims['dana'], {'teamA': 'admin'})

    def test_a_double_tap_counts_once(self):
        """The first call commits after the second one did its checks."""
        self.claims['carol'] = {}
        with self.during('_require_room_in_claim', lambda: self.join('carol')):
            self.assertDenied(https_fn.FunctionsErrorCode.ALREADY_EXISTS,
                              'join_team', 'carol', {'inviteCode': 'OLDCODE1'})
        self.assertEqual(self.db.docs['teams/teamA']['memberCount'], 4)

    def test_a_join_that_stalls_does_not_undo_a_removal(self):
        """carol taps twice. The second tap joins, and an admin removes her,
        while the first tap waits just before its commit."""
        for removed_before in (False, True):
            with self.subTest(removed_before=removed_before):
                self.setUp()
                self.claims['carol'] = {}
                if removed_before:
                    self.db.docs['teams/teamA/removedMembers/carol'] = {'removedBy': 'alice'}

                def join_and_remove():
                    self.join('carol')
                    self.call('remove_team_member', 'alice', {'teamId': 'teamA', 'userId': 'carol'})
                with self.during('_require_room_in_claim', join_and_remove), \
                        self.assertRaises(https_fn.HttpsError) as cm:
                    self.join('carol')
                self.assertEqual(cm.exception.code, https_fn.FunctionsErrorCode.NOT_FOUND)
                self.assertNotIn('teams/teamA/members/carol', self.db.docs)
                self.assertIn('teams/teamA/removedMembers/carol', self.db.docs)
                self.assertEqual(self.claims['carol'], {})
                self.assertEqual(self.db.docs['teams/teamA']['memberCount'], 3)

    def test_a_wrong_or_missing_code_is_refused(self):
        self.db.docs['teams/broken'] = {'name': '1', 'inviteCode': ''}
        self.claims['carol'] = {}
        for code, error in (('NOPE0000', 'NOT_FOUND'), ('', 'INVALID_ARGUMENT'),
                            (None, 'INVALID_ARGUMENT')):
            with self.subTest(code=code):
                self.assertDenied(https_fn.FunctionsErrorCode[error],
                                  'join_team', 'carol', {'inviteCode': code})
        self.assertEqual(self.claims['carol'], {})

    def test_old_code_fails_if_a_removal_changes_it_during_the_join(self):
        """The removed person knows the old code. If the join trusts its first
        look at the code, they get back in and the marker is deleted."""
        real_get = FakeQuery.get

        def removal_commits_after_the_code_lookup(query, **kwargs):
            found = real_get(query, **kwargs)
            del self.db.docs['teams/teamA/members/bob']
            self.db.docs['teams/teamA']['inviteCode'] = 'NEWCODE1'
            self.db.docs['teams/teamA/removedMembers/bob'] = {'removedBy': 'alice'}
            self.claims['bob'] = {'teamB': 'member'}
            return found

        with patch.object(FakeQuery, 'get', removal_commits_after_the_code_lookup):
            self.assertDenied(https_fn.FunctionsErrorCode.NOT_FOUND,
                              'join_team', 'bob', {'inviteCode': 'OLDCODE1'})
        self.assertNotIn('teams/teamA/members/bob', self.db.docs)
        self.assertIn('teams/teamA/removedMembers/bob', self.db.docs)
        self.assertEqual(self.claims['bob'], {'teamB': 'member'})


class TestLeaveTeam(_MemberManagementCase):

    def test_owner_cannot_leave(self):
        """The team would have nobody who can manage its admins. A team from
        before the owner role has no ownerId, and its creator owns it."""
        for team in ({'ownerId': 'alice', 'createdBy': 'dana'}, {'createdBy': 'alice'}):
            with self.subTest(team=team):
                self.db.docs['teams/teamA'] = {'memberCount': 3, **team}
                self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                                  'leave_team', 'alice', {'teamId': 'teamA'})
                self.assertIn('teams/teamA/members/alice', self.db.docs)
                self.assertEqual(self.claims['alice'], {'teamA': 'admin'})

    def test_an_admin_who_is_not_the_owner_can_leave(self):
        # dana created the team, then transferred it to alice.
        self.db.docs['teams/teamA']['createdBy'] = 'dana'
        self.assertEqual(self.call('leave_team', 'dana', {'teamId': 'teamA'}),
                         {'success': True, 'currentTeamId': None})
        self.assertNotIn('teams/teamA/members/dana', self.db.docs)
        self.assertEqual(self.db.docs['teams/teamA']['memberCount'], 2)
        self.assertEqual(self.claims['dana'], {})

    def test_left_team_does_not_come_back_on_the_next_create(self):
        """`merge=True` merges the nested map, so the team that was left
        stayed in users/{uid}, and the next create_team or join_team minted
        it back into the claim."""
        result = self.call('leave_team', 'bob', {'teamId': 'teamA'})
        self.assertEqual(result['currentTeamId'], 'teamB')
        self.assertEqual(self.db.docs['users/bob'], {
            'currentTeamId': 'teamB', 'displayName': 'Bob',
            'teamMemberships': {'teamB': 'member'}})

        created = self.call('create_team', 'bob', {'name': '1678'})
        self.assertEqual(self.claims['bob'], {'teamB': 'member', created['teamId']: 'admin'})

    def test_a_call_that_always_conflicts_does_not_report_success(self):
        before = copy.deepcopy(self.db.docs)
        with patch.object(FakeBatch, 'commit', side_effect=FailedPrecondition('changed')):
            self.assertDenied(https_fn.FunctionsErrorCode.ABORTED,
                              'leave_team', 'bob', {'teamId': 'teamA'})
        self.assertEqual(self.db.docs, before)

    def test_a_write_that_firestore_stops_is_tried_again(self):
        """Firestore stops one of two writes that lock the same documents. The
        client library does not retry that, and the app showed "INTERNAL"."""
        real_commit, person = FakeBatch.commit, {'teamId': 'teamA', 'userId': 'bob'}
        start = copy.deepcopy(self.db.docs)
        for name, uid, data in (
                ('join_team', 'carol', {'inviteCode': 'OLDCODE1'}),
                ('leave_team', 'bob', {'teamId': 'teamA'}),
                ('remove_team_member', 'alice', person),
                ('set_team_member_role', 'alice', {**person, 'role': 'admin'}),
                ('transfer_team_ownership', 'alice', person)):
            with self.subTest(callable=name):
                self.db.docs.clear()
                self.db.docs.update(copy.deepcopy(start))
                self.claims.update(bob={'teamA': 'member', 'teamB': 'member'}, carol={})
                stops = [Aborted('Transaction lock timeout.')]

                def commit(batch):
                    if stops:
                        raise stops.pop()
                    real_commit(batch)
                with patch.object(FakeBatch, 'commit', commit), patch('main.fb_auth.get_user'):
                    self.call(name, uid, data)
                self.assertEqual(stops, [])
                self.assertNotEqual(self.db.docs, start)

    def test_an_old_token_is_refused_after_a_leave(self):
        """The app gets a new token, but another phone of the same person keeps
        the old one for up to an hour. The rules check the marker."""
        self.call('leave_team', 'bob', {'teamId': 'teamA'})
        self.assertEqual(self.db.docs['teams/teamA/removedMembers/bob']['removedBy'], 'bob')

    def test_a_missing_team_is_refused(self):
        for team_id, error in ((None, 'INVALID_ARGUMENT'), ('gone', 'NOT_FOUND')):
            with self.subTest(team_id=team_id):
                self.assertDenied(https_fn.FunctionsErrorCode[error],
                                  'leave_team', 'bob', {'teamId': team_id})


class TestCreateAndJoinLimits(_MemberManagementCase):
    """create_team and join_team refuse an app that is too old to sync, and a
    person whose claim is full."""

    def test_an_old_app_cannot_create_or_join(self):
        self.claims['carol'] = {}
        before = dict(self.db.docs)
        for version in (None, 0, '1'):
            for name, data in (('create_team', {'name': '1678'}),
                               ('join_team', {'inviteCode': 'OLDCODE1'})):
                with self.subTest(callable=name, version=version):
                    # Not FAILED_PRECONDITION: installed apps show that code as
                    # "can't leave the team" and hide the message.
                    self.assertDenied(https_fn.FunctionsErrorCode.UNIMPLEMENTED,
                                      name, 'carol', {**data, 'syncVersion': version})
        self.assertEqual(self.db.docs, before)

    def test_config_raises_the_minimum_version(self):
        self.claims['carol'] = {}
        self.db.docs['config/app'] = {'minSyncVersion': 2}
        join = {'inviteCode': 'OLDCODE1'}
        self.assertDenied(https_fn.FunctionsErrorCode.UNIMPLEMENTED,
                          'join_team', 'carol', {**join, 'syncVersion': 1})
        self.call('join_team', 'carol', {**join, 'syncVersion': 2})
        self.assertIn('teams/teamA/members/carol', self.db.docs)

    def test_the_version_from_an_android_app_is_read(self):
        # The Android SDK sends each int in this form, and the Python SDK does
        # not decode it.
        def android(value):
            return {'@type': 'type.googleapis.com/google.protobuf.Int64Value',
                    'value': value}
        self.claims['carol'] = {}
        for value in ('0', 'x', None):
            with self.subTest(value=value):
                self.assertDenied(https_fn.FunctionsErrorCode.UNIMPLEMENTED,
                                  'create_team', 'carol',
                                  {'name': '1678', 'syncVersion': android(value)})
        self.call('create_team', 'carol', {'name': '1678', 'syncVersion': android('1')})
        self.call('join_team', 'carol',
                  {'inviteCode': 'OLDCODE1', 'syncVersion': android('1')})

    def test_a_minimum_that_is_not_a_number_is_ignored(self):
        for minimum in ('2', None, True):
            with self.subTest(minimum=minimum):
                self.claims['carol'] = {}
                self.db.docs['config/app'] = {'minSyncVersion': minimum}
                self.assertDenied(https_fn.FunctionsErrorCode.UNIMPLEMENTED,
                                  'create_team', 'carol',
                                  {'name': '1678', 'syncVersion': 0})
                self.call('create_team', 'carol', {'name': '1678', 'syncVersion': 1})

    def test_create_and_join_are_refused_when_the_claim_is_full(self):
        full = {f'team{i:016d}': 'member' for i in range(29)}
        self.assertLessEqual(len(json.dumps({'teams': full})), 1000)
        self.db.docs['users/carol'] = {'teamMemberships': full}
        self.claims['carol'] = dict(full)
        before = copy.deepcopy(self.db.docs)
        self.assertDenied(https_fn.FunctionsErrorCode.RESOURCE_EXHAUSTED,
                          'create_team', 'carol', {'name': '1678'})
        self.assertDenied(https_fn.FunctionsErrorCode.RESOURCE_EXHAUSTED,
                          'join_team', 'carol', {'inviteCode': 'OLDCODE1'})
        self.assertEqual(self.db.docs, before)
        self.assertEqual(self.claims['carol'], full)


class TestRemoveTeamMember(_MemberManagementCase):
    BOB = {'teamId': 'teamA', 'userId': 'bob'}

    def test_admin_removes_a_member(self):
        result = self.call('remove_team_member', 'alice', self.BOB)

        self.assertTrue(result['success'])
        self.assertNotIn('teams/teamA/members/bob', self.db.docs)
        self.assertEqual(self.db.docs['teams/teamA']['memberCount'], 2)
        # Only teamA goes. The rest of the profile stays.
        self.assertEqual(self.db.docs['users/bob'], {
            'currentTeamId': 'teamB', 'displayName': 'Bob',
            'teamMemberships': {'teamB': 'member'}})
        self.assertEqual(self.claims['bob'], {'teamB': 'member'})

    def test_removal_changes_the_invite_code(self):
        result = self.call('remove_team_member', 'alice', self.BOB)
        self.assertNotEqual(result['inviteCode'], 'OLDCODE1')
        self.assertEqual(self.db.docs['teams/teamA']['inviteCode'], result['inviteCode'])
        self.assertDenied(https_fn.FunctionsErrorCode.NOT_FOUND,
                          'join_team', 'bob', {'inviteCode': 'OLDCODE1'})

    def test_removal_leaves_a_marker_for_the_rules(self):
        self.call('remove_team_member', 'alice', self.BOB)
        marker = self.db.docs['teams/teamA/removedMembers/bob']
        self.assertEqual(marker['removedBy'], 'alice')

    def test_removed_member_stays_out_after_they_create_a_team(self):
        self.call('remove_team_member', 'alice', self.BOB)
        self.call('create_team', 'bob', {'name': '1678'})
        self.assertNotIn('teamA', self.claims['bob'])
        self.assertNotIn('teamA', self.db.docs['users/bob']['teamMemberships'])

    def test_removed_member_can_join_again_with_the_new_code(self):
        code = self.call('remove_team_member', 'alice', self.BOB)['inviteCode']
        self.call('join_team', 'bob', {'inviteCode': code})
        self.assertEqual(self.claims['bob'], {'teamA': 'member', 'teamB': 'member'})
        self.assertNotIn('teams/teamA/removedMembers/bob', self.db.docs)

    def test_member_with_no_other_team_has_no_current_team(self):
        self.db.docs['users/bob']['teamMemberships'] = {'teamA': 'member'}
        self.call('remove_team_member', 'alice', self.BOB)
        self.assertIsNone(self.db.docs['users/bob']['currentTeamId'])
        self.assertEqual(self.claims['bob'], {})

    def test_member_active_in_another_team_stays_there(self):
        self.db.docs['users/bob']['currentTeamId'] = 'teamB'
        self.call('remove_team_member', 'alice', self.BOB)
        self.assertEqual(self.db.docs['users/bob']['currentTeamId'], 'teamB')

    def test_nothing_changes_if_the_claim_cannot_be_reduced(self):
        """The claim goes first. In the other order, the person would be gone
        from the list but keep access, and nobody could try again."""
        before = copy.deepcopy(self.db.docs)
        with patch('main._set_team_claims', side_effect=RuntimeError('auth is down')):
            with self.assertRaises(RuntimeError):
                self.call('remove_team_member', 'alice', self.BOB)
        self.assertEqual(self.db.docs, before)

    def test_the_claim_is_reduced_before_the_person_leaves_the_list(self):
        """If the claim were reduced only after the commit, a failure there would
        leave access with somebody whom the admin cannot remove any more."""
        real = main._set_team_claims

        def fail_after_the_commit(uid, teams):
            if 'teams/teamA/members/bob' not in self.db.docs:
                raise RuntimeError('auth is down')
            real(uid, teams)

        with patch('main._set_team_claims', fail_after_the_commit):
            with self.assertRaises(RuntimeError):
                self.call('remove_team_member', 'alice', self.BOB)
        self.assertNotIn('teams/teamA/members/bob', self.db.docs)
        self.assertEqual(self.claims['bob'], {'teamB': 'member'})

    def test_a_caller_who_is_demoted_during_the_call_removes_nobody(self):
        def demote():
            self.call('set_team_member_role', 'alice',
                      {'teamId': 'teamA', 'userId': 'dana', 'role': 'member'})
        # The first look at the member passes, and the second one must not.
        for helper in ('_unique_invite_code', '_user_memberships'):
            with self.subTest(helper=helper):
                self.setUp()
                with self.during(helper, demote):
                    self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                                      'remove_team_member', 'dana', self.BOB)
                self.assertIn('teams/teamA/members/bob', self.db.docs)
                self.assertEqual(self.claims['bob'], {'teamA': 'member', 'teamB': 'member'})

    def test_a_failed_removal_leaves_claim_and_membership_in_agreement(self):
        with patch.object(FakeBatch, 'commit', side_effect=RuntimeError('aborted')):
            with self.assertRaises(RuntimeError):
                self.call('remove_team_member', 'alice', self.BOB)
        self.assertIn('teams/teamA/members/bob', self.db.docs)
        self.assertEqual(self.claims['bob'], {'teamA': 'member', 'teamB': 'member'})

    def test_member_with_too_many_teams_can_still_be_removed(self):
        """Auth rejects a claim over 1000 characters. Without a guard, a
        member could create about 30 teams and make every removal fail."""
        self.db.docs['users/bob']['teamMemberships'] = {
            'teamA': 'member', **{f'throwaway{i:011d}': 'admin' for i in range(60)}}
        stored = {}

        def set_claims(uid, claims):
            main.fb_auth._auth_utils.validate_custom_claims(json.dumps(claims))
            stored[uid] = claims['teams']

        with patch('main._set_team_claims', self.real_set_team_claims), \
                patch('main.fb_auth.set_custom_user_claims', side_effect=set_claims):
            self.call('remove_team_member', 'alice', self.BOB)
        self.assertNotIn('teams/teamA/members/bob', self.db.docs)
        self.assertNotIn('teamA', stored['bob'])
        self.assertGreater(len(stored['bob']), 20)

    def test_a_removal_that_overlaps_another_change_counts_once(self):
        """The first removal commits after the second call did its checks."""
        for name, uid, data, code in (
                ('remove_team_member', 'dana', self.BOB, 'NOT_FOUND'),
                ('leave_team', 'bob', {'teamId': 'teamA'}, 'PERMISSION_DENIED')):
            with self.subTest(name=name):
                self.setUp()
                with self.during('_user_without_team',
                                 lambda: self.call('remove_team_member', 'alice', self.BOB)):
                    self.assertDenied(https_fn.FunctionsErrorCode[code], name, uid, data)
                self.assertEqual(self.db.docs['teams/teamA']['memberCount'], 2)
                self.assertNotIn('teamA', self.claims['bob'])

    def test_admin_cannot_remove_themselves(self):
        self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                          'remove_team_member', 'alice',
                          {'teamId': 'teamA', 'userId': 'alice'})

    def test_admin_can_remove_a_member_but_not_an_admin(self):
        self.db.docs['teams/teamA/members/eve'] = {'role': 'admin'}
        for target in ('eve', 'alice'):  # another admin, and the owner
            with self.subTest(target=target):
                self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                                  'remove_team_member', 'dana',
                                  {'teamId': 'teamA', 'userId': target})
                self.assertIn(f'teams/teamA/members/{target}', self.db.docs)
                self.assertEqual(self.db.docs['teams/teamA']['inviteCode'], 'OLDCODE1')
        # Not even for a moment: that would lock the owner out of the app.
        main._set_team_claims.assert_not_called()
        self.assertTrue(self.call('remove_team_member', 'dana', self.BOB)['success'])

    def test_owner_can_remove_an_admin(self):
        self.call('remove_team_member', 'alice', {'teamId': 'teamA', 'userId': 'dana'})
        self.assertNotIn('teams/teamA/members/dana', self.db.docs)
        self.assertEqual(self.claims['dana'], {})

    def test_member_who_becomes_owner_during_the_call_stays(self):
        def transfer():
            self.db.docs['teams/teamA']['ownerId'] = 'bob'
            self.db.docs['teams/teamA/members/bob']['role'] = 'admin'

        with self.during('_user_without_team', transfer):
            self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                              'remove_team_member', 'dana', self.BOB)
        self.assertIn('teams/teamA/members/bob', self.db.docs)

    def test_person_outside_the_team_is_not_found(self):
        self.assertDenied(https_fn.FunctionsErrorCode.NOT_FOUND,
                          'remove_team_member', 'alice',
                          {'teamId': 'teamA', 'userId': 'carol'})
        self.assertEqual(self.db.docs['teams/teamA']['inviteCode'], 'OLDCODE1')

    def test_invalid_arguments_are_rejected(self):
        for data in ({'teamId': 'teamA'}, {'teamId': 'teamA', 'userId': ''},
                     {'teamId': 'teamA', 'userId': 'bob/x'},
                     {'teamId': 'teamA', 'userId': ['bob']}):
            with self.subTest(data=data):
                self.assertDenied(https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                                  'remove_team_member', 'alice', data)


class _OwnerOnlyCase(_MemberManagementCase):
    """The checks that both owner-only callables share. TestEveryCallable has
    the ones that they share with the admin-only callables."""
    NAME = DATA = None

    def assertNothingChanged(self):
        self.assertEqual(self.db.docs, self.before)
        self.assertEqual(self.claims, self.claims_before)

    def setUp(self):
        super().setUp()
        patcher = patch('main.fb_auth.get_user')
        self.get_user = patcher.start()
        self.addCleanup(patcher.stop)
        self.before = copy.deepcopy(self.db.docs)
        self.claims_before = copy.deepcopy(self.claims)

    def check_shared_rules(self):
        E = https_fn.FunctionsErrorCode
        # dana is an admin, but not the owner.
        self.assertDenied(E.PERMISSION_DENIED, self.NAME, 'dana', self.DATA)
        self.assertNothingChanged()
        self.assertDenied(E.NOT_FOUND, self.NAME, 'alice', {**self.DATA, 'userId': 'carol'})
        self.assertDenied(E.FAILED_PRECONDITION, self.NAME, 'alice',
                          {**self.DATA, 'userId': 'alice'})
        for bad in ({'userId': None}, {'userId': 'bob/x'},
                    {'userId': ['bob']}, {'userId': 'x' * 129}):
            with self.subTest(bad=bad):
                self.assertDenied(E.INVALID_ARGUMENT, self.NAME, 'alice', {**self.DATA, **bad})
        self.assertNothingChanged()


class TestSetTeamMemberRole(_OwnerOnlyCase):
    NAME = 'set_team_member_role'
    DATA = {'teamId': 'teamA', 'userId': 'bob', 'role': 'admin'}

    def test_shared_rules(self):
        self.check_shared_rules()

    def test_unknown_roles_are_rejected(self):
        for role in ('owner', '', None, ['admin']):
            with self.subTest(role=role):
                self.assertDenied(https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                                  self.NAME, 'alice', {**self.DATA, 'role': role})
        self.assertNothingChanged()

    def test_owner_promotes_and_demotes(self):
        self.call(self.NAME, 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA/members/bob']['role'], 'admin')
        # Only the teamA role changes. The rest of the profile stays.
        self.assertEqual(self.db.docs['users/bob'], {
            'currentTeamId': 'teamA', 'displayName': 'Bob',
            'teamMemberships': {'teamA': 'admin', 'teamB': 'member'}})
        self.assertEqual(self.claims['bob'], {'teamA': 'admin', 'teamB': 'member'})

        self.call(self.NAME, 'alice', {**self.DATA, 'role': 'member'})
        self.assertNothingChanged()

    def test_owner_of_a_team_from_before_the_owner_role(self):
        del self.db.docs['teams/teamA']['ownerId']
        self.assertTrue(self.call(self.NAME, 'alice', self.DATA)['success'])
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          self.NAME, 'dana', self.DATA)

    def test_a_second_call_repairs_a_claim_that_failed(self):
        with patch('main._set_team_claims', side_effect=RuntimeError('auth is down')):
            with self.assertRaises(RuntimeError):
                self.call(self.NAME, 'alice', self.DATA)
        self.call(self.NAME, 'alice', self.DATA)
        self.assertEqual(self.claims['bob']['teamA'], 'admin')


class TestDeleteTeam(_MemberManagementCase):
    """alice owns teamA. dana is an admin, and bob is also in teamB."""
    DATA = {'teamId': 'teamA', 'name': '254'}

    def setUp(self):
        super().setUp()
        sleep = patch('main.time.sleep')
        sleep.start()
        self.addCleanup(sleep.stop)
        self.db.docs.update({
            'teamSettings/teamA': {'googleSheetId': 'sheet-1'},
            'teamSettings/teamB': {'googleSheetId': 'sheet-2'},
            'teams/teamA/removedMembers/gone': {'removedBy': 'alice'},
            'teams/teamB': {'name': '1678', 'inviteCode': 'TEAMB111', 'ownerId': 'erin'},
            'teams/teamB/members/bob': {'role': 'member'},
            'events/teamA_e': {'teamId': 'teamA'}, 'events/teamB_e': {'teamId': 'teamB'},
            'matches/teamA_e_qm1_1': {'teamId': 'teamA', 'isDeleted': False},
            'matches/teamA_e_qm2_1': {'teamId': 'teamA', 'isDeleted': True},
            'matches/teamB_e_qm1_1': {'teamId': 'teamB', 'isDeleted': False},
        })

    def of_team_a(self):
        """Everything of teamA, without the markers that refuse old tokens."""
        return {path for path, data in self.db.docs.items()
                if (data.get('teamId') == 'teamA' or path.partition('/')[2].startswith('teamA'))
                and '/removedMembers/' not in path}

    def test_removes_everything_of_the_team_and_nothing_else(self):
        others = {path: data for path, data in copy.deepcopy(self.db.docs).items()
                  if path.partition('/')[2].startswith('teamB')}
        self.assertEqual(self.call('delete_team', 'alice', self.DATA), {'success': True})

        self.assertEqual(self.of_team_a(), set())
        for path, data in others.items():
            self.assertEqual(self.db.docs[path], data)
        self.assertEqual(self.claims, {'alice': {}, 'dana': {}, 'bob': {'teamB': 'member'}})
        self.assertEqual(self.db.docs['users/bob'], {
            'currentTeamId': 'teamB', 'displayName': 'Bob', 'teamMemberships': {'teamB': 'member'}})
        for uid in ('alice', 'dana'):
            user = self.db.docs[f'users/{uid}']
            self.assertEqual((user['currentTeamId'], user['teamMemberships']), (None, {}))

    def test_old_tokens_are_refused_afterwards(self):
        """A token names the team for up to an hour. Without the marker, a phone
        that was offline could then upload reports that nobody can see."""
        self.call('delete_team', 'alice', self.DATA)
        self.assertEqual(set(self.db.ids('teams/teamA/removedMembers')),
                         {'alice', 'bob', 'dana', 'gone'})

    def test_only_the_owner(self):
        before = copy.deepcopy(self.db.docs)
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'delete_team', 'dana', self.DATA)
        self.assertEqual(self.db.docs, before)

    def test_the_typed_number_must_be_the_number_of_the_team(self):
        before = copy.deepcopy(self.db.docs)
        for name in ('1678', '', None, '2540', ['254']):
            with self.subTest(name=name):
                self.assertDenied(https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                                  'delete_team', 'alice', {**self.DATA, 'name': name})
        self.assertEqual(self.db.docs, before)

    def test_the_rows_in_the_google_sheet_stay(self):
        """Each deleted report runs on_match_written. With the sheet still
        connected, it would delete the row, and the team keeps no copy."""
        real_commit, connected = FakeBatch.commit, []

        def commit(batch):
            reports = len(self.db.ids('matches'))
            real_commit(batch)
            if len(self.db.ids('matches')) < reports:
                connected.append('teamSettings/teamA' in self.db.docs)
        with patch.object(FakeBatch, 'commit', commit):
            self.call('delete_team', 'alice', self.DATA)
        self.assertEqual(connected, [False])

    def test_a_failure_can_be_repeated(self):
        """Whatever step fails, the owner must still be able to finish."""
        for step in range(30):
            with self.subTest(step=step):
                self.setUp()
                calls, real_commit = [], FakeBatch.commit

                def commit(batch):
                    calls.append(1)
                    if len(calls) == step + 1:
                        raise ServiceUnavailable('blip')
                    real_commit(batch)
                with patch.object(FakeBatch, 'commit', commit):
                    try:
                        self.call('delete_team', 'alice', self.DATA)
                    except ServiceUnavailable:
                        self.call('delete_team', 'alice', self.DATA)
                self.assertEqual(self.of_team_a(), set())
                self.assertEqual(self.claims, {'alice': {}, 'dana': {}, 'bob': {'teamB': 'member'}})
            if len(calls) <= step:
                break  # no commit was left that could fail
        self.assertGreaterEqual(step, 5)

    def test_a_member_whose_claim_cannot_be_reduced_stays_in_the_list(self):
        with patch('main._set_team_claims', side_effect=RuntimeError('auth is down')), \
                self.assertRaises(RuntimeError):
            self.call('delete_team', 'alice', self.DATA)
        self.assertEqual(set(self.db.ids('teams/teamA/members')), {'alice', 'bob', 'dana'})
        self.call('delete_team', 'alice', self.DATA)
        self.assertEqual(self.of_team_a(), set())

    def test_nobody_joins_while_it_runs(self):
        self.claims['carol'] = {}
        with self.during('_user_without_team', lambda: self.assertDenied(
                https_fn.FunctionsErrorCode.NOT_FOUND, 'join_team', 'carol',
                {'inviteCode': 'OLDCODE1'})):
            self.call('delete_team', 'alice', self.DATA)
        self.assertEqual(self.claims['carol'], {})

    def test_a_person_who_joins_during_the_delete_is_removed_too(self):
        """Their join passed the check of the code just before it was cleared,
        and commits after the other members are gone."""
        self.claims['carol'] = {}

        def late_join():
            self.db.docs['teams/teamA/members/carol'] = {'role': 'member'}
            self.db.docs['users/carol'] = {'currentTeamId': 'teamA', 'teamMemberships': {'teamA': 'member'}}
            self.db.docs['teams/teamA']['memberCount'] += 1
            self.claims['carol'] = {'teamA': 'member'}
        for helper in ('_delete_team_data', '_user_without_team'):
            with self.subTest(during=helper):
                self.setUp()
                with self.during(helper, late_join):
                    self.call('delete_team', 'alice', self.DATA)
                self.assertEqual(self.of_team_a(), set())
                self.assertEqual(self.claims['carol'], {})
                self.assertEqual(self.db.docs['users/carol']['teamMemberships'], {})
                self.assertIn('teams/teamA/removedMembers/carol', self.db.docs)

    def test_a_transfer_during_the_delete_does_not_stop_a_second_try(self):
        def fail(*_):
            self.db.docs['teams/teamA']['ownerId'] = 'bob'
            raise ServiceUnavailable('blip')
        with patch('main._delete_team_data', side_effect=fail), \
                self.assertRaises(ServiceUnavailable):
            self.call('delete_team', 'alice', self.DATA)
        self.call('delete_team', 'alice', self.DATA)
        self.assertEqual(self.of_team_a(), set())

    def test_a_former_owner_cannot_use_an_old_try(self):
        """A delete fails, and alice keeps the team. She transfers it later, and
        stays an admin."""
        with patch('main._delete_team_data', side_effect=ServiceUnavailable('blip')), \
                self.assertRaises(ServiceUnavailable):
            self.call('delete_team', 'alice', self.DATA)
        self.call('regenerate_invite_code', 'alice', {'teamId': 'teamA'})
        self.db.docs['teams/teamA/members/erin'] = {'role': 'member'}
        self.db.docs['teams/teamA']['ownerId'] = 'erin'
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'delete_team', 'alice', self.DATA)
        self.assertIn('matches/teamA_e_qm1_1', self.db.docs)

    def test_an_admin_who_opens_the_team_again_does_not_cost_the_rows(self):
        """Until dana is removed, she can make a new code and connect the sheet."""
        def reopen():
            self.db.docs['teams/teamA']['inviteCode'] = 'NEWCODE1'
            self.db.docs['teamSettings/teamA'] = {'googleSheetId': 'sheet-1'}
        connected, real = [], main._delete_team_data

        def delete_data(db, team_id):
            connected.append('teamSettings/teamA' in self.db.docs)
            real(db, team_id)
        with self.during('_user_without_team', reopen), \
                patch('main._delete_team_data', delete_data):
            self.call('delete_team', 'alice', self.DATA)
        self.assertNotIn(True, connected)
        self.assertEqual(self.of_team_a(), set())

    def test_a_closed_team_never_gets_a_sheet(self):
        """An admin connects a sheet around each commit of the delete. `reopened`:
        the admin made a new code just before that."""
        for reopened, moment in itertools.product((False, True), ('first read', 'write')):
            for step in range(30):
                with self.subTest(reopened=reopened, moment=moment, step=step):
                    self.setUp()
                    commits = self.delete_while_a_sheet_connects(step, moment, reopened)
                    self.assertEqual(self.of_team_a(), set())
                if commits <= step:
                    break
            self.assertGreaterEqual(step, 5)

    def delete_while_a_sheet_connects(self, step, moment, reopened):
        """Commit number `step` of the delete lands right after the first read of
        the connection, or right before its write. Returns the number of commits."""
        commits, real_commit, real_get = [], FakeBatch.commit, FakeDocument.get

        def connect(delete_commits):
            sheet = self.db.transaction()
            real_set = sheet.set

            def set_later(*args, **kwargs):
                delete_commits()
                real_set(*args, **kwargs)

            def get(ref, transaction=None):
                found = real_get(ref, transaction)
                if moment == 'first read':
                    delete_commits()
                return found
            sheet.set = set_later
            with patch.object(self.db, 'transaction', lambda **_: sheet), \
                    patch.object(FakeDocument, 'get', get):
                try:
                    main._claim_sheet_for_team(self.db, 'teamA', 'sheet-new')
                except https_fn.HttpsError as e:
                    self.assertEqual(e.code, https_fn.FunctionsErrorCode.FAILED_PRECONDITION)
            if not self.db.docs.get('teams/teamA', {}).get('inviteCode'):
                self.assertNotIn('teamSettings/teamA', self.db.docs)

        def commit(batch):
            if isinstance(batch, FakeTransaction):
                return real_commit(batch)
            commits.append(batch)
            waiting = [batch]

            def commit_once():
                if waiting:
                    real_commit(waiting.pop())
            if len(commits) == step + 1:
                connect(commit_once)
            commit_once()
            if reopened and len(commits) == step and 'teams/teamA' in self.db.docs:
                self.db.docs['teams/teamA']['inviteCode'] = 'NEWCODE1'

        with patch.object(FakeBatch, 'commit', commit), \
                patch('main.firestore.transactional', transactional):
            self.call('delete_team', 'alice', self.DATA)
        return len(commits)

    def test_a_transfer_at_the_same_moment_wins(self):
        with self.during('_require_admin_of_team', lambda: self.call(
                'transfer_team_ownership', 'alice', {'teamId': 'teamA', 'userId': 'bob'})), \
                patch('main.fb_auth.get_user'):
            self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                              'delete_team', 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'bob')
        self.assertIn('matches/teamA_e_qm1_1', self.db.docs)

    def test_more_reports_than_one_batch_can_hold(self):
        for i in range(950):
            self.db.docs[f'matches/teamA_e_qm3_{i}'] = {'teamId': 'teamA'}
        self.call('delete_team', 'alice', self.DATA)
        self.assertEqual(self.db.ids('matches'), ['teamB_e_qm1_1'])


class TestTransferTeamOwnership(_OwnerOnlyCase):
    NAME = 'transfer_team_ownership'
    DATA = {'teamId': 'teamA', 'userId': 'bob'}

    def test_shared_rules(self):
        self.check_shared_rules()

    def test_new_owner_takes_over_and_the_old_owner_stays_an_admin(self):
        self.call(self.NAME, 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'bob')
        self.assertEqual(self.db.docs['teams/teamA']['createdBy'], 'alice')
        self.assertEqual(self.db.docs['teams/teamA/members/bob']['role'], 'admin')
        self.assertEqual(self.claims['bob'], {'teamA': 'admin', 'teamB': 'member'})
        self.assertEqual(self.claims['alice'], {'teamA': 'admin'})

        demote = {'teamId': 'teamA', 'role': 'member'}
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'set_team_member_role', 'alice', {**demote, 'userId': 'bob'})
        self.call('set_team_member_role', 'bob', {**demote, 'userId': 'alice'})
        self.assertEqual(self.claims['alice'], {'teamA': 'member'})

    def test_old_owner_can_then_leave(self):
        self.call(self.NAME, 'alice', self.DATA)
        self.call('leave_team', 'alice', {'teamId': 'teamA'})
        self.assertNotIn('teams/teamA/members/alice', self.db.docs)

    def test_admin_who_becomes_owner_while_they_leave_must_stay(self):
        def transfer():
            self.call(self.NAME, 'alice', {'teamId': 'teamA', 'userId': 'dana'})
        # leave_team calls this helper after its checks, just before the commit.
        with self.during('_user_without_team', transfer):
            self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                              'leave_team', 'dana', {'teamId': 'teamA'})
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'dana')
        self.assertIn('teams/teamA/members/dana', self.db.docs)

    def test_admin_who_becomes_owner_during_a_demotion_stays_an_admin(self):
        def transfer():
            self.call(self.NAME, 'alice', {'teamId': 'teamA', 'userId': 'dana'})
        with self.during('_require_owner', transfer):
            self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                              'set_team_member_role', 'alice',
                              {'teamId': 'teamA', 'userId': 'dana', 'role': 'member'})
        self.assertEqual(self.db.docs['teams/teamA/members/dana']['role'], 'admin')
        self.assertEqual(self.claims['dana'], {'teamA': 'admin'})

    def test_a_failed_claim_leaves_a_transfer_that_can_be_repeated(self):
        """An owner whose claim does not say admin is refused by every admin
        tool, and the old owner could not repeat the transfer for them."""
        with patch('main._set_team_claims', side_effect=RuntimeError('auth is down')):
            with self.assertRaises(RuntimeError):
                self.call(self.NAME, 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'alice')

        self.call(self.NAME, 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'bob')
        self.assertEqual(self.claims['bob']['teamA'], 'admin')

    def test_the_new_owner_is_an_admin_before_they_own_the_team(self):
        """If the last claim write fails, the team has a new owner already. An
        owner whose claim says member can use no admin tool."""
        real = main._set_team_claims

        def fail_after_the_transfer(uid, teams):
            if self.db.docs['teams/teamA']['ownerId'] == 'bob':
                raise RuntimeError('auth is down')
            real(uid, teams)

        with patch('main._set_team_claims', fail_after_the_transfer):
            with self.assertRaises(RuntimeError):
                self.call(self.NAME, 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'bob')
        self.assertEqual(self.claims['bob']['teamA'], 'admin')

    def test_a_demotion_between_the_two_steps_is_undone(self):
        """The first _sync_team_claims runs after the new owner became an admin,
        and before the transfer."""
        with self.during('_sync_team_claims', lambda: self.call(
                'set_team_member_role', 'alice', {**self.DATA, 'role': 'member'})):
            self.call(self.NAME, 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'bob')
        self.assertEqual(self.db.docs['teams/teamA/members/bob']['role'], 'admin')
        self.assertEqual(self.db.docs['users/bob']['teamMemberships']['teamA'], 'admin')
        self.assertEqual(self.claims['bob']['teamA'], 'admin')

    def test_a_person_who_leaves_between_the_two_steps_does_not_become_the_owner(self):
        with self.during('_sync_team_claims',
                         lambda: self.call('leave_team', 'bob', {'teamId': 'teamA'})):
            self.assertDenied(https_fn.FunctionsErrorCode.NOT_FOUND,
                              self.NAME, 'alice', self.DATA)
        self.assertEqual(self.db.docs['teams/teamA']['ownerId'], 'alice')

    def test_deleted_account_cannot_become_the_owner(self):
        # Nobody could transfer the team again.
        self.get_user.side_effect = main.fb_auth.UserNotFoundError('gone')
        self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                          self.NAME, 'alice', self.DATA)
        self.assertNothingChanged()


class TestListTeamMembers(_MemberManagementCase):
    def setUp(self):
        super().setUp()
        accounts = [Mock(uid='alice', email='alice@example.com'),
                    Mock(uid='bob', email='bob@example.com'),
                    Mock(uid='dana', email='dana@example.com')]
        for account, name in zip(accounts, ('Alice', None, 'Dana')):
            account.display_name = name
        patcher = patch('main.fb_auth.get_users', return_value=Mock(users=accounts))
        self.get_users = patcher.start()
        self.addCleanup(patcher.stop)

    def test_admin_sees_names_and_roles_with_admins_first(self):
        result = self.call('list_team_members', 'alice', {'teamId': 'teamA'})
        self.assertEqual(result, {'members': [
            {'userId': 'alice', 'role': 'admin', 'displayName': 'Alice',
             'email': 'alice@example.com'},
            {'userId': 'dana', 'role': 'admin', 'displayName': 'Dana',
             'email': 'dana@example.com'},
            {'userId': 'bob', 'role': 'member', 'displayName': '',
             'email': 'bob@example.com'},
        ]})

    def test_member_with_a_deleted_account_is_still_listed(self):
        self.get_users.return_value = Mock(users=[])
        result = self.call('list_team_members', 'alice', {'teamId': 'teamA'})
        self.assertEqual(sorted(m['userId'] for m in result['members']),
                         ['alice', 'bob', 'dana'])

    def test_looks_accounts_up_in_groups_of_100(self):
        for i in range(150):
            self.db.docs[f'teams/teamA/members/u{i}'] = {'role': 'member'}
        result = self.call('list_team_members', 'alice', {'teamId': 'teamA'})
        self.assertEqual(len(result['members']), 153)
        self.assertEqual([len(c.args[0]) for c in self.get_users.call_args_list], [100, 53])


class TestSyncTeamClaims(unittest.TestCase):
    @patch('main.get_db')
    def test_repeats_when_membership_changes_during_the_write(self, mock_db):
        """A create or join that overlaps a removal must not leave the
        removed team in the claim."""
        db = FakeFirestore({'users/bob': {'teamMemberships': {'teamA': 'member', 'new': 'admin'}}})
        written = []

        def set_claims(uid, teams):
            written.append(dict(teams))
            # The removal commits just after the first claim write.
            db.docs['users/bob']['teamMemberships'].pop('teamA', None)

        with patch('main._set_team_claims', side_effect=set_claims):
            main._sync_team_claims(db, 'bob')
        self.assertEqual(written[-1], {'new': 'admin'})


class TestSetTeamClaims(unittest.TestCase):
    @patch('main.fb_auth')
    def test_wraps_memberships_under_teams_key(self, mock_fb_auth):
        main._set_team_claims('uid1', {'teamA': 'admin'})
        mock_fb_auth.set_custom_user_claims.assert_called_once_with(
            'uid1', {'teams': {'teamA': 'admin'}}
        )

    @patch('main.fb_auth.set_custom_user_claims',
           side_effect=main.fb_auth.UserNotFoundError('gone'))
    def test_deleted_account_is_not_an_error(self, mock_set):
        # An admin must be able to remove a member who deleted their account.
        main._set_team_claims('uid1', {})


class TestGenerateInviteCode(unittest.TestCase):
    def test_returns_eight_char_code_from_expected_charset(self):
        charset = set('ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789')
        for _ in range(50):
            code = main._generate_invite_code()
            self.assertEqual(len(code), 8)
            self.assertTrue(set(code).issubset(charset))


class TestRegenerateInviteCode(_MemberManagementCase):

    def test_only_the_code_changes(self):
        before = copy.deepcopy(self.db.docs)
        code = self.call('regenerate_invite_code', 'dana', {'teamId': 'teamA'})['inviteCode']

        self.assertRegex(code, r'\A[A-Z0-9]{8}\Z')
        self.assertNotEqual(code, 'OLDCODE1')
        self.assertIsNotNone(self.db.docs['teams/teamA'].pop('updatedAt'))
        before['teams/teamA']['inviteCode'] = code
        self.assertEqual(self.db.docs, before)

    def test_a_code_that_another_team_uses_is_not_taken(self):
        """join_team takes the first team with the code, so two teams with one
        code would send scouts to the wrong team. All three callables that make
        a code need this."""
        self.db.docs['teams/teamB'] = {'name': '1678', 'inviteCode': 'TAKEN000'}
        for i, (name, data) in enumerate((
                ('regenerate_invite_code', {'teamId': 'teamA'}),
                ('remove_team_member', {'teamId': 'teamA', 'userId': 'bob'}),
                ('create_team', {'name': '33'}))):
            with self.subTest(name=name), patch(
                    'main._generate_invite_code', side_effect=['TAKEN000', f'FREE000{i}']):
                self.assertEqual(self.call(name, 'alice', data)['inviteCode'], f'FREE000{i}')

    def test_missing_team_is_not_found(self):
        del self.db.docs['teams/teamA']
        self.assertDenied(https_fn.FunctionsErrorCode.NOT_FOUND,
                          'regenerate_invite_code', 'alice', {'teamId': 'teamA'})
        self.assertNotIn('teams/teamA', self.db.docs)


if __name__ == '__main__':
    unittest.main()
