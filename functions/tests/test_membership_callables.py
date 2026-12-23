"""Tests for the membership callables: create_team / join_team / leave_team /
list_team_members / remove_team_member / promote_team_member."""

import json
import unittest
from unittest.mock import MagicMock, Mock, patch

with patch('firebase_admin.initialize_app'):
    import main  # noqa: E402

from firebase_functions import https_fn  # noqa: E402

from tests.fake_firestore import FakeFirestore, _Query, fake_transactional  # noqa: E402


def _req(uid, data):
    r = Mock()
    r.auth = Mock(uid=uid) if uid else None
    r.data = data
    return r


class TestCreateTeam(unittest.TestCase):
    def setUp(self):
        main._db = None

    def test_unauthenticated_raises(self):
        with self.assertRaises(https_fn.HttpsError):
            main.create_team.__wrapped__.__wrapped__(_req(None, {'name': '254'}))

    @patch('main._set_team_claims')
    @patch('main._generate_invite_code', return_value='ABC123')
    @patch('main.get_db')
    def test_creates_team_and_sets_admin_claim(self, mock_db, mock_code, mock_claims):
        db = mock_db.return_value = FakeFirestore()

        result = main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': '254'}))

        team_id = result['teamId']
        # The caller's claim must include the new team as admin.
        mock_claims.assert_called_once_with('uid1', {team_id: 'admin'})
        self.assertEqual(result['inviteCode'], 'ABC123')
        self.assertEqual(db.docs[f'teams/{team_id}/members/uid1']['role'], 'admin')

    def test_rejects_non_numeric_name(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': 'Alpha'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.INVALID_ARGUMENT)

    def test_rejects_too_long_name(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': '123456'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.INVALID_ARGUMENT)

    def test_rejects_leading_zero_name(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': '00042'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.INVALID_ARGUMENT)

    def test_rejects_empty_name(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': ''}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.INVALID_ARGUMENT)

    def test_rejects_unicode_digit_name(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': '2٥5'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.INVALID_ARGUMENT)

    def test_rejects_non_string_name(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': ['254']}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.INVALID_ARGUMENT)


class TestJoinTeam(unittest.TestCase):
    def setUp(self):
        main._db = None
        self.db = FakeFirestore({
            'teams/team_x': {'name': '254', 'inviteCode': 'ABC123', 'memberCount': 1},
            'teams/team_x/members/uid1': {'role': 'admin'},
        })
        patcher = patch('main.get_db', return_value=self.db)
        patcher.start()
        self.addCleanup(patcher.stop)
        patcher = patch('main._set_team_claims')
        self.claims = patcher.start()
        self.addCleanup(patcher.stop)

    def join(self, uid, code):
        return main.join_team.__wrapped__.__wrapped__(_req(uid, {'inviteCode': code}))

    def test_joins_and_counts_the_new_member(self):
        result = self.join('uid2', 'abc123')
        self.assertEqual((result['teamId'], result['memberCount']), ('team_x', 2))
        self.assertEqual(self.db.docs['teams/team_x']['memberCount'], 2)
        self.assertEqual(self.db.docs['teams/team_x/members/uid2']['role'], 'member')
        self.claims.assert_called_once_with('uid2', {'team_x': 'member'})

    def test_rejects_when_already_member(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self.join('uid1', 'ABC123')
        self.assertEqual(cm.exception.code, https_fn.FunctionsErrorCode.ALREADY_EXISTS)
        self.assertEqual(self.db.docs['teams/team_x']['memberCount'], 1)
        self.claims.assert_not_called()

    def test_invalid_code_raises(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self.join('uid2', 'NOPE00')
        self.assertEqual(cm.exception.code, https_fn.FunctionsErrorCode.NOT_FOUND)

    def test_old_code_fails_if_a_removal_changes_it_during_the_join(self):
        """The removed person knows the old code. If the join trusts its first
        look at the code, they get back in and the marker is deleted."""
        self.db.docs['teams/team_x/members/bob'] = {'role': 'member'}
        real_get = _Query.get

        def removal_commits_after_the_code_lookup(query, **kwargs):
            found = real_get(query, **kwargs)
            del self.db.docs['teams/team_x/members/bob']
            self.db.docs['teams/team_x']['inviteCode'] = 'NEWCODE1'
            self.db.docs['teams/team_x/removedMembers/bob'] = {'removedBy': 'uid1'}
            return found

        with patch.object(_Query, 'get', removal_commits_after_the_code_lookup):
            with self.assertRaises(https_fn.HttpsError) as cm:
                self.join('bob', 'ABC123')
        self.assertEqual(cm.exception.code, https_fn.FunctionsErrorCode.NOT_FOUND)
        self.assertNotIn('teams/team_x/members/bob', self.db.docs)
        self.assertIn('teams/team_x/removedMembers/bob', self.db.docs)
        self.claims.assert_not_called()


class TestLeaveTeam(unittest.TestCase):
    def setUp(self):
        main._db = None

    @patch('main._set_team_claims')
    @patch('main.get_db')
    def test_last_admin_cannot_leave(self, mock_db, mock_claims):
        # memberCount is 2, but only one of the two is an admin.
        db = mock_db.return_value = FakeFirestore({
            'teams/team_x': {'memberCount': 2},
            'teams/team_x/members/uid1': {'role': 'admin'},
            'teams/team_x/members/uid2': {'role': 'member'},
        })
        with self.assertRaises(https_fn.HttpsError) as cm:
            main.leave_team.__wrapped__.__wrapped__(_req('uid1', {'teamId': 'team_x'}))
        self.assertEqual(cm.exception.code, https_fn.FunctionsErrorCode.FAILED_PRECONDITION)
        self.assertIn('teams/team_x/members/uid1', db.docs)
        mock_claims.assert_not_called()

    @patch('main._set_team_claims')
    @patch('main.get_db')
    def test_non_last_admin_can_leave(self, mock_db, mock_claims):
        # Two admins in the members subcollection -> this admin may leave.
        mock_db.return_value = FakeFirestore({
            'teams/team_x': {'memberCount': 2},
            'teams/team_x/members/uid1': {'role': 'admin'},
            'teams/team_x/members/uid2': {'role': 'admin'},
            'users/uid1': {'currentTeamId': 'team_x',
                           'teamMemberships': {'team_x': 'admin'}},
        })

        result = main.leave_team.__wrapped__.__wrapped__(_req('uid1', {'teamId': 'team_x'}))
        self.assertTrue(result['success'])
        mock_claims.assert_called_once_with('uid1', {})

    @patch('main._set_team_claims')
    @patch('main.get_db')
    def test_left_team_does_not_come_back_on_the_next_create(self, mock_db, mock_claims):
        """`merge=True` merges the nested map, so the team that was left
        stayed in users/{uid}, and the next create_team or join_team minted
        it back into the claim."""
        db = mock_db.return_value = FakeFirestore({
            'teams/left': {'memberCount': 2, 'inviteCode': 'LEFTCODE'},
            'teams/left/members/uid1': {'role': 'member'},
            'users/uid1': {'currentTeamId': 'left',
                           'teamMemberships': {'kept': 'member', 'left': 'member'}},
        })

        main.leave_team.__wrapped__.__wrapped__(_req('uid1', {'teamId': 'left'}))
        self.assertEqual(db.docs['users/uid1']['teamMemberships'], {'kept': 'member'})
        self.assertEqual(db.docs['users/uid1']['currentTeamId'], 'kept')

        created = main.create_team.__wrapped__.__wrapped__(_req('uid1', {'name': '254'}))
        self.assertEqual(mock_claims.call_args.args,
                         ('uid1', {'kept': 'member', created['teamId']: 'admin'}))


class _MemberManagementCase(unittest.TestCase):
    """alice is the admin of teamA. bob is a member of teamA and teamB."""

    def setUp(self):
        main._db = None
        self.real_set_team_claims = main._set_team_claims
        self.db = FakeFirestore({
            'teams/teamA': {'name': '254', 'inviteCode': 'OLDCODE1', 'memberCount': 2},
            'teams/teamA/members/alice': {'role': 'admin'},
            'teams/teamA/members/bob': {'role': 'member'},
            'users/alice': {'currentTeamId': 'teamA', 'teamMemberships': {'teamA': 'admin'}},
            'users/bob': {'currentTeamId': 'teamA', 'displayName': 'Bob',
                          'teamMemberships': {'teamA': 'member', 'teamB': 'member'}},
        })
        self.claims = {'alice': {'teamA': 'admin'},
                       'bob': {'teamA': 'member', 'teamB': 'member'}}
        for target, value in (
            ('main.get_db', Mock(return_value=self.db)),
            ('main._set_team_claims',
             Mock(side_effect=lambda uid, teams: self.claims.update({uid: dict(teams)}))),
            ('main.firestore.transactional', fake_transactional),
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

    def assertDenied(self, code, *args, **kwargs):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self.call(*args, **kwargs)
        self.assertEqual(cm.exception.code, code)


class TestRemoveTeamMember(_MemberManagementCase):
    BOB = {'teamId': 'teamA', 'userId': 'bob'}

    def test_admin_removes_a_member(self):
        result = self.call('remove_team_member', 'alice', self.BOB)

        self.assertTrue(result['success'])
        self.assertNotIn('teams/teamA/members/bob', self.db.docs)
        self.assertEqual(self.db.docs['teams/teamA']['memberCount'], 1)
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

    def test_a_failed_removal_leaves_claim_and_membership_in_agreement(self):
        with patch('main.firestore.transactional',
                   lambda fn: Mock(side_effect=RuntimeError('aborted'))):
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

    def test_unauthenticated_is_denied(self):
        self.assertDenied(https_fn.FunctionsErrorCode.UNAUTHENTICATED,
                          'remove_team_member', None, self.BOB)

    def test_plain_member_is_denied(self):
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'remove_team_member', 'bob',
                          {'teamId': 'teamA', 'userId': 'alice'})
        self.assertIn('teams/teamA/members/alice', self.db.docs)

    def test_admin_of_another_team_is_denied(self):
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'remove_team_member', 'alice', self.BOB,
                          teams={'teamB': 'admin'})

    def test_former_admin_with_an_old_token_is_denied(self):
        del self.db.docs['teams/teamA/members/alice']
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'remove_team_member', 'alice', self.BOB)
        self.assertIn('teams/teamA/members/bob', self.db.docs)

    def test_admin_cannot_remove_themselves(self):
        self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                          'remove_team_member', 'alice',
                          {'teamId': 'teamA', 'userId': 'alice'})

    def test_admin_cannot_remove_another_admin(self):
        self.db.docs['teams/teamA/members/bob']['role'] = 'admin'
        self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                          'remove_team_member', 'alice', self.BOB)
        self.assertIn('teams/teamA/members/bob', self.db.docs)
        self.assertEqual(self.db.docs['teams/teamA']['inviteCode'], 'OLDCODE1')

    def test_person_outside_the_team_is_not_found(self):
        self.assertDenied(https_fn.FunctionsErrorCode.NOT_FOUND,
                          'remove_team_member', 'alice',
                          {'teamId': 'teamA', 'userId': 'carol'})
        self.assertEqual(self.db.docs['teams/teamA']['inviteCode'], 'OLDCODE1')

    def test_invalid_arguments_are_rejected(self):
        for data in ({}, {'teamId': 'teamA'}, {'userId': 'bob'},
                     {'teamId': 'teamA', 'userId': 'bob/x'},
                     {'teamId': 'teamA', 'userId': ['bob']},
                     {'teamId': {'a': 1}, 'userId': 'bob'}):
            with self.subTest(data=data):
                self.assertDenied(https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                                  'remove_team_member', 'alice', data)


class TestPromoteTeamMember(_MemberManagementCase):
    BOB = {'teamId': 'teamA', 'userId': 'bob'}

    def setUp(self):
        super().setUp()
        patcher = patch('main.fb_auth.get_user')
        self.get_user = patcher.start()
        self.addCleanup(patcher.stop)

    def assertBobIsStillAMember(self):
        self.assertEqual(self.db.docs['teams/teamA/members/bob']['role'], 'member')
        self.assertEqual(self.claims['bob'], {'teamA': 'member', 'teamB': 'member'})

    def test_admin_promotes_a_member(self):
        result = self.call('promote_team_member', 'alice', self.BOB)

        self.assertTrue(result['success'])
        self.assertEqual(self.db.docs['teams/teamA/members/bob']['role'], 'admin')
        # Only the teamA role changes. The rest of the profile stays.
        self.assertEqual(self.db.docs['users/bob'], {
            'currentTeamId': 'teamA', 'displayName': 'Bob',
            'teamMemberships': {'teamA': 'admin', 'teamB': 'member'}})
        self.assertEqual(self.claims['bob'], {'teamA': 'admin', 'teamB': 'member'})
        self.assertEqual(self.db.docs['teams/teamA'], {
            'name': '254', 'inviteCode': 'OLDCODE1', 'memberCount': 2})

    def test_new_admin_can_do_admin_work_and_cannot_be_removed(self):
        self.call('promote_team_member', 'alice', self.BOB)
        self.db.docs['teams/teamA/members/carol'] = {'role': 'member'}
        self.call('remove_team_member', 'bob', {'teamId': 'teamA', 'userId': 'carol'})
        self.assertNotIn('teams/teamA/members/carol', self.db.docs)
        self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                          'remove_team_member', 'alice', self.BOB)

    def test_the_old_admin_can_leave_after_a_promotion(self):
        self.call('promote_team_member', 'alice', self.BOB)
        self.call('leave_team', 'alice', {'teamId': 'teamA'})
        self.assertNotIn('teams/teamA/members/alice', self.db.docs)

    def test_a_second_call_repairs_a_claim_that_failed(self):
        """The role commits before the claim. If the claim call fails, the
        admin must be able to try again."""
        with patch('main._set_team_claims', side_effect=RuntimeError('auth is down')):
            with self.assertRaises(RuntimeError):
                self.call('promote_team_member', 'alice', self.BOB)
        self.assertEqual(self.claims['bob']['teamA'], 'member')

        self.call('promote_team_member', 'alice', self.BOB)
        self.assertEqual(self.claims['bob']['teamA'], 'admin')

    def test_deleted_account_cannot_become_an_admin(self):
        # Nobody could remove it, and leave_team would count it as an admin.
        self.get_user.side_effect = main.fb_auth.UserNotFoundError('gone')
        self.assertDenied(https_fn.FunctionsErrorCode.FAILED_PRECONDITION,
                          'promote_team_member', 'alice', self.BOB)
        self.assertBobIsStillAMember()

    def test_unauthenticated_is_denied(self):
        self.assertDenied(https_fn.FunctionsErrorCode.UNAUTHENTICATED,
                          'promote_team_member', None, self.BOB)

    def test_member_cannot_promote_themselves(self):
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'promote_team_member', 'bob', self.BOB)
        self.assertBobIsStillAMember()

    def test_a_forged_or_stale_admin_claim_is_not_enough(self):
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'promote_team_member', 'bob', self.BOB,
                          teams={'teamA': 'admin'})
        self.assertBobIsStillAMember()

    def test_admin_of_another_team_is_denied(self):
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'promote_team_member', 'alice', self.BOB,
                          teams={'teamB': 'admin'})
        self.assertBobIsStillAMember()

    def test_person_outside_the_team_is_not_found(self):
        self.assertDenied(https_fn.FunctionsErrorCode.NOT_FOUND,
                          'promote_team_member', 'alice',
                          {'teamId': 'teamA', 'userId': 'carol'})
        self.assertNotIn('teams/teamA/members/carol', self.db.docs)
        self.assertNotIn('users/carol', self.db.docs)

    def test_invalid_arguments_are_rejected(self):
        for data in ({}, {'teamId': 'teamA'}, {'userId': 'bob'},
                     {'teamId': 'teamA', 'userId': 'bob/x'},
                     {'teamId': 'teamA', 'userId': ['bob']},
                     {'teamId': 'teamA', 'userId': 'x' * 129}):
            with self.subTest(data=data):
                self.assertDenied(https_fn.FunctionsErrorCode.INVALID_ARGUMENT,
                                  'promote_team_member', 'alice', data)


class TestListTeamMembers(_MemberManagementCase):
    def setUp(self):
        super().setUp()
        accounts = [Mock(uid='alice', email='alice@example.com'),
                    Mock(uid='bob', email='bob@example.com')]
        accounts[0].display_name = 'Alice'
        accounts[1].display_name = None
        patcher = patch('main.fb_auth.get_users', return_value=Mock(users=accounts))
        self.get_users = patcher.start()
        self.addCleanup(patcher.stop)

    def test_admin_sees_names_and_roles_with_admins_first(self):
        result = self.call('list_team_members', 'alice', {'teamId': 'teamA'})
        self.assertEqual(result, {'members': [
            {'userId': 'alice', 'role': 'admin', 'displayName': 'Alice',
             'email': 'alice@example.com'},
            {'userId': 'bob', 'role': 'member', 'displayName': '',
             'email': 'bob@example.com'},
        ]})

    def test_member_with_a_deleted_account_is_still_listed(self):
        self.get_users.return_value = Mock(users=[])
        result = self.call('list_team_members', 'alice', {'teamId': 'teamA'})
        self.assertEqual([m['userId'] for m in result['members']], ['alice', 'bob'])

    def test_looks_accounts_up_in_groups_of_100(self):
        for i in range(150):
            self.db.docs[f'teams/teamA/members/u{i}'] = {'role': 'member'}
        result = self.call('list_team_members', 'alice', {'teamId': 'teamA'})
        self.assertEqual(len(result['members']), 152)
        self.assertEqual([len(c.args[0]) for c in self.get_users.call_args_list], [100, 52])

    def test_plain_member_is_denied(self):
        # The list holds email addresses.
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'list_team_members', 'bob', {'teamId': 'teamA'})
        self.get_users.assert_not_called()

    def test_unauthenticated_is_denied(self):
        self.assertDenied(https_fn.FunctionsErrorCode.UNAUTHENTICATED,
                          'list_team_members', None, {'teamId': 'teamA'})

    def test_former_admin_with_an_old_token_is_denied(self):
        del self.db.docs['teams/teamA/members/alice']
        self.assertDenied(https_fn.FunctionsErrorCode.PERMISSION_DENIED,
                          'list_team_members', 'alice', {'teamId': 'teamA'})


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



class TestRegenerateInviteCode(unittest.TestCase):
    """Invite rotation moved server-side: it used to be a client transaction
    whose only check was `createdBy == uid`, on a field the same client could
    rewrite (rules allowed any member to update the whole team doc)."""

    def setUp(self):
        main._db = None

    @staticmethod
    def _req_with_claim(uid, teams, data):
        r = Mock()
        if uid:
            r.auth = Mock(uid=uid)
            r.auth.token = {'teams': teams}
        else:
            r.auth = None
        r.data = data
        return r

    def _call(self, req):
        return main.regenerate_invite_code.__wrapped__.__wrapped__(req)

    def test_unauthenticated_raises(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self._call(self._req_with_claim(None, {}, {'teamId': 't1'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.UNAUTHENTICATED)

    def test_missing_team_id_raises(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self._call(self._req_with_claim('u1', {'t1': 'admin'}, {}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.INVALID_ARGUMENT)

    def test_plain_member_is_denied(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self._call(self._req_with_claim('u1', {'t1': 'member'}, {'teamId': 't1'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.PERMISSION_DENIED)

    def test_admin_of_another_team_is_denied(self):
        with self.assertRaises(https_fn.HttpsError) as cm:
            self._call(self._req_with_claim('u1', {'other': 'admin'}, {'teamId': 't1'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.PERMISSION_DENIED)

    @patch('main.get_db')
    def test_missing_team_raises_not_found(self, mock_db):
        team_ref = MagicMock()
        team_ref.get.return_value = Mock(exists=False)
        mock_db.return_value.collection.return_value.document.return_value = team_ref
        with self.assertRaises(https_fn.HttpsError) as cm:
            self._call(self._req_with_claim('u1', {'t1': 'admin'}, {'teamId': 't1'}))
        self.assertEqual(cm.exception.code,
                         https_fn.FunctionsErrorCode.NOT_FOUND)

    @patch('main.get_db')
    def test_admin_rotates_code_with_server_generated_value(self, mock_db):
        db = mock_db.return_value
        team_ref = MagicMock()
        team_ref.get.return_value = Mock(exists=True)
        db.collection.return_value.document.return_value = team_ref
        # No collision on the first generated code.
        db.collection.return_value.where.return_value.limit.return_value.get.return_value = []

        result = self._call(
            self._req_with_claim('u1', {'t1': 'admin'}, {'teamId': 't1'}))

        new_code = result['inviteCode']
        # Server charset and length, not the client's 6-char dart:math code.
        self.assertEqual(len(new_code), 8)
        self.assertTrue(set(new_code).issubset(set('ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789')))
        team_ref.update.assert_called_once()
        self.assertEqual(team_ref.update.call_args[0][0]['inviteCode'], new_code)

    @patch('main.get_db')
    def test_retries_until_code_is_unique(self, mock_db):
        db = mock_db.return_value
        team_ref = MagicMock()
        team_ref.get.return_value = Mock(exists=True)
        db.collection.return_value.document.return_value = team_ref
        # First candidate collides with an existing team, second is free.
        db.collection.return_value.where.return_value.limit.return_value.get.side_effect = [
            [Mock()], []
        ]

        result = self._call(
            self._req_with_claim('u1', {'t1': 'admin'}, {'teamId': 't1'}))
        self.assertEqual(len(result['inviteCode']), 8)



if __name__ == '__main__':
    unittest.main()
