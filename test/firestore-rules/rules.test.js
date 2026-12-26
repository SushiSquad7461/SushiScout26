const fs = require('fs');
const path = require('path');
const {
  initializeTestEnvironment,
  assertFails,
  assertSucceeds,
} = require('@firebase/rules-unit-testing');
const {
  collection,
  doc,
  getDoc,
  getDocFromCache,
  getDocs,
  setDoc: rawSetDoc,
  updateDoc: rawUpdateDoc,
  deleteDoc,
  deleteField,
  disableNetwork,
  enableNetwork,
  orderBy,
  query,
  serverTimestamp,
  where,
} = require('firebase/firestore');

// The app adds these fields to each match and event write. Add them here too.
// Without them the rules refuse the write, and a test that expects a refusal
// would pass for the wrong reason. Use rawSetDoc to act as an old app.
const stamp = (version = 1) => ({ syncVersion: version, syncedAt: serverTimestamp() });
const stamped = (ref, data) =>
  /^(matches|events)\//.test(ref.path) ? { ...stamp(), ...data } : data;
const setDoc = (ref, data, options = {}) => rawSetDoc(ref, stamped(ref, data), options);
const updateDoc = (ref, data) => rawUpdateDoc(ref, stamped(ref, data));

let testEnv;

beforeAll(async () => {
  testEnv = await initializeTestEnvironment({
    projectId: 'demo-sushiscout',
    firestore: {
      rules: fs.readFileSync(
        path.resolve(__dirname, '../../firestore.rules'),
        'utf8'
      ),
    },
  });
});

afterAll(() => testEnv.cleanup());
beforeEach(() => testEnv.clearFirestore());

// Alice is an admin of teamA (via her custom claim). Bob is in teamB only.
const alice = () =>
  testEnv.authenticatedContext('alice', { teams: { teamA: 'admin' } }).firestore();
const bob = () =>
  testEnv.authenticatedContext('bob', { teams: { teamB: 'member' } }).firestore();

const anonymous = () => testEnv.unauthenticatedContext().firestore();
// A new account: signed in, but not in a team yet.
const newcomer = () => testEnv.authenticatedContext('newcomer').firestore();

// Write documents as the server does. The rules do not check these.
async function seed(docs) {
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    for (const [docPath, data] of Object.entries(docs)) {
      await setDoc(doc(ctx.firestore(), docPath), data);
    }
  });
}

const matchPath = (teamId) => `matches/${teamId}_2026casf_qm1_7461`;
const matchOf = (teamId) => ({ eventId: `${teamId}_2026casf`, teamId, isDeleted: false });
const seedMatch = (teamId) => seed({ [matchPath(teamId)]: matchOf(teamId) });

test('member reads own team match', async () => {
  await seedMatch('teamA');
  await assertSucceeds(getDoc(doc(alice(), matchPath('teamA'))));
});

test('non-member cannot read another team match', async () => {
  await seedMatch('teamA');
  await assertFails(getDoc(doc(bob(), matchPath('teamA'))));
});

// The last check needs a claim that names the empty team. Without it, the claim
// refuses the read, and the guard for an empty team id is not tested.
test('empty teamId is NOT globally readable', async () => {
  await seedMatch('');
  await assertFails(getDoc(doc(alice(), matchPath(''))));
  const emptyClaim = testEnv.authenticatedContext('eve', { teams: { '': 'member' } }).firestore();
  await assertFails(getDoc(doc(emptyClaim, matchPath(''))));
});

test('member can create a match for own team', async () => {
  await assertSucceeds(
    setDoc(doc(alice(), 'matches/teamA_2026casf_qm1_7461'), {
      eventId: 'teamA_2026casf',
      teamId: 'teamA',
      isDeleted: false,
    })
  );
});

test('member cannot create a match stamped for another team', async () => {
  await assertFails(
    setDoc(doc(alice(), 'matches/teamB_2026casf_m3'), {
      eventId: 'teamB_2026casf',
      teamId: 'teamB',
      isDeleted: false,
    })
  );
});

test('member cannot create a match with own teamId but another team\'s eventId', async () => {
  await assertFails(
    setDoc(doc(alice(), 'matches/teamA_2026casf_m4'), {
      eventId: 'teamB_2026casf',
      teamId: 'teamA',
      isDeleted: false,
    })
  );
});

// Trash does a merge write. If another person deleted the report first, that
// write is a create with no eventId. It must not leave a report that no match
// list and no sheet shows.
test('a report must have an event id', async () => {
  const ref = doc(alice(), matchPath('teamA'));
  await assertFails(setDoc(ref, { teamId: 'teamA', isDeleted: true }, { merge: true }));
  await seedMatch('teamA');
  await assertFails(updateDoc(ref, { eventId: deleteField() }));
});

// An edit uses updateDoc. A merge write would make a new report with no isDeleted,
// and neither the match list nor the trash shows that one.
test('an edit cannot bring back a report that was deleted for good', async () => {
  const ref = doc(alice(), matchPath('teamA'));
  await assertFails(updateDoc(ref, { ...matchOf('teamA'), comments: 'edited' }));
  await seedMatch('teamA');
  await assertSucceeds(updateDoc(ref, { eventId: 'teamA_2026casf', comments: 'edited' }));
});

test('member can delete a report from the trash', async () => {
  await seedMatch('teamA');
  await assertSucceeds(deleteDoc(doc(alice(), matchPath('teamA'))));
});

// --- The two privilege-escalation vectors this fix closes ---

test('client cannot write its own teamMemberships (claim-source escalation)', async () => {
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users/alice'), {
      displayName: 'Alice',
      teamMemberships: {},
    });
  });
  // She may update her profile...
  await assertSucceeds(
    setDoc(doc(alice(), 'users/alice'), { displayName: 'Al' }, { merge: true })
  );
  // ...but NOT teamMemberships (the claim source is server-only).
  await assertFails(
    setDoc(doc(alice(), 'users/alice'), { teamMemberships: { teamB: 'admin' } }, { merge: true })
  );
});

test('client cannot self-insert a team member doc (self-join escalation)', async () => {
  await assertFails(
    setDoc(doc(alice(), 'teams/teamB/members/alice'), { role: 'admin', userId: 'alice' })
  );
});

// --- New: lock teamMemberships on CREATE too, and pin teamId on UPDATE ---

test('client cannot create own user doc with non-empty teamMemberships', async () => {
  await assertFails(
    setDoc(doc(alice(), 'users/alice'), {
      displayName: 'Alice',
      teamMemberships: { teamA: 'admin' },
    })
  );
});

test('client can create own user doc with teamMemberships omitted', async () => {
  await assertSucceeds(
    setDoc(doc(alice(), 'users/alice'), { displayName: 'Alice' })
  );
});

test('client can create own user doc with teamMemberships explicitly empty', async () => {
  await assertSucceeds(
    setDoc(doc(alice(), 'users/alice'), { displayName: 'Alice', teamMemberships: {} })
  );
});

// Change eventId too. If it keeps the teamA prefix, the prefix check refuses the
// write, and the teamId check is not tested.
test('member cannot update a match to reparent it to another team', async () => {
  await seedMatch('teamA');
  await assertFails(
    setDoc(
      doc(alice(), matchPath('teamA')),
      { teamId: 'teamB', eventId: 'teamB_2026casf' },
      { merge: true }
    )
  );
});

test('member can update a teamA match while keeping teamId unchanged', async () => {
  await seedMatch('teamA');
  await assertSucceeds(
    setDoc(doc(alice(), matchPath('teamA')), { isDeleted: true }, { merge: true })
  );
});

// --- Regression: get-or-create flow reads the event BEFORE it exists ---
// A null `resource` made the read rule throw (Null value error) and denied
// the first match submitted for any new event.

test('member can read a NON-EXISTENT event doc for their own team (get-or-create)', async () => {
  await assertSucceeds(getDoc(doc(alice(), 'events/teamA_2026casf')));
});

test('member canNOT read a NON-EXISTENT event doc belonging to another team', async () => {
  await assertFails(getDoc(doc(alice(), 'events/teamB_2026casf')));
});

test('member can read an EXISTING own-team event doc', async () => {
  await testEnv.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'events/teamA_2026casf'), {
      teamId: 'teamA', programType: 'FRC', tbaKey: '2026casf',
    });
  });
  await assertSucceeds(getDoc(doc(alice(), 'events/teamA_2026casf')));
});

// Two scouts can create one event at the same time, or one of them offline. The
// second write is a merge, and it must not change the form and the columns.
describe('the first scout decides the program and the game of an event', () => {
  const path = 'events/teamA_2026casf';
  const event = { teamId: 'teamA', programType: 'FTC', gameId: 'ftc-2026', name: 'x' };
  const without = ({ gameId, ...rest }) => rest; // as an app from before 1.2.0
  const save = (data) => setDoc(doc(alice(), path), data, { merge: true });

  test('another program or game is refused', async () => {
    await seed({ [path]: event });
    await assertFails(save({ ...event, programType: 'FRC', gameId: 'frc-2026' }));
    await assertFails(save({ ...event, gameId: 'ftc-2027' }));
    await assertFails(save({ ...without(event), programType: 'FRC' }));
    await assertFails(updateDoc(doc(alice(), path), { gameId: deleteField() }));
  });

  test('the same program is accepted, also from an app that sends no game', async () => {
    await seed({ [path]: event });
    await assertSucceeds(save(event));
    await assertSucceeds(save(without(event)));
    expect((await getDoc(doc(alice(), path))).data().gameId).toBe('ftc-2026');
  });

  test('an event from an old app gets no game later', async () => {
    await seed({ [path]: without(event) });
    await assertFails(save(event));
    await assertSucceeds(save(without(event)));
  });

  test('the report of the refused scout still arrives', async () => {
    await seed({ [path]: event });
    await assertFails(save({ ...without(event), programType: 'FRC' }));
    await assertSucceeds(setDoc(doc(alice(), 'matches/teamA_2026casf_qm1_7461'), {
      eventId: 'teamA_2026casf', teamId: 'teamA', programType: 'FRC', isDeleted: false,
    }));
  });
});

// Two scouts save the first match of an event at the same time. Each app finds
// no event and creates it, so the second write is an update.
test('two members can create the same event', async () => {
  const second = testEnv.authenticatedContext('carol', { teams: { teamA: 'member' } }).firestore();
  const event = { teamId: 'teamA', programType: 'FRC', tbaKey: '2026casf', autoCreated: true };
  for (const db of [alice(), second]) {
    await assertSucceeds(setDoc(doc(db, 'events/teamA_2026casf'), event, { merge: true }));
  }
});

// ---------------------------------------------------------------------------
// People outside the team
// ---------------------------------------------------------------------------

// One document in each collection that a rule names. All team data is teamA's.
const everyDocument = {
  [matchPath('teamA')]: matchOf('teamA'),
  'events/teamA_2026casf': { teamId: 'teamA', programType: 'FRC' },
  'teams/teamA': { name: '254', inviteCode: 'AAAA1111', ownerId: 'alice' },
  'teams/teamA/members/alice': { role: 'admin', userId: 'alice' },
  'teamSettings/teamA': { defaultEventCode: '2026casf' },
  'users/alice': { displayName: 'Alice' },
  'config/app': { minSyncVersion: 1 },
  'config/games': { json: '{}' },
  'tba_cache/2026casf': { matches: [] },
  'ftc_cache/USCASF': { matches: [] },
  'schedules/2026casf_qm1': { matchNumber: 1 },
};

describe('a caller who is not signed in', () => {
  test.each(Object.keys(everyDocument))('cannot read, change, or delete %s', async (docPath) => {
    await seed(everyDocument);
    const ref = doc(anonymous(), docPath);
    await assertFails(getDoc(ref));
    await assertFails(updateDoc(ref, { note: 'x' }));
    await assertFails(deleteDoc(ref));
  });

  test.each(Object.keys(everyDocument))('cannot create %s', async (docPath) => {
    await assertFails(setDoc(doc(anonymous(), docPath), everyDocument[docPath]));
  });
});

describe.each([
  ['a member of another team', bob],
  ['a signed-in person with no team', newcomer],
])('%s', (_, outsider) => {
  beforeEach(() => seed(everyDocument));

  // With the invite code, they could join the team.
  test('cannot read the invite code, the members, or the settings', async () => {
    await assertFails(getDoc(doc(outsider(), 'teams/teamA')));
    await assertFails(getDoc(doc(outsider(), 'teams/teamA/members/alice')));
    await assertFails(getDoc(doc(outsider(), 'teamSettings/teamA')));
  });

  test('cannot read, change, or delete an event', async () => {
    const ref = doc(outsider(), 'events/teamA_2026casf');
    await assertFails(getDoc(ref));
    await assertFails(updateDoc(ref, { programType: 'FTC' }));
    await assertFails(deleteDoc(ref));
  });

  test('cannot read, change, or delete a report', async () => {
    const ref = doc(outsider(), matchPath('teamA'));
    await assertFails(getDoc(ref));
    await assertFails(updateDoc(ref, { isDeleted: true }));
    await assertFails(deleteDoc(ref));
  });

  test('cannot create or change the team settings', async () => {
    await assertFails(updateDoc(doc(outsider(), 'teamSettings/teamA'), { defaultEventCode: 'x' }));
    await assertFails(setDoc(doc(outsider(), 'teamSettings/teamC'), { defaultEventCode: 'x' }));
  });
});

// For a query, the rules check the filters and not each document. So a query
// with no team filter fails, even if every result is from the caller's team.
// Keep these the same as _matchesQuery and getEvents in firestore_repository.dart.
describe('list queries', () => {
  const byTeam = (teamId) => (teamId ? [where('teamId', '==', teamId)] : []);
  const matchList = (db, teamId, isDeleted = false) =>
    getDocs(query(
      collection(db, 'matches'),
      where('eventId', '==', 'teamA_2026casf'),
      where('isDeleted', '==', isDeleted),
      ...byTeam(teamId),
      orderBy('createdAt', 'desc')
    ));
  const eventList = (db, teamId) => getDocs(query(collection(db, 'events'), ...byTeam(teamId)));
  const ids = (snapshot) => snapshot.docs.map((d) => d.id);

  beforeEach(() =>
    seed({
      'matches/teamA_2026casf_qm1_1': { ...matchOf('teamA'), createdAt: new Date(1000) },
      'matches/teamA_2026casf_qm2_1': { ...matchOf('teamA'), createdAt: new Date(2000) },
      'matches/teamA_2026casf_qm3_1': { ...matchOf('teamA'), createdAt: new Date(3000), isDeleted: true },
      'matches/teamB_2026casf_qm1_1': { ...matchOf('teamB'), createdAt: new Date(1000) },
      'events/teamA_2026casf': { teamId: 'teamA' },
      'events/teamB_2026casf': { teamId: 'teamB' },
    })
  );

  test('a member can list the reports, the trash, and the events of their team', async () => {
    expect(ids(await assertSucceeds(matchList(alice(), 'teamA')))).toEqual([
      'teamA_2026casf_qm2_1', 'teamA_2026casf_qm1_1',
    ]);
    expect(ids(await assertSucceeds(matchList(alice(), 'teamA', true)))).toEqual(['teamA_2026casf_qm3_1']);
    expect(ids(await assertSucceeds(eventList(alice(), 'teamA')))).toEqual(['teamA_2026casf']);
  });

  test('a list with no team filter is refused', async () => {
    await assertFails(matchList(alice()));
    await assertFails(eventList(alice()));
  });

  test('a list of another team is refused', async () => {
    for (const outsider of [bob(), newcomer(), anonymous()]) {
      await assertFails(matchList(outsider, 'teamA'));
      await assertFails(eventList(outsider, 'teamA'));
    }
  });

  // The emulator needs no index. The live database refuses the match list
  // without this one, and no scout sees a report.
  test('the index for the match list exists', () => {
    const { indexes } = JSON.parse(
      fs.readFileSync(path.resolve(__dirname, '../../firestore.indexes.json'), 'utf8')
    );
    const matchIndexes = indexes
      .filter((index) => index.collectionGroup === 'matches')
      .map(({ fields }) => {
        const last = fields[fields.length - 1];
        const filters = fields.slice(0, -1).map((field) => field.fieldPath).sort();
        return [...filters, `${last.fieldPath} ${last.order}`].join(', ');
      });
    expect(matchIndexes).toContain('eventId, isDeleted, teamId, createdAt DESCENDING');
  });
});

describe('a user profile belongs to one person', () => {
  beforeEach(() =>
    seed({
      'users/alice': {
        displayName: 'Alice',
        email: 'alice@example.com',
        currentTeamId: 'teamA',
        teamMemberships: { teamA: 'admin', teamB: 'member' },
      },
    })
  );

  // The app does this at sign-in, and when the person changes team.
  test('they can read it and change their active team', async () => {
    const ref = doc(alice(), 'users/alice');
    await assertSucceeds(getDoc(ref));
    await assertSucceeds(updateDoc(ref, { lastLoginAt: new Date() }));
    await assertSucceeds(setDoc(ref, { currentTeamId: 'teamB' }, { merge: true }));
  });

  test('no other person can read, create, change, or delete it', async () => {
    const ref = doc(bob(), 'users/alice');
    await assertFails(getDoc(ref));
    await assertFails(updateDoc(ref, { displayName: 'x' }));
    await assertFails(deleteDoc(ref));
    await assertFails(setDoc(doc(bob(), 'users/carol'), { displayName: 'x' }));
  });

  // The claim comes from this map. Without it, the next join removes the
  // person's other teams from the claim.
  test('they cannot erase their own teamMemberships', async () => {
    const ref = doc(alice(), 'users/alice');
    await assertFails(updateDoc(ref, { teamMemberships: deleteField() }));
    await assertFails(setDoc(ref, { displayName: 'Alice' }));
    await assertFails(deleteDoc(ref));
  });
});

describe('collections that only the server writes', () => {
  test.each([
    'config/app',
    'config/games',
    'tba_cache/2026casf',
    'ftc_cache/USCASF',
    'schedules/2026casf_qm1',
    'sheet_leases/sheet_event',
  ])('no client can create, change, or delete %s', async (docPath) => {
    const ref = doc(alice(), docPath);
    await assertFails(setDoc(ref, { note: 'x' }));
    await seed({ [docPath]: { note: 'server' } });
    await assertFails(updateDoc(ref, { note: 'x' }));
    await assertFails(deleteDoc(ref));
  });

  test('no client can read a sheet lease', async () => {
    await seed({ 'sheet_leases/sheet_event': { owner: 'x' } });
    await assertFails(getDoc(doc(alice(), 'sheet_leases/sheet_event')));
    await assertFails(getDocs(collection(alice(), 'sheet_leases')));
  });
});

// --- googleSheetId is server-authoritative: only the set_team_sheet
// callable (Admin SDK) may write it, since it validates the sheet with a
// write probe first. A client write would let any member silently redirect
// the team's export.

describe('teamSettings googleSheetId is server-authoritative', () => {
  const memberOfTeamA = () =>
    testEnv.authenticatedContext('carol', { teams: { teamA: 'member' } }).firestore();
  const adminOfTeamA = () =>
    testEnv.authenticatedContext('dave', { teams: { teamA: 'admin' } }).firestore();

  test('member cannot set googleSheetId', async () => {
    await assertFails(
      setDoc(doc(memberOfTeamA(), 'teamSettings/teamA'), { googleSheetId: 'evil' }, { merge: true })
    );
  });

  test('admin cannot set googleSheetId either', async () => {
    await assertFails(
      setDoc(doc(adminOfTeamA(), 'teamSettings/teamA'), { googleSheetId: 'evil' }, { merge: true })
    );
  });

  test('member cannot replace an existing googleSheetId', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'teamSettings/teamA'), { googleSheetId: 'sheet-1' });
    });
    await assertFails(
      setDoc(doc(memberOfTeamA(), 'teamSettings/teamA'), { googleSheetId: 'sheet-2' }, { merge: true })
    );
  });

  // The stored sheet id must not stop the other fields. A check for the key in
  // the new document, and not for a change, would refuse this.
  test('member of a team with a sheet can read the settings and change the event', async () => {
    await seed({ 'teamSettings/teamA': { googleSheetId: 'sheet-1', defaultEventCode: 'casf' } });
    const ref = doc(memberOfTeamA(), 'teamSettings/teamA');
    await assertSucceeds(getDoc(ref));
    await assertSucceeds(setDoc(ref, { defaultEventCode: 'waore' }, { merge: true }));
  });

  test('non-member cannot read teamSettings', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'teamSettings/teamA'), { defaultEventCode: 'waore' });
    });
    await assertFails(getDoc(doc(bob(), 'teamSettings/teamA')));
  });

  // --- Field-removal bypass: a plain "does the result contain the key"
  // check is fooled by writes that make the key disappear entirely.

  test('member cannot erase googleSheetId via non-merge setDoc', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'teamSettings/teamA'), {
        googleSheetId: 'sheet-1',
        defaultEventCode: 'waore',
      });
    });
    // Non-merge setDoc: the resulting document has no googleSheetId key at
    // all, which is a removal, not merely an absent-from-payload field.
    await assertFails(
      setDoc(doc(memberOfTeamA(), 'teamSettings/teamA'), { defaultEventCode: 'waore' })
    );
  });

  test('member cannot erase googleSheetId via deleteField()', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'teamSettings/teamA'), {
        googleSheetId: 'sheet-1',
        defaultEventCode: 'waore',
      });
    });
    await assertFails(
      updateDoc(doc(memberOfTeamA(), 'teamSettings/teamA'), {
        googleSheetId: deleteField(),
      })
    );
  });

  test('member cannot delete a teamSettings doc', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'teamSettings/teamA'), { googleSheetId: 'sheet-1' });
    });
    await assertFails(deleteDoc(doc(memberOfTeamA(), 'teamSettings/teamA')));
  });

  test('admin cannot delete a teamSettings doc either', async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'teamSettings/teamA'), { googleSheetId: 'sheet-1' });
    });
    await assertFails(deleteDoc(doc(adminOfTeamA(), 'teamSettings/teamA')));
  });

  test('member can create a teamSettings doc without googleSheetId', async () => {
    await assertSucceeds(
      setDoc(doc(memberOfTeamA(), 'teamSettings/teamA'), { defaultEventCode: 'waore' })
    );
  });
});

// ---------------------------------------------------------------------------
// Security review 2026-07-28: the team document and the events namespace
// ---------------------------------------------------------------------------

describe('teams doc is server-authoritative', () => {
  const memberOfTeamA = () =>
    testEnv.authenticatedContext('mem', { teams: { teamA: 'member' } }).firestore();
  const adminOfTeamA = () =>
    testEnv.authenticatedContext('adm', { teams: { teamA: 'admin' } }).firestore();

  async function seedTeam() {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'teams/teamA'), {
        name: '254',
        inviteCode: 'AAAA1111',
        createdBy: 'adm',
        memberCount: 2,
        isMasterTeam: false,
      });
    });
  }

  test('member can still read own team', async () => {
    await seedTeam();
    await assertSucceeds(getDoc(doc(memberOfTeamA(), 'teams/teamA')));
  });

  // The invite code is the only credential join_team accepts. A member who
  // could rewrite it could collide it with another team's code and hijack
  // that team's incoming scouts.
  test('member cannot rewrite inviteCode', async () => {
    await seedTeam();
    await assertFails(
      updateDoc(doc(memberOfTeamA(), 'teams/teamA'), { inviteCode: 'HIJACK00' })
    );
  });

  test('admin cannot rewrite inviteCode either (callable-only path)', async () => {
    await seedTeam();
    await assertFails(
      updateDoc(doc(adminOfTeamA(), 'teams/teamA'), { inviteCode: 'HIJACK00' })
    );
  });

  // createdBy was the ONLY authorization check on invite rotation, and it was
  // enforced client-side against this field.
  test('member cannot rewrite createdBy to themselves', async () => {
    await seedTeam();
    await assertFails(
      updateDoc(doc(memberOfTeamA(), 'teams/teamA'), { createdBy: 'mem' })
    );
    await assertFails(
      updateDoc(doc(adminOfTeamA(), 'teams/teamA'), { ownerId: 'mem' })
    );
  });

  test('member cannot forge memberCount or isMasterTeam', async () => {
    await seedTeam();
    await assertFails(
      updateDoc(doc(memberOfTeamA(), 'teams/teamA'), { memberCount: 999 })
    );
    await assertFails(
      updateDoc(doc(memberOfTeamA(), 'teams/teamA'), { isMasterTeam: true })
    );
  });

  test('client cannot create a team doc directly', async () => {
    await assertFails(
      setDoc(doc(adminOfTeamA(), 'teams/teamNew'), { name: '254', inviteCode: 'X' })
    );
  });

  test('admin cannot delete the team doc', async () => {
    await seedTeam();
    await assertFails(deleteDoc(doc(adminOfTeamA(), 'teams/teamA')));
  });

  // A list would show the invite code of every team.
  test('nobody can list the teams or search for an invite code', async () => {
    await seedTeam();
    for (const db of [bob(), memberOfTeamA()]) {
      await assertFails(getDocs(collection(db, 'teams')));
      await assertFails(getDocs(query(collection(db, 'teams'), where('inviteCode', '==', 'AAAA1111'))));
    }
  });

  // A member document decides who is an admin (_require_admin_of_team).
  test('nobody can change a member doc, not even an admin', async () => {
    await seed({
      'teams/teamA/members/adm': { role: 'admin', userId: 'adm' },
      'teams/teamA/members/mem': { role: 'member', userId: 'mem' },
    });
    for (const db of [memberOfTeamA(), adminOfTeamA()]) {
      await assertFails(updateDoc(doc(db, 'teams/teamA/members/mem'), { role: 'admin' }));
      await assertFails(deleteDoc(doc(db, 'teams/teamA/members/mem')));
      await assertFails(setDoc(doc(db, 'teams/teamA/members/friend'), { role: 'admin' }));
    }
  });

  // A marker refuses a person at once. A client that could write one could lock
  // out an admin. A client that could delete one could undo a removal.
  test('an active member cannot read, create, or delete a removal marker', async () => {
    await seed({ 'teams/teamA/removedMembers/gone': { removedBy: 'adm' } });
    for (const db of [memberOfTeamA(), adminOfTeamA()]) {
      await assertFails(getDoc(doc(db, 'teams/teamA/removedMembers/gone')));
      await assertFails(deleteDoc(doc(db, 'teams/teamA/removedMembers/gone')));
      await assertFails(setDoc(doc(db, 'teams/teamA/removedMembers/adm'), { removedBy: 'mem' }));
    }
  });
});

describe('events cannot be squatted across teams', () => {
  test('member can create an event under own team prefix', async () => {
    await assertSucceeds(
      setDoc(doc(alice(), 'events/teamA_2026casj'), {
        teamId: 'teamA',
        programType: 'FRC',
        tbaKey: '2026casj',
      })
    );
  });

  // The core squat: own teamId in the payload, VICTIM's id in the document id.
  // Once written, every later rule evaluates against the squatter's teamId, so
  // the victim team can no longer read, update, or delete their own event id.
  test('member cannot squat another team\'s event id', async () => {
    await assertFails(
      setDoc(doc(alice(), 'events/teamB_2026casj'), {
        teamId: 'teamA',
        programType: 'FTC',
        tbaKey: '2026casj',
      })
    );
  });

  test('member cannot create an event stamped for another team', async () => {
    await assertFails(
      setDoc(doc(alice(), 'events/teamB_2026casj'), {
        teamId: 'teamB',
        programType: 'FRC',
        tbaKey: '2026casj',
      })
    );
  });

  // Alice would lose the event, and teamB would own an id that it cannot use.
  test('member cannot give an existing event to another team', async () => {
    await seed({ 'events/teamA_2026casj': { teamId: 'teamA', programType: 'FRC' } });
    await assertFails(updateDoc(doc(alice(), 'events/teamA_2026casj'), { teamId: 'teamB' }));
  });
});

// The check must include the "_". Without it, teamA could write for teamAB.
test('a team id that starts with your team id is not your team', async () => {
  await assertFails(setDoc(doc(alice(), 'events/teamAB_2026casf'), { teamId: 'teamA' }));
  await assertFails(setDoc(doc(alice(), matchPath('teamAB')), matchOf('teamA')));
  const ref = doc(alice(), matchPath('teamA'));
  await assertFails(setDoc(ref, { ...matchOf('teamA'), eventId: 'teamAB_2026casf' }));
  await seedMatch('teamA');
  await assertFails(updateDoc(ref, { eventId: 'teamAB_2026casf' }));
});

test('member cannot rewrite the eventId of a match to an out-of-team value', async () => {
  await seedMatch('teamA');
  await assertFails(
    updateDoc(doc(alice(), matchPath('teamA')), { eventId: 'teamB_2026casj' })
  );
});

// Match ids are not random. The app builds them from public values plus the
// team id: `{teamId}_{eventCode}_qm{match}_{robot}`. A squatted id is therefore
// predictable for anyone who learns a team id (for example, a former member).
describe('match document ids are bound to the owning team', () => {
  const victimMatch = 'matches/teamA_2026casf_qm1_7461';
  const squat = {
    eventId: 'teamB_2026casf',
    teamId: 'teamB',
    isDeleted: false,
  };

  test('member cannot squat another team\'s match id', async () => {
    await assertFails(setDoc(doc(bob(), victimMatch), squat));
  });

  // The app writes with set+merge and does not wait for the server, so a
  // denied save still shows "Match Saved!". The victim gets no error.
  test('a squat attempt does not block the owning team\'s save', async () => {
    await setDoc(doc(bob(), victimMatch), squat).catch(() => {});
    await assertSucceeds(
      setDoc(
        doc(alice(), victimMatch),
        { eventId: 'teamA_2026casf', teamId: 'teamA', isDeleted: false },
        { merge: true }
      )
    );
  });

  // The Sheets export finds a row by document id, and also accepts a bare
  // matchId (no robot number). That id has no Firestore document of its own.
  test('member cannot create a doc under another team\'s bare matchId', async () => {
    await assertFails(setDoc(doc(bob(), 'matches/teamA_2026casf_qm1'), squat));
  });

  test('member cannot create a match id with no team prefix', async () => {
    await assertFails(setDoc(doc(bob(), 'matches/m2'), squat));
  });

  // Reports from before composite ids must stay editable: only create is bound.
  test('member can still update an existing match with an unprefixed id', async () => {
    await seed({ 'matches/m1': matchOf('teamA') });
    await assertSucceeds(
      setDoc(doc(alice(), 'matches/m1'), { comments: 'edited' }, { merge: true })
    );
  });
});

// ---------------------------------------------------------------------------
// remove_team_member: a removed member's token stays valid for up to an hour
// ---------------------------------------------------------------------------

describe('a removed member is refused while their old token is still valid', () => {
  // The claim still names teamA, exactly like a token minted before removal.
  const removed = () =>
    testEnv.authenticatedContext('mem', { teams: { teamA: 'member', teamB: 'member' } }).firestore();
  const stillMember = () =>
    testEnv.authenticatedContext('other', { teams: { teamA: 'member' } }).firestore();

  const match = { eventId: 'teamA_2026casf', teamId: 'teamA', isDeleted: false };

  beforeEach(async () => {
    await testEnv.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, 'teams/teamA'), { name: '254', inviteCode: 'NEWCODE1' });
      await setDoc(doc(db, 'teams/teamA/members/other'), { role: 'member' });
      await setDoc(doc(db, 'teams/teamA/removedMembers/mem'), { removedBy: 'adm' });
      await setDoc(doc(db, 'teamSettings/teamA'), { defaultEventCode: '2026casf' });
      await setDoc(doc(db, 'events/teamA_2026casf'), { teamId: 'teamA' });
      await setDoc(doc(db, 'matches/teamA_2026casf_qm1_254'), match);
    });
  });

  // With the new code they could call join_team and undo the removal.
  test('cannot read the new invite code or the member list', async () => {
    await assertFails(getDoc(doc(removed(), 'teams/teamA')));
    await assertFails(getDoc(doc(removed(), 'teams/teamA/members/other')));
  });

  test('cannot create, change, or delete match reports', async () => {
    const ref = doc(removed(), 'matches/teamA_2026casf_qm1_254');
    await assertFails(setDoc(doc(removed(), 'matches/teamA_2026casf_qm2_254'), match));
    await assertFails(updateDoc(ref, { isDeleted: true }));
    await assertFails(deleteDoc(ref));
  });

  test('cannot create, change, or delete events', async () => {
    const ref = doc(removed(), 'events/teamA_2026casf');
    await assertFails(setDoc(doc(removed(), 'events/teamA_2026wasno'), { teamId: 'teamA' }));
    await assertFails(updateDoc(ref, { name: 'x' }));
    await assertFails(deleteDoc(ref));
  });

  test('cannot read or change team settings', async () => {
    await assertFails(getDoc(doc(removed(), 'teamSettings/teamA')));
    await assertFails(updateDoc(doc(removed(), 'teamSettings/teamA'), { defaultEventCode: 'x' }));
    await testEnv.withSecurityRulesDisabled((ctx) => deleteDoc(doc(ctx.firestore(), 'teamSettings/teamA')));
    await assertFails(setDoc(doc(removed(), 'teamSettings/teamA'), { defaultEventCode: 'x' }));
  });

  test('cannot delete their own removal marker', async () => {
    await assertFails(deleteDoc(doc(removed(), 'teams/teamA/removedMembers/mem')));
  });

  test('keeps access to their other team', async () => {
    await assertSucceeds(
      setDoc(doc(removed(), 'matches/teamB_2026casf_qm1_254'), {
        eventId: 'teamB_2026casf', teamId: 'teamB', isDeleted: false,
      })
    );
  });

  test('does not affect the rest of the team', async () => {
    await assertSucceeds(getDoc(doc(stillMember(), 'teams/teamA')));
    await assertSucceeds(
      updateDoc(doc(stillMember(), 'matches/teamA_2026casf_qm1_254'), { isDeleted: true })
    );
  });
});

// Only a compatible app version can sync. An app from before 1.0.0 sends no
// stamp, and a merge write keeps the stamp that the last app left behind.
describe('only a compatible app version can write reports and events', () => {
  const match = { eventId: 'teamA_2026casf', teamId: 'teamA', isDeleted: false };
  const event = { teamId: 'teamA', programType: 'FRC' };
  const matchDoc = (db) => doc(db, 'matches/teamA_2026casf_qm1_7461');
  const eventDoc = (db) => doc(db, 'events/teamA_2026casf');
  const merge = { merge: true };

  const setMinimum = (data) =>
    testEnv.withSecurityRulesDisabled((ctx) => rawSetDoc(doc(ctx.firestore(), 'config/app'), data));

  test('an app with no stamp cannot create', async () => {
    await assertFails(rawSetDoc(matchDoc(alice()), match));
    await assertFails(rawSetDoc(eventDoc(alice()), event));
  });

  test('an app with no stamp cannot change what a compatible app wrote', async () => {
    await assertSucceeds(setDoc(matchDoc(alice()), match));
    await assertSucceeds(setDoc(eventDoc(alice()), event));
    await assertFails(rawSetDoc(matchDoc(alice()), { ...match, comments: 'x' }, merge));
    await assertFails(rawSetDoc(matchDoc(alice()), { teamId: 'teamA', isDeleted: true }, merge));
    await assertFails(rawSetDoc(eventDoc(alice()), { ...event, name: 'x' }, merge));
  });

  test('a compatible app can trash, restore and edit a report with no stamp', async () => {
    await testEnv.withSecurityRulesDisabled((ctx) => rawSetDoc(matchDoc(ctx.firestore()), match));
    for (const change of [{ isDeleted: true }, { isDeleted: false }, { comments: 'x' }]) {
      await assertSucceeds(setDoc(matchDoc(alice()), { teamId: 'teamA', ...change }, merge));
    }
  });

  test('the stamp must be from this write, and the version must be a number', async () => {
    await assertFails(rawSetDoc(matchDoc(alice()), { ...match, syncVersion: 1 }));
    await assertFails(rawSetDoc(matchDoc(alice()), { ...match, syncVersion: 1, syncedAt: new Date() }));
    await assertFails(rawSetDoc(matchDoc(alice()), { ...match, ...stamp('9') }));
    await assertFails(rawSetDoc(matchDoc(alice()), { ...match, ...stamp(0) }));
  });

  test('config/app raises the minimum', async () => {
    await setMinimum({ minSyncVersion: 2 });
    await assertFails(rawSetDoc(matchDoc(alice()), { ...match, ...stamp(1) }));
    await assertFails(rawSetDoc(eventDoc(alice()), { ...event, ...stamp(1) }));
    await assertSucceeds(rawSetDoc(matchDoc(alice()), { ...match, ...stamp(2) }));
    await assertSucceeds(rawSetDoc(eventDoc(alice()), { ...event, ...stamp(3) }));
  });

  test('config/app without the field does not stop every team', async () => {
    await setMinimum({ note: 'x' });
    await assertSucceeds(setDoc(matchDoc(alice()), match));
    await assertFails(rawSetDoc(matchDoc(alice()), { ...match, ...stamp(0) }));
  });

  // Someone types the number by hand in the Firebase console. The app ignores
  // a minimum that is not a number, so the rules must ignore it too.
  test('a minimum that is not a number does not stop every team', async () => {
    for (const minSyncVersion of ['2', null, true]) {
      await setMinimum({ minSyncVersion });
      await assertSucceeds(setDoc(matchDoc(alice()), match));
      await assertFails(rawSetDoc(matchDoc(alice()), { ...match, ...stamp(0) }));
    }
  });

  // The app shows UpdateRequiredScreen before the person picks a team.
  test('every signed-in person can read config/app and the games', async () => {
    await assertSucceeds(getDoc(doc(alice(), 'config/app')));
    await assertSucceeds(getDoc(doc(newcomer(), 'config/app')));
    await assertSucceeds(getDoc(doc(alice(), 'config/games')));
  });

  // A report saved offline waits in the app. Firestore fills in syncedAt when
  // the write arrives, so the wait does not make the stamp old.
  test('a report that was saved offline uploads later', async () => {
    const db = alice();
    await disableNetwork(db);
    const saved = setDoc(matchDoc(db), match);
    expect((await getDocFromCache(matchDoc(db))).metadata.hasPendingWrites).toBe(true);
    await enableNetwork(db);
    await assertSucceeds(saved);
  });
});
