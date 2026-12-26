# Game definitions (roadmap Step 4)

- **Date:** 2026-12-25
- **Status:** Implemented
- **Goal:** A new FRC or FTC game takes 10 minutes and no app release.

## Problem

Each game was code in seven places: the form (987 lines for each program), the
report model, the match timer, the details screen, the exports, the sheet
columns, and the stats tab. The database needed no change, because `gameData` is
a free map.

## Decisions of the user

1. The game reaches the apps through Firestore, not through a release.
2. FRC and FTC move to the new system together.

## Design

- One JSON file for each game in `functions/games`. `catalog.json` names the
  current game and the legacy game of each program.
- `functions/services/games.py` checks and reads the files. It uses only the
  standard library.
- `scripts/games.py` makes, checks, and publishes the games. It also writes
  `bundled_games.g.dart`, so an app that never had a connection has a form.
- The published copy is one string in `config/games`. A Firestore map does not
  keep the order of its keys, and a string cannot be half changed. The rule for
  `config` lets each signed-in user read it, and lets no client write it.
- The app and the export prefer the published copy. If they cannot read it, they
  use the bundled copy.

### Which game applies

- A new event gets the current game, and stores it as `gameId`.
- An event without `gameId` is from before 1.2.0. It uses the legacy game. Do not
  change `legacy` in `catalog.json`.
- The form, the details, and the exports use the `gameId` of the report.
- The sheet uses the `gameId` of the event, because one tab has one layout.
- If a game is not known, the app opens no form, and the export fails. A guess
  would put the numbers under the wrong headers.

### Sync version

1.2.0 is sync version 2. An older app has only the 2026 forms. If it creates an
event of the new season, that event gets no `gameId`, and so the 2026 form.

All 1.x.x apps must stay compatible, so `minSyncVersion` stays at 1. The rules
keep the program and the game of an event that exists.

## What changed for the 2026 games

The columns, the colors, and the formulas of the sheet are the same. We compared
the requests before and after. Only these differ: column widths, the title of
the climb chart, and the order of one sum.

In the app:

- The FRC exports use the column names of the sheet: "Auto L1 Hang", "Climb
  Level", and "Defense Rating". The climb shows "Level 2", not 2.
- The details screen uses the labels of the form. The climb is under "endgame".

## Not built

- A form editor in the app.
- A game for one team only. All teams get the same games.
- Pit scouting.
