# CLAUDE.md

This file gives guidance to Claude Code (claude.ai/code) for work in this
repository.

## Project Overview

SushiScout is an FRC/FTC robotics scouting app. Scouts use the Flutter
app to record match data at competitions. The app syncs this data to
Firestore and to Google Sheets for analysis.

## Active roadmap

A simplification effort is in progress. **Before you start any refactor,
or any "why is this so complex" work, read
[`docs/superpowers/specs/2026-07-21-simplification-roadmap.md`](docs/superpowers/specs/2026-07-21-simplification-roadmap.md).**
That document holds the audit evidence, the requirements the user already
decided, FRC prior-art research, and the scope of the remaining steps.
All four steps are done: team isolation, the one-way Sheets export, the single
offline store, and the game files (Step 4).

## Version compatibility

**All app versions with the same major number must work together.** So 1.0.0 must
work with the server and with the data of each 1.x.x release, and 2.0.0 with each
2.x.x release. The server means the functions, the rules, and the published
games. Scouts update late, and a report from an old app must not get lost.

- Before you change a rule, a function, or a document, ask what the oldest app
  with this major number sends and reads. For 1.x.x, that is 1.0.0.
- Do not remove or rename a stored field, and do not change its type or meaning.
  A new field must be optional. The server must accept a write without it.
- Do not set `minSyncVersion` to a number that stops an app with the same major
  number. Only a new major version can stop older apps.
- If a change cannot follow these rules, stop and ask the user. It must wait for
  the next major version.

## Documentation Style

Write new docs, specs, and plans in **ASD-STE100 Simplified Technical
English (STE)**. Apply these rules:

- Write one instruction per sentence.
- Use active voice. Reserve passive voice for cases where the actor truly
  does not matter.
- Use only simple verb tenses: infinitive, imperative, simple present,
  simple past, and simple future. Do not use compound tenses such as "has
  been" or "will have."
- Keep sentences to about 20 words for instructions, and about 25 words
  for descriptive text.
- Do not use phrasal verbs (verb plus preposition, such as "set up" or
  "carry out"). Use one plain verb instead.
- Do not use semicolons. Write two separate sentences instead.
- Do not stack more than three nouns in a row as a modifier.
- Use numbered or bulleted lists for a sequence, a condition, or an
  enumeration, instead of writing it as one long sentence.
- Keep every technical fact, warning, and caveat exact. Simplify
  sentence structure only. Do not remove or soften a security warning, a
  number, or a scope qualifier to shorten a sentence.
- Repo-specific technical terms (Firestore, Riverpod, callable, and
  similar terms) stay as-is. STE's plain-word dictionary is a guide for
  prose, not a hard rule for this repo's technical vocabulary.

This rule applies to new files under `docs/superpowers/specs/` and
`docs/superpowers/plans/`, and to READMEs and other prose docs. It does
not apply retroactively to specs and plans already committed — those stay
as a historical record.

## Architecture

**Frontend** (`frontend/`): a Flutter app. It uses Riverpod for state
management. It targets Windows, macOS, Linux, Android, iOS, and the web.
Firebase Auth grants team-scoped access.

**Backend** (`functions/`): Python 3.11 Firebase Cloud Functions. These
functions export Firestore match data, one way, to each team's own
Google Sheet. Data flows from Firestore to Sheets only. There is no
reverse path.

### Frontend Architecture (single store)

Firestore is the app's only data store. Firestore's own on-disk
persistence (`persistenceEnabled`, `CACHE_SIZE_UNLIMITED`, set in
`main.dart`) provides offline support. The app has no local SQLite
database and no sync queue. Writes go straight to Firestore. When the
network is unreachable, Firestore queues each write durably on disk, then
sends it once the stream recovers. The UI reads through
`firestoreRepositoryProvider` (`data/repositories/providers.dart`).
`matchesViewProvider` is the single live matches subscription. Both the
match list and the connection-status widgets share this subscription.

### Firestore Collections

- `events` — competition events, each with a `programType` (FRC or FTC),
  a `tbaKey`, and a `teamId`
- `matches` — a top-level collection of match reports, each with an
  `eventId` field (this collection was recently refactored out of a
  subcollection)
- `tba_cache` — cached Blue Alliance API responses, with a 24-hour TTL
- `config/games` — the published games, as one JSON string (see "Games").
- `config/app` — one document. `minSyncVersion` is the oldest sync version
  that can write. If the document does not exist, the minimum is 1.
- `sheet_leases` — server-only locks for the Sheets export. No rule names
  this collection, so clients cannot read it or write it.

### Games

**No code knows a game.** One JSON file in `functions/games` describes each game.
The form (`GameForm`), the details screen, the exports, the sheet, and the stats
tab read it. For a new game, follow [`docs/NEW_GAME.md`](docs/NEW_GAME.md). Keep
these rules:

- After a change in `functions/games`, run `python scripts/games.py check`. It
  writes `bundled_games.g.dart`. A test fails if the two differ.
- `config/games` in Firestore holds the published copy. It wins over the files,
  in the app and in the export. A merge does not publish a game.
- `gameId` on an event decides its sheet columns. `gameId` on a report decides its
  form. Without a `gameId`, the legacy game applies. Do not change `legacy` in
  `catalog.json`.
- `GameCatalog.ofEvent` and `Catalog.resolve` in `functions/services/games.py`
  must follow the same rules.
- `functions/services/games.py` and `sheet_style.py` use only the standard library,
  because `scripts/games.py` runs without the venv.
- For a new kind of control, change `games.py`, `game.dart`, and `GameForm`. An old
  app cannot read it, so increase `FORMAT`. This breaks compatibility, so it must
  wait for a new major version.
- The rules let no app change the `programType` or the `gameId` of an event that
  exists. The first scout decides. Correct a wrong one in the Firebase console.

### Auth & Team Isolation

- Firebase Auth grants access two ways: Google Sign-In (on mobile and
  web) and email/password (on desktop).
- **The server, not the client, owns membership.** Firestore rules trust
  only the `{teams: {teamId: role}}` custom auth claim. Only the
  membership callables can mint this claim, and they do so through the
  Admin SDK: `create_team`, `join_team`, `leave_team`, `delete_team`,
  `remove_team_member`, `set_team_member_role`, and
  `transfer_team_ownership`. A client **cannot** write
  `users/{uid}.teamMemberships` or `teams/{tid}/members/**` — rules deny
  both writes. Do not "simplify" this back to a client write, and do not
  add a trigger that mirrors a client-writable field into the claim.
  Either change would open a privilege-escalation hole: any user could
  then assert membership in any team.
- `team_repository`'s `createTeam`, `joinTeamByCode`, and `leaveTeam`
  methods call those callables. Reads stay client-side.
- After a create, join, or leave, the client must force a token refresh:
  call `getIdToken(true)`, exposed as `AuthService.forceRefreshClaims`.
  Without this call, the new claim is not yet in the token.
- An admin can also change a person's role from another device. When the
  app loads the profile, `AuthService.refreshStaleClaims` compares the
  token with the stored roles, and refreshes the token if they differ. Do
  not await this call: the app must open without a network.
- **Each team has one owner: `teams/{teamId}.ownerId`.** The person who
  creates the team is the first owner. Only the owner can change who the
  admins are, remove an admin, and transfer the team.
  - The claim does not name the owner. The owner's role in the claim and in
    the member document is `admin`.
  - A team from before the owner role has no `ownerId`. Its `createdBy` owns
    it (`_team_owner` on the server, `Team.ownerId` in the app).
  - The owner cannot leave the team, and nobody can remove or demote the
    owner. So a team always has an owner.
  - If the owner deletes their account, no callable can repair the team. Set
    `ownerId` to the uid of an admin in the Firebase console.
- **Gate each admin-only callable with `_require_admin_of_team`.** It checks
  the claim and the member document. The owner can demote an admin, and the
  old token then says `admin` for up to one hour. A check of the claim alone
  lets that person change the invite code or the team's sheet.
- The provider chain `activeTeamIdProvider` → `currentTeamIdProvider` →
  `FirestoreRepository(teamId:)` filters every query by team.
- **A membership write changes one entry only.** `set(..., merge=True)`
  merges nested maps, so a team that is absent from the new map stays in
  `users/{uid}.teamMemberships`. `leave_team` had this bug: the next
  `create_team` or `join_team` put the old team in the claim again. To
  remove an entry, use `DELETE_FIELD` (`_user_without_team`). After the
  commit, call `_sync_team_claims`.
- **A membership write carries a precondition.** Two calls can pass the
  same check at the same moment. `join_team` uses `create`, so a double
  tap counts one person once. `leave_team`, `remove_team_member`, and
  `set_team_member_role` fail if the member document changed after the
  check, and then try again (`_retry_on_conflict`). A transfer always
  changes that document (`ownerSince`), so a new owner cannot leave or
  lose the role by accident. Do not use a transaction for a membership
  change. It locks each document that it reads, so calls at the same
  moment block each other, and all of them can fail. A whole team joins at
  the same time.
- **A leave waits for the uploads first** (`TeamRepository.leaveTeam`). The
  server refuses the reports of a person who left, and their only copy is on
  the device.
- **A form and the trash keep the team that they were opened for.** A slow
  team switch can end while they are open. A save for the new team with an
  event of the old team is refused, and the report is lost.
- `switchTeam` needs no token refresh. The claim already lists every
  team the user belongs to. The active team is separate state. Only if the
  server refuses the team does the app get a new token and try one more
  time (`_readTeam`).
- Do not await `updateCurrentTeamId`. Offline, that write completes only
  when the network returns, and the team switch waited for it.
- Event ids are composite: `{teamId}_{eventCode}`
  (`currentEventIdProvider`). The raw code
  (`currentEventCodeProvider` / `Event.tbaKey`) serves only the public
  `schedules` and TBA lookups.
- Onboarding an existing user to this model needs a one-time **claims
  backfill**. A data wipe alone is not enough: it leaves memberships in
  Firestore with no matching claim, and the user then gets a
  `permission-denied` error.

### Cloud Functions

- `create_team`, `join_team`, and `leave_team` — a person uses these
  callables to change their own membership. Each one validates the request
  server-side (the invite code, an already-member check, an owner check),
  writes the membership through the Admin SDK, then sets the `{teams:
  ...}` custom claim. See "Auth & Team Isolation" above.
- `remove_team_member` — an admin-only callable that removes another
  person. Only the owner can remove an admin. To delete the member document is
  not sufficient, so do not simplify these three steps:
  - It changes the invite code in the same commit, because the
    removed person knows the current code.
  - It writes `teams/{teamId}/removedMembers/{uid}`. A token stays valid
    for up to one hour after the claim changes. `isActiveMember` in
    `firestore.rules` checks this marker, and refuses the old token.
    `join_team` deletes the marker when the person joins again.
  - It reduces the claim before the commit. If that call fails, the person
    stays in the list and the admin can try again.

  For up to one hour, an old token can still read `matches` and `events`.
  The rules do not check the marker there, because the match list is a
  query.
- `set_team_member_role` — an owner-only callable that makes a member an
  admin, or an admin a member.
- `transfer_team_ownership` — an owner-only callable that gives the team to
  another member. The new owner becomes an admin, and the old owner stays an
  admin. It refuses a deleted account.
- `delete_team` — an owner-only callable that deletes a team with its members,
  reports, events, and settings. The owner types the team number, and the
  server compares it too. Do not change the order of the steps:
  1. It clears the invite code and deletes `teamSettings/{teamId}`. Each
     deleted report runs `on_match_written`. With the sheet still connected,
     that function would delete the row. The rows in the sheet must stay.
  2. It removes the other people. Each one gets a `removedMembers` marker,
     which stays after the team is gone. Without it, an old token can still
     upload reports that nobody can see.
  3. It deletes the reports and the events.
  4. It removes the owner and the team document in one commit. If a step
     before that fails, the owner still has the team and can try again. If
     somebody joined during the delete, it starts at step 2 again.

  An empty `inviteCode` means that a delete runs. `set_team_sheet` refuses such
  a team. An export reads the sheet id again after it loads the reports
  (`_sheet_changed`). Both keep the rows in the sheet.

  Each commit that deletes `teamSettings/{teamId}` also writes or deletes
  `teams/{teamId}/server/deletion` (`_deletion_mark`). The transaction of
  `set_team_sheet` reads this mark first, and reads the team after that,
  outside the transaction. So a delete at the same moment stops the
  connection. Do not read the team inside the transaction. Each join writes
  the team, so the joins and the connection would block each other.
- `list_team_members` — an admin-only callable that returns the names,
  email addresses, and roles of a team's members. Do not open it to plain
  members, because it returns email addresses.
- `regenerate_invite_code` — an admin-only callable that rotates a
  team's invite code. **The whole `teams/{teamId}` document is
  server-authoritative:** rules deny every client update to it. This
  logic used to run as a client-side Firestore transaction. That
  transaction checked only `createdBy == uid`, against a field the same
  client could rewrite (the rule read `update: if isTeamMember(teamId)`,
  with no field allowlist). It also generated a 6-character code with
  `dart:math`'s `Random()`, with no uniqueness check. The invite code is
  the only credential `join_team` accepts, and uniqueness matters
  because `join_team` resolves the code with `where(...).limit(1)`. If
  two teams shared a code, `join_team` would silently route a scout into
  the wrong team. Do not move this logic back to a client write.
- **Every callable must gate on `req.auth`.** Callables are public HTTPS
  endpoints, and this project has no App Check. `fetch_event_schedule`
  and `fetch_ftc_schedule` shipped without this gate at first. That gap
  let an anonymous caller write to Firestore for free, and use the
  TBA/FTC API credentials for free. `eventKey` and `eventCode` also go
  through a regex check (`^[A-Za-z0-9]{1,32}$`), because both values
  become a URL path segment and a Firestore document id.
- `set_team_sheet` — an admin-only callable. It validates write access
  to a team-supplied spreadsheet with a real write probe, not just a
  metadata read, then stores the sheet id as that team's
  `teamSettings/{teamId}.googleSheetId`. It rejects a sheet that another
  team already uses, inside a transaction. All teams share one service
  account, so the write probe alone does not prove that the caller owns
  the sheet. Two teams cannot share one spreadsheet. **`googleSheetId` is
  server-authoritative:** rules deny every client write to this field —
  a create, an update, and a removal through
  `diff().affectedKeys()`. This callable is the only write path. Do not
  "simplify" it back to a client write. That change would let any member
  silently redirect the team's export to a spreadsheet they control,
  with no admin check and no write probe.
- `on_match_written` — a Firestore trigger on `matches/{reportId}`. It
  exports each create, update, and delete, one way, to the owning team's
  Google Sheet. There is no path back into Firestore. The export reads the
  match document again, and does not use the event payload, because events
  can arrive late or out of order.
- **Only the holder of a tab's lease writes to that tab**
  (`functions/services/sheet_lease.py`). A sheet has no locks, and its rows
  have only numbers. Without the lease, two exports at the same moment lose
  a row, duplicate it, or overwrite another report. A report that waits
  puts a mark in the lease document, and the holder exports all the marked
  reports in one batch.
- **Google limits the service account to 60 reads per minute, for all teams
  together.** So the number of API calls must not depend on the number of
  reports. `_retry_transient` waits long enough for the limit to reset.
- `backfill_event_to_sheets` — a callable that bulk-exports an event's
  matches into that event's team sheet. This function is idempotent: it
  resolves row identity by looking up the report id inside the sheet
  itself. It also deletes duplicate rows and the rows of trashed reports.
  It does not change a row that a person added.
- `fetch_event_schedule` (in `tba_sync.py`) — a callable that pulls FRC
  and FTC schedules from The Blue Alliance API. It caches each response
  for 24 hours, in the `tba_cache` collection. This callable and
  `fetch_ftc_schedule` were not deployed on 2026-12-22, and the app does
  not call them.
- `functions/services/sheets_service.py` — a wrapper around the Google
  Sheets API. The columns come from the game of the event.
  This wrapper only exports data one way. It keeps no row-tracking
  collection. Use `sync_rows` for every row change.
- **"Comments" is always the last sheet column.** `sync_rows` inserts the
  missing columns into a tab that already exists. After "Comments", it cannot
  tell a new column from a column that the team added. Run a backfill after a
  game gets a new field. `sync_rows` cannot rename, move, or remove a column, so
  `scripts/games.py publish` refuses such a change.
- `functions/services/sheet_style.py` — the colors of an event tab, and its
  stats tab (`<event> Stats`). Keep these rules:
  - It builds requests only. `SheetsService._decorate` sends them once per
    event tab, and marks the tab with developer metadata. After that, formulas
    do the work, and a report costs no extra call.
  - The colors, the stats tab, and its charts are three batches. A failure is
    logged, and a later export tries again. It must never drop a report row.
  - Add the charts after the first report, in their own batch. Google drops
    the colors of a chart that has no numbers when it is made.
  - Do not insert a row under the header. Google gives it the dark fill of the
    header. `_sync_rows` writes the first reports with `OVERWRITE`.
  - Do not touch the rules, the columns, or the tabs of a team. A stats tab
    that the team deleted does not come back.
  - A rating of 0 means "not rated". It is grey, and no average counts it.
  - In formulas, reference whole columns, and use `;` between arguments. The
    top of the file gives the reasons.
  - The point values come from the game file.
  - A change of the colors does not reach a tab that has the marker. It needs a
    new marker, and code that deletes our old rules.
  - `docs/superpowers/specs/2026-12-25-sheet-stats-ideas.md` describes two more
    stats tabs that are not built.

## Commit Convention

This project follows the Conventional Commits format:
`<type>(<scope>): <subject>`

- Types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`,
  `chore`, `ci`, `revert`
- Scopes: `frontend`, `backend`, `db`, `api`, `ui`, `theme`, `sync`,
  `test`, `config`, `deps`

Write the subject in the imperative mood. Do not capitalize the first
letter. Do not add a trailing period. Keep the subject to 50 characters
or fewer.

## Key Technical Details

- Firebase secrets in use: `GOOGLE_SHEETS_CREDENTIALS`, `TBA_API_KEY`,
  `FTC_API_USERNAME`, `FTC_API_KEY`.
- Firestore persistence is on, with an unlimited cache. It is the
  **only** offline store — this project has no Drift and no SQLite.
- The `gameData` field on `MatchReport` is a flexible
  `Map<String, dynamic>`. Its keys come from the game file.
- **Connection status comes from Firestore's snapshot metadata**
  (`isFromCache`, `hasPendingWrites`), never from `connectivity_plus`
  (removed from this project). Link-layer state reports "wifi" even on a
  captive portal that blocks all traffic — this is the venue failure mode
  we actually face, so link-layer state lies exactly when it matters
  most. `MatchReport.isSynced` equals `!doc.metadata.hasPendingWrites`.
  The connection widget also shows a distinct error state on a stream
  failure, instead of falsely reporting "all uploaded." Check `hasError`
  before `when`: Riverpod retries a failed stream for about 40 seconds, and
  the state is "loading" with an error inside during that time.
- **An edit of a report uses `update()`, not `set` with `merge`.** If another
  device deleted the report for good, a merge write makes a new report with
  no `isDeleted`. Neither the match list nor the trash shows that report.
- **Do not show `error.toString()` to a person.** Use `userMessageFor`
  (`core/auth/auth_exceptions.dart`) for the server functions and the team
  screens. Use `ErrorMapper.toUserMessage` for all other errors.
- The repositories throw exceptions. There is no `Result` type.
- After you merge branches, check `pubspec.yaml` for duplicate
  dependencies and for leftover conflict markers (`>>>>>>>`).
- **The Firebase plugins are not complete on Windows.** Do not remove these
  parts:
  - `cloud_functions` has no Windows version, so each callable failed there.
    `HttpFirebaseFunctions` (`lib/core/functions/`) replaces it on Windows and
    calls the functions over HTTPS. The other code uses `FirebaseFunctions` on
    all platforms.
  - `getIdTokenResult` gives no claims on Windows. `AuthService` then reads
    them from the token.
  - Firestore keeps its connection with the old token after a refresh. So
    `AuthService` turns its network off and on.
  - A refreshed token is not stored. After a restart, the server refused each
    waiting report of a new team, and the report was lost. So
    `connectWithNewToken` connects Firestore only after a new token arrives.
  - A wrong email or password gives the code `unknown-error`. `AuthService`
    reads this code as a wrong password, at sign-in only.
  - The Firebase SDK can crash when the process ends. So `main.cpp` stops the
    process after the window closes.
- **Do not change `ProductName` in `windows/runner/Runner.rc`.** The stored
  settings are in a folder with this name.
- Never hand-edit a generated file (`*.g.dart`, `*.mocks.dart`). Run
  codegen or mockito instead.
- A Riverpod provider that must react to state changes needs
  `overrideWith((ref) =>)`. Do not use `overrideWithValue()` for this
  case.
- **`timing` in the game file holds the match lengths from the game manual.** Check
  them for each new game. Before 1.0.0, the FRC values were wrong
  (15 s and 2:15, not 20 s and 2:20), so a "died at" time was 10 s off.
- **Sentry reports must hold no personal data and no scouting data.** This
  rule applies to the app and to the functions:
  - `Logger.i`, `w`, `e`, and `f` send their `message` to Sentry. Keep it a
    fixed text. Put values in `data`, which stays on the device.
  - `configureSentry` turns off print breadcrumbs. Release builds otherwise
    attach `debugPrint` lines, and some of them quote raw error text.
  - The SDK also catches errors that the app does not. `beforeSend` in
    `configureSentry` removes their text. On web, a second SDK in JavaScript
    skips that filter, so `dropJavaScriptErrorText` covers it. Keep both.
  - A native crash on Android or iOS passes neither filter.
  - `functions/services/monitoring.py` runs the SDK with no integrations. Do
    not turn on the logging integration. `firebase-functions` logs each crash
    with its text.
  - Put `@monitoring.monitored` below the Firebase decorator on each new
    function. `tests/test_monitoring.py` fails without it.
- **Only a compatible app version can sync.** `syncVersion` in
  `lib/core/sync_version.dart` is not the app version. 1.0.0 is sync
  version 1, 1.2.0 is 2, and older apps have none. Do not remove these parts:
  - Each match and event write carries `syncStamp()`: `syncVersion`, and
    `syncedAt` as a server timestamp. The rules refuse a write without
    them. `syncedAt` must equal `request.time`, because a merge write from
    an old app keeps the `syncVersion` that the last app stored.
  - `create_team` and `join_team` refuse an old app with `UNIMPLEMENTED`.
    Do not use `FAILED_PRECONDITION`. Installed apps show that code as
    "can't leave the team".
  - `UpdateRequiredScreen` replaces the app when `config/app` has a higher
    minimum. The apps from before 1.0.0 do not have this screen.

  This check keeps old data shapes out. It is not a security check. The
  rules cannot check the version of a delete or a read.
- **To raise the minimum sync version**, wait for a new major version (see
  "Version compatibility"). Then do these steps between events:
  1. Increase `syncVersion`, and release the app on every platform.
  2. Set `minSyncVersion` in `config/app` to the new number. Use the
     Firebase console.

  A report that an old app saved offline keeps the old number. The server
  refuses it, and the scout loses it. Ask the scouts to upload first.
- A Firestore composite query (`teamId` + `eventId` + `isDeleted` +
  `createdAt`) may need a composite index. Deploy indexes with
  `firebase deploy --only firestore:indexes`.
- **`functions/venv` must run Python 3.11.** This matches
  `"runtime": "python311"` in `firebase.json`. The Firebase CLI looks for
  `venv/bin/python3.11` and fails with `Missing virtual environment at
  venv directory` if that path is missing. If the system has no Python
  3.11, run `uv python install 3.11 && uv venv functions/venv --python
  3.11`. A venv with no `bin/activate` script (this happens when
  `python3-venv` is not installed) also fails.
- **Never run the web app with `flutter run -d web-server`.** In debug
  mode, this command loads all ~1371 DDC modules with no error, but
  `main()` then waits for a Dart debugger handshake that only the Chrome
  extension can complete. The result is a silent blank page. Use
  `flutter build web --release` with a static server instead, or use
  `-d chrome`.
- **The web build is a shipping platform, not a developer convenience.**
  `firebase.json` has a `hosting` block that serves
  `frontend/build/web`. iOS scouts install this build from Safari as a
  PWA, instead of paying for an Apple Developer account, so a regression
  in the web build is user-facing. `hosting.predeploy` runs
  `flutter build web --release` for every deploy, so never point
  `public` at a hand-built directory — that would bring back the
  stale-build failure mode.
- **Android and Windows releases come from
  `.github/workflows/release.yml`.** The repository is public, and many people
  can push to it. So do not add a checkout or a build step to the `sign` job
  or the `sign-windows` job: only they can read a signing key. Do not remove
  the `master` limit of the `release` environment.
- **One approval starts everything that reads a secret.** The `approval`
  environment has the required reviewer, accepts only `master`, and holds no
  secret. `release` and `web` hold the secrets, and have no reviewer. Keep these
  rules:
  - Each job that uses `release` or `web` must need `approve`, the tests, and the
    builds. Do not use `always()` or `!cancelled()` in its `if`.
  - Do not add `needs` to `approve`. A person can then approve only after the
    builds.
  - Do not remove the check in `approve.yml`. GitHub creates a missing environment
    with no reviewer, and the job then starts at once.
  - Any workflow on `master` can now read the secrets with no approval. The review
    of each pull request by the code owner (`.github/CODEOWNERS`) is the only
    protection. Do not remove that rule of the branch.
  - A full release deploys the web app, and then a person publishes the draft. A
    pre-release tag (with a `-`) does not deploy the web app.
- **The Windows certificate is self-signed.** Its name is "Sushi Squad 7461".
  No computer trusts it, so Windows still shows a warning for the app. The user
  plans MSIX and the Microsoft Store for 2.0.0.
- **The web app does NOT deploy automatically.** A push or merge to
  `master` does not update the live site. A person starts `release.yml`, or
  `deploy-web.yml` for the web app only, and approves the run. Both call
  `web-build.yml` and `web-deploy.yml`. Keep these rules:
  - Do not add a `push` trigger. Each merge then waits for an approval.
  - Do not add a Google key. The job uses Workload Identity Federation. Its
    condition names `release.yml`, `deploy-web.yml`, `web-deploy.yml`, `master`,
    and `web` (`scripts/deploy/setup_web_deploy.sh`). A new name for one of them
    stops the deploy. `workflow_ref` names the calling file, and
    `job_workflow_ref` names the called file.
  - Keep `secrets: inherit` where a workflow calls `web-deploy.yml`. Without it,
    the secret of the `web` environment is empty.
  - Do not add a checkout or a build step to the `deploy` job. It is the only
    job that can get a credential, and the repository is public.
  - Do not remove the `master` limit of the `web` environment.
  - Both workflows use one concurrency group. A newer run cancels an older one, so
    an old run cannot put an old web app back.
  - The job does not run the predeploy hook. The build job calls
    `build_web.sh --keep-source-maps`. The `deploy` job sends the source maps
    to Sentry, and deletes them. It takes the headers from `firebase.json`.

  To deploy by hand:
  1. Run `flutter analyze --no-fatal-infos` from `frontend/`.
  2. Run `flutter test` from `frontend/`.
  3. Run `firebase deploy --only hosting` from the repo root.

  The build reads `SENTRY_DSN` from your shell. If you do not set it, the
  deployed app does not send errors to Sentry.
- **A Hosting `headers[].source` rule matches the request path, not the
  file the server sends.** A scout who loads `https://…web.app/`
  requests the path `/`, and that path does NOT match a `/index.html`
  glob. This gap once shipped the app shell with Hosting's default
  `max-age=3600`. `firebase.json`'s `hosting.headers` list both `/` and
  `/index.html` — keep both entries together.
- **Flutter 3.41's `flutter_service_worker.js` is an 815-byte stub that
  unregisters itself.** It precaches nothing, and `flutter build web` no
  longer has a `--pwa-strategy` flag to change that. So the browser's
  HTTP cache is the only thing that lets the app open when venue wifi
  drops. For this reason, the shell files (`/`, `/index.html`,
  `flutter_bootstrap.js`, `flutter.js`, `main.dart.js`) carry
  `max-age=300, must-revalidate`, not `no-store`. A `no-store` setting
  would guarantee a blank page offline, and would also force a fresh
  1.27 MB download of `main.dart.js` on every single load. Five minutes
  of staleness is the price of that grace period. A real offline launch
  needs a hand-written service worker — see `docs/OPERATIONS.md`. Flutter's
  bootstrap code fights any such worker, so this is not a drop-in
  change.
- **This project deliberately has no SPA rewrite rule.** A `"**" ->
  /index.html` catch-all would turn every missing asset request into a
  `200` response of `text/html`. A stale service worker could then cache
  that HTML in place of real JS, and hand the scout a blank page. This
  app has no router (no `go_router`, no named routes, no
  `setUrlStrategy`), so nothing needs a deep link, and Hosting's
  directory index already serves `/` correctly. If routing is ever
  added, bring the rewrite back — and narrow it to extension-less paths
  only.
- **The icon files under `frontend/web/` must exist.** `index.html` and
  `manifest.json` both reference them. These files were missing
  entirely at first. That gap 404'd the apple-touch-icon, and gave iOS
  home-screen installs a plain screenshot thumbnail instead of an icon.
  The icons are rasterized from `assets/mascots/peepo.svg`, on the lilac
  plate that `Mascots.plate()` assigns to it, with the 1/8 clearance that
  `BrandMascot` enforces. Regenerate these icons from that SVG. Do not
  draw a new mark. The art sits inside the maskable safe zone, so both
  manifest entries carry `purpose: "any maskable"`.
- **Firestore's web persistence needs
  `WebPersistentMultipleTabManager`** (set in `main.dart`). Without this
  setting, only the first tab to claim the persistent cache can use it —
  every other open tab then throws `failed-precondition`. This setting
  applies to web only, and other platforms ignore it, so it needs no
  `kIsWeb` guard.
- **A write must bind a composite id to its team, not just trust a
  field on read.** The `events` and `matches` create/update rules both
  require the document's `eventId` to match `^{teamId}_`. Checking only
  the `teamId` field once let any user create
  `events/{victimTeamId}_{code}`, owned by their own team. That gap
  permanently locked the victim team out of an event id it could no
  longer read, update, or delete. Event codes are public, so an attacker
  could pre-squat future competitions this way.
- **A CSV export must neutralize a formula, not just quote the field.**
  Excel, Sheets, and LibreOffice all evaluate a leading `=`, `+`, `-`, or
  `@` character, even inside a quoted field, and scout-supplied
  `comments` and `scouterName` values reach that sink.
  `ExportService._escapeCsvField` prefixes a `'` character on those
  values — send every CSV field through this function, not through
  plain string interpolation. The backend Sheets export needs no such
  guard, for a different reason: it sets `valueInputOption='RAW'`, which
  stores every value literally. Do not "harmonize" that setting to
  `USER_ENTERED`.
- **In Firestore rules, `resource` is null when the document does not
  yet exist.** A rule such as
  `allow read: if isTeamMember(resource.data.teamId)` throws a
  `Null value error` on a get-or-create path, and that error resolves to
  a denial. Guard this case with
  `resource == null ? <fallback> : <check>`. This bug once broke the
  first match written to every new event.
- Deploying functions validates every secret up front. One missing
  secret (for example, `TBA_API_KEY`) blocks the entire deploy. To
  deploy a subset instead, run
  `firebase deploy --only functions:name1,functions:name2`.

## Testing

- Run `flutter test` from `frontend/` to run the full Dart suite
  (currently 941 tests). The repository tests use `fake_cloud_firestore`.
- `flutter test` skips `test/core/web_error_text_web_test.dart`, because it
  needs a browser. CI runs it. To run it yourself, use this command from
  `frontend/`: `dart run test:test -p chrome
  test/core/web_error_text_web_test.dart`.
- Run `./venv/bin/python -m pytest tests/` from `functions/` to run the
  Python suite (currently 331 tests). Twenty-four of these tests need the
  Firestore emulator, and pytest skips them without it. They make calls
  overlap, which the in-memory fakes cannot do. CI runs them in the
  `firestore-rules-test` job. After you change a membership callable or the
  Sheets lease, run them from the repo root:
  `firebase emulators:exec --only firestore --project demo-sushiscout "cd
  functions && ./venv/bin/python -m pytest tests/test_membership_emulator.py
  tests/test_sheet_lease_emulator.py"`.
- The Firestore emulator needs JDK 21 or later. If it does not start, check
  `java -version` and set `JAVA_HOME`.
- The Firestore rules have an automated isolation suite (115 tests). Run
  it with `firebase emulators:exec --only firestore "cd
  test/firestore-rules && ./node_modules/.bin/jest --runInBand"`, from
  the repo root. Do not run `npm test` inside `emulators:exec` — that
  command hits a shell-quoting bug on Linux. Call the jest binary
  directly instead. The emulator is pinned to port 8099, so it does not
  collide with a local app server on port 8080.
- `analysis_options.yaml` excludes generated files (`*.g.dart`,
  `*.mocks.dart`, `*.freezed.dart`) from `flutter analyze`.

## Working on this repo with AI (Claude Code)

**Always fetch and pull the latest `master` from GitHub before you start
work.** Run `git fetch origin && git pull`, or fetch before you branch
off `master`. This repo's architecture and docs change fast — stale
local state has already caused an agent to "fix" something against a
copy of the repo that no longer matched reality. (See the Step 3 roadmap
note above — that note itself went stale the same way.)

Personal and ephemeral state (`settings.local.json`, ralph logs,
`.superpowers/`, `.opencode/`) is gitignored. Set your own
`settings.local.json` permissions.

For recommended plugins and first-time setup, see the `repo-ai-setup`
skill (`.claude/skills/repo-ai-setup/SKILL.md`).

This repo prioritizes the **`superpowers`** plugin for its workflow. Use
its skills — `brainstorming`, `writing-plans`, `test-driven-development`,
`systematic-debugging`, `requesting-code-review`,
`receiving-code-review`, `finishing-a-development-branch`,
`using-git-worktrees`, `writing-skills`, `subagent-driven-development`,
and `dispatching-parallel-agents` — instead of a generic alternative.
This project disables three plugins that duplicate superpowers
workflows, at the project level
(`.claude/settings.json`'s `enabledPlugins`, which overrides the user's
global config), even where the user's global config enables them. Do not
re-enable these plugins here:

- `commit-commands` (commit and PR creation) — superseded by
  `finishing-a-development-branch`
- `ralph-loop` (autonomous agent looping) — superseded by
  `subagent-driven-development` and `dispatching-parallel-agents`
- `skill-creator` (skill authoring) — superseded by `writing-skills`

The `brainstorming` and `writing-plans` skills write their output (specs
and plans) to `docs/superpowers/specs/` and `docs/superpowers/plans/`.
Git tracks both directories. This differs from the `.superpowers/`
scratch directory — task briefs, review diffs, and per-task working
state — which stays gitignored, because that content is ephemeral.
**Commit a new spec or plan document to those tracked directories as
part of finishing the work,** so the whole team can see a prior design
decision, not only the person who ran that session. Scrub personal
identifiers (emails, tokens, machine paths) before you commit.

**Agents** (`.claude/agents/`) — domain-specific reviewers that
superpowers does not cover: `security-reviewer` (for auth, team
isolation, and rules changes), `sync-logic-reviewer` (for
Firestore-to-Sheets export idempotency and team-scoping), and
`riverpod-provider-reviewer` (for provider override and dependency
correctness, especially the team/event chain).

**Skills** (`.claude/skills/`) — domain-specific wrappers that
superpowers does not cover: `deploy-functions`, `firestore-rules-check`,
and `run-tests`.

**Plugins and MCP servers:** keep `firebase` and `playwright` enabled
(for Firestore/Functions inspection, and for browser automation on the
Flutter web build). A `github` MCP server is configured user-locally
only, and stays uncommitted, because it embeds a personal token. Set it
up yourself with this command:
`claude mcp add --transport http github
https://api.githubcopilot.com/mcp/ --header "Authorization: Bearer
$(gh auth token)" -s local`.

**Hooks** (`.claude/settings.json`): a dart format-and-analyze hook, a
`python3 -m py_compile` syntax check on `functions/*.py` edits, and a
reminder to run `firestore-rules-check` when `firestore.rules` changes —
all three run on the matching file edit. Editing a generated
`*.g.dart` or `*.mocks.dart` file is blocked outright.

**CI**: `.github/workflows/test.yml` runs the Flutter tests, the pytest
suite, and the Firestore rules suite on every push and pull request to
`master`. `.github/workflows/debug-build.yml` builds debug apps for Android,
Windows, and the web when `frontend/` changes. It needs no approval. Do not
give it a secret, because pull requests run it.

Keep these rules for the build time:

- The Windows jobs run `frontend/scripts/get_firebase_sdk.ps1`. Without it,
  each build extracts the whole Firebase C++ SDK (7 GB). If a new Firebase
  plugin fails to link on Windows, add its library to that script.
- The Windows jobs do not cache Flutter. The restore is slower than a clone.
- Do not add a cache to `release.yml`, `deploy-web.yml`, or the files that they
  call. A changed cache could then change an app that people install.
- In those two workflows, the tests run in a separate `test` job. Keep `test`
  in the `needs` of `sign`, `sign-windows`, and the web deploy.

### Code review before a merge

Run `/code-review` on each pull request before you merge it. Do not wait for a
request. Use this command, not the `requesting-code-review` skill:

```
/code-review <level> --fix --comment <PR number>
```

**Select the level.** If more than one level applies, use the highest. Judge
the changed code, not the type in the title.

| Level | When | Examples |
| --- | --- | --- |
| `low` | A chore that does not change how the app or the server behaves | A version number, docs, comments, a minor or patch dependency update |
| `medium` | A normal or minor change | A bug fix, a small feature, a UI change, a refactor, tests, a major dependency update |
| `high` | A major change, or the last check before a release | See the list below |

Use `high` if one of these is true:

- The change touches sign-in, team membership, or `firestore.rules`.
- The change touches secrets, signing, or a workflow that reads a secret or
  deploys (`release.yml`, `deploy-web.yml`, `web-deploy.yml`, `approve.yml`).
- The change can delete, move, or export data.
- The change has more than 500 changed lines, or more than 15 files. Do not
  count tests or generated files.
- You are about to build or publish a release. Review all changes since the
  last release tag.

If you are not sure, use the higher level. Do not use `max` unless the user
asks. Only the user can start `ultra`.

**Do the review in this order.**

1. Use a checkout of the branch of the pull request. On another branch, `--fix`
   cannot apply the fixes. If another session uses that branch, wait.
2. Run the command. `--comment` posts each finding on the pull request. The
   repository is public, so a security finding is public before you fix it.
3. Read each fix, because `--fix` does not commit it. Run the tests.
4. Commit the fixes, push them, and wait for CI.
5. Tell the user each finding that you did not fix, and why.

`--comment` needs a pull request. A review of the changes since a release tag
has none, so report its findings to the user. After a large change to a
reviewed pull request, run the review again.
