---
name: firestore-rules-check
description: Validate and safely deploy Firestore security rules and indexes. Checks team-isolation invariants and runs the rules suite before deploying.
disable-model-invocation: true
---

# Firestore Rules Check

Check the team-isolation rules before you deploy them. A leak of team data is
the worst bug that this app can have.

## Checklist (read `firestore.rules` before you deploy)

- No rule contains `if true`.
- Team membership comes only from the `teams` custom claim
  (`request.auth.token`). No rule reads a member document or a user document
  to find the membership.
- Each write to `matches`, `events`, and `teamSettings`, and each read of
  `teams/**` and `teamSettings`, uses `isActiveMember()`. That function also
  refuses a removed member who has an old token. Reads of `matches` and
  `events` use `isTeamMember()`.
- `create` rules check `request.resource.data.teamId`.
- `update` and `delete` rules check `resource.data.teamId`. An `update` cannot
  change `teamId`.
- `create` rules for `matches` and `events` bind the document id to the team.
- `create` and `update` rules for `matches` and `events` call
  `fromCompatibleApp()`.
- Clients cannot write these:
  - `teams/**`
  - `users/{uid}.teamMemberships`
  - `teamSettings/{teamId}.googleSheetId`
  - `config`, `schedules`, `tba_cache`, and `ftc_cache`
- No rule names `sheet_leases` or `removedMembers` as a path that a client can
  use.
- The file contains no merge-conflict markers (`>>>>>>>`).

## Steps

1. Show the current rules, and check each item above. If an item fails, stop
   and report it.
2. Run the rules suite. The `run-tests` skill has the command. If a test
   fails, stop and report it.
3. If you added or changed a condition, make sure that a test protects it.
   Remove the condition, see a test fail, and then restore the condition.
4. Deploy the rules:
```bash
firebase deploy --only firestore:rules
```
5. If the indexes changed, deploy them too. The match list needs an index on
   `teamId`, `eventId`, `isDeleted`, and `createdAt`:
```bash
firebase deploy --only firestore:indexes
```
6. Report what you deployed.

## Important

- ALWAYS ask the user to confirm before you deploy.
- NEVER deploy if a checklist item or a test fails. Correct the rule first.
- For a deeper review, give the diff to the `security-reviewer` agent.
